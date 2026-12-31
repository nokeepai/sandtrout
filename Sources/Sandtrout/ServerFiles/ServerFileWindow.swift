import AppKit
import Combine
import SwiftUI
import WebKit

/// A file or folder of an agent's server in a window of its own. It is shown, never run or handed to
/// an app of this Mac; "Save to Mac" keeps a copy.
@MainActor
final class ServerFileWindow: NSWindowController {
    private static var open: [String: ServerFileWindow] = [:]
    private let model: ServerFileModel
    private var title: AnyCancellable?

    static func show(_ path: String, place: ServerPlace, session: TerminalSession) {
        let key = session.id.uuidString + path
        let window = open[key] ?? ServerFileWindow(ServerFileModel(path: path, place: place), key: key, owner: session.label)
        open[key] = window
        window.showWindow(nil)
        window.window?.makeKeyAndOrderFront(nil)
        window.model.load()
    }

    private init(_ model: ServerFileModel, key: String, owner: String) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Ink.floor
        window.subtitle = "@\(owner), on your server"
        window.contentView = NSHostingView(rootView: ServerFileView(model: model))
        super.init(window: window)
        window.center()
        window.setFrameAutosaveName("TakoServerFile")
        title = model.$path.sink { [weak window] in window?.title = BoxText.printable(($0 as NSString).lastPathComponent) }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated {
                ServerFileWindow.open[key]?.model.stop()
                ServerFileWindow.open[key] = nil
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }
}

@MainActor
final class ServerFileModel: ObservableObject {
    enum Content: Equatable {
        case loading
        case failed(String)
        case folder([ServerFiles.Entry], isCut: Bool)
        case page(Data, ServerFiles.Kind, mime: String, isCut: Bool)
        /// Nothing to show, for the reason given; saving still works.
        case closed(String)
    }

    enum Saving: Equatable {
        case no, running(Double), done(URL), failed(String)
    }

    @Published private(set) var path: String
    @Published private(set) var item: ServerFiles.Item?
    @Published private(set) var content = Content.loading
    @Published private(set) var saving = Saving.no
    let place: ServerPlace
    private var work: Task<Void, Never>?
    private var copy: Task<Void, Never>?

    private static let mostText = 2 * 1024 * 1024
    private static let mostElse = 25 * 1024 * 1024

    init(path: String, place: ServerPlace) {
        self.path = path
        self.place = place
    }

    func load() {
        work?.cancel()
        content = .loading
        let path = path, files = place.files
        work = Task { [weak self] in
            do {
                let item = try await files.look(at: path)
                guard !Task.isCancelled else { return }
                self?.item = item
                let content = try await Self.content(of: item, files)
                if !Task.isCancelled { self?.content = content }
            } catch {
                if !Task.isCancelled { self?.content = .failed(ServerWords.why(error)) }
            }
        }
    }

    func go(to path: String) {
        guard path == place.folders.home || path.hasPrefix(place.folders.home + "/") else { return }
        self.path = path
        item = nil
        copy?.cancel()
        saving = .no
        load()
    }

    var parent: String? {
        let path = item?.path ?? path
        return path == place.folders.home ? nil : (path as NSString).deletingLastPathComponent
    }

    private static func content(of item: ServerFiles.Item, _ files: ServerFiles) async throws -> Content {
        switch item.kind {
        case .folder: return .folder(item.entries ?? [], isCut: item.isCut == true)
        case .other: return .closed("Sandtrout has no preview for this kind of file.")
        case .image, .pdf, .html, .text:
            let isText = item.kind == .text
            guard isText || item.size <= mostElse else { return .closed("This file is too large for a preview (\(ServerWords.size(item.size))).") }
            var data = Data()
            try await files.read(item, limit: isText ? mostText : mostElse) { data.append($0) }
            return .page(data, item.kind, mime: item.mime, isCut: data.count < item.size)
        }
    }

    // MARK: - Save to Mac

    func save() {
        guard let item, item.kind != .folder else { return }
        if case .running = saving { return }
        saving = .running(0)
        let files = place.files
        copy = Task { [weak self] in
            do {
                let url = try await ServerDownload.save(item, files) { part in await self?.note(part) }
                if !Task.isCancelled { self?.saving = .done(url) }
            } catch {
                if !Task.isCancelled { self?.saving = .failed(ServerWords.why(error)) }
            }
        }
    }

    private func note(_ part: Double) { if case .running = saving { saving = .running(part) } }

    func stop() {
        work?.cancel()
        copy?.cancel()
    }
}

/// A copy of a server's file in this Mac's Downloads.
enum ServerDownload {
    static func save(_ item: ServerFiles.Item, _ files: ServerFiles, into folder: URL? = nil, progress: @escaping @Sendable (Double) async -> Void) async throws -> URL {
        guard item.size <= ServerFiles.mostToSave else { throw ServerFiles.Failure.tooLarge(ServerFiles.mostToSave) }
        let manager = FileManager.default
        let folder = try folder ?? manager.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let part = folder.appendingPathComponent(".tako-\(UUID().uuidString).part")
        guard manager.createFile(atPath: part.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? manager.removeItem(at: part) }
        let handle = try FileHandle(forWritingTo: part)
        var written = 0
        do {
            try await files.read(item, limit: item.size) {
                try handle.write(contentsOf: $0)
                written += $0.count
                let share = Double(written) / Double(max(1, item.size))
                Task { await progress(share) }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard written == item.size else { throw ServerFiles.Failure.changed }
        try quarantine(part)
        let url = free(name(item.name), in: folder)
        try manager.moveItem(at: part, to: url)
        return url
    }

    /// macOS then asks before anything in it runs, as for a file from the web.
    private static func quarantine(_ url: URL) throws {
        var url = url, values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                                       kLSQuarantineAgentNameKey as String: "Sandtrout"]
        try url.setResourceValues(values)
    }

    /// The server's name for it, without what would hide it or lead elsewhere.
    static func name(_ name: String) -> String {
        let plain = BoxText.printable(name).map { "/:\\".contains($0) ? "-" : $0 }
        let shown = String(String(plain).drop { $0 == "." || $0 == " " }.prefix(120))
        return shown.isEmpty ? "file" : shown
    }

    /// Never over a file that is there.
    static func free(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, end = (name as NSString).pathExtension
        let names = [name] + (2...999).map { "\(base) \($0)" + (end.isEmpty ? "" : "." + end) }
        let free = names.first { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
        return folder.appendingPathComponent(free ?? UUID().uuidString + "-" + name)
    }
}

private struct ServerFileView: View {
    @ObservedObject var model: ServerFileModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 420, minHeight: 300)
        .background(Tone.floor)
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            if let parent = model.parent {
                Button { model.go(to: parent) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.secondaryAction)
                    .accessibilityLabel("Show the folder it is in").help("Show the folder it is in")
                    .keyboardShortcut(.upArrow, modifiers: .command)
            }
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(BoxFolder.short(model.item?.path ?? model.path, home: model.place.folders.home))
                    .font(Typeface.codeSmall).foregroundStyle(Tone.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                note
            }
            Spacer(minLength: Space.s)
            if model.item?.kind == .folder {
                Button("Open in editor") { ServerEditor.open(model.item?.path ?? model.path, place: model.place) }.buttonStyle(.primaryAction)
            } else if model.item != nil {
                Button("Save to Mac") { model.save() }.buttonStyle(.primaryAction).keyboardShortcut("s").disabled(isSaving)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
    }

    private var isSaving: Bool { if case .running = model.saving { true } else { false } }

    @ViewBuilder private var note: some View {
        switch model.saving {
        case .no: if let item = model.item, item.kind != .folder { caption(ServerWords.size(item.size), Tone.muted) }
        case .running(let part): caption("Saving, \(Int(part * 100))%", Tone.muted)
        case .failed(let why): caption("Not saved. " + why, Palette.failed)
        case .done(let url):
            Button("Saved in \(url.deletingLastPathComponent().lastPathComponent). Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .buttonStyle(.link).font(Typeface.caption)
        }
    }

    private func caption(_ text: String, _ tone: Color) -> some View { Text(text).font(Typeface.caption).foregroundStyle(tone) }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .loading: ProgressView().controlSize(.small).accessibilityLabel("Loading from your server")
        case .failed(let why): message(why) { Button("Try again") { model.load() }.buttonStyle(.secondaryAction).keyboardShortcut("r") }
        case .closed(let why): message(why) { EmptyView() }
        case .folder(let entries, let isCut): folder(entries, isCut: isCut)
        case .page(let data, let kind, let mime, let isCut):
            VStack(spacing: 0) {
                if isCut { caption("Only the first \(ServerWords.size(data.count)) are shown. Save to Mac has all of it.", Tone.muted).padding(Space.xs) }
                if data.isEmpty { message("This file is empty.") { EmptyView() } } else { ServerPageView(data: data, kind: kind, mime: mime) }
            }
        }
    }

    private func message(_ text: String, @ViewBuilder _ action: () -> some View) -> some View {
        VStack(spacing: Space.m) {
            Text(text).font(Typeface.body).foregroundStyle(Tone.muted).multilineTextAlignment(.center)
            action()
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func folder(_ entries: [ServerFiles.Entry], isCut: Bool) -> some View {
        if entries.isEmpty { message("This folder is empty.") { EmptyView() } } else {
            List {
                ForEach(entries, id: \.name) { entry in
                    Button { model.go(to: (model.item?.path ?? model.path) + "/" + entry.name) } label: {
                        HStack(spacing: Space.s) {
                            Image(systemName: entry.isFolder ? "folder" : "doc").foregroundStyle(Tone.muted).frame(width: Size.avatar)
                            Text(BoxText.printable(entry.name)).font(Typeface.body).foregroundStyle(Tone.text)
                            Spacer()
                            if !entry.isFolder { caption(ServerWords.size(entry.size), Tone.faint) }
                        }
                        .frame(minHeight: Size.button)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
                if isCut { caption("The first 2,000 are shown.", Tone.muted).listRowBackground(Color.clear) }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }
}

/// Shows a picture, PDF, page or text of the server. A page may draw itself with its own scripts, but
/// it gets nothing: no network, no file, no cookies, no other page, and its links lead nowhere.
/// Pages inside it stay empty too: a frame could have its own, untouched way out.
struct ServerPageView: NSViewRepresentable {
    let data: Data
    let kind: ServerFiles.Kind
    let mime: String

    /// Compiled by WebKit before anything is shown; without it nothing is.
    private static let noNetwork = #"""
    [{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^file:"},"action":{"type":"block"}}]
    """#

    /// Content rules don't see WebRTC, which could reach any server.
    static let noCalls = """
    for (const name of ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "WebTransport"]) {
      try { Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false }) } catch (error) {}
    }
    """

    func makeCoordinator() -> Lock { Lock() }

    func makeNSView(context: Context) -> WKWebView { Self.make(data, kind: kind, mime: mime, lock: context.coordinator) }

    static func make(_ data: Data, kind: ServerFiles.Kind, mime: String, lock: Lock) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        // The block list may not cover a connection that asks for nothing.
        store.proxyConfigurations = [LockedWebView.deadEnd()]
        configuration.websiteDataStore = store
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // The script below only takes the names away; this turns calls off in WebKit itself. On a system
        // without that switch the page is shown without its scripts, which nothing can call from.
        let hasNoCalls = LockedWebView.turnOff("PeerConnection", in: configuration.preferences)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = kind == .html && hasNoCalls
        configuration.userContentController.addUserScript(WKUserScript(source: noCalls, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = lock
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "tako-server-file", encodedContentRuleList: noNetwork) { [weak view] rules, _ in
            guard let view, let rules, let nowhere = URL(string: "about:blank") else { return }
            view.configuration.userContentController.add(rules)
            view.load(data, mimeType: mime, characterEncodingName: "utf-8", baseURL: nowhere)
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    final class Lock: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url?.scheme == "about" ? .allow : .cancel)
        }
    }
}
