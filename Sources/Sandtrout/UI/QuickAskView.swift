import AppKit
import SwiftUI

/// ⌃⌥Space from anywhere: type a task, press Return, and an agent starts on it in its own
/// worktree while you stay in whatever you were doing.
struct QuickAskView: View {
    @ObservedObject var store: SessionStore
    let dismiss: () -> Void
    @AppStorage("quickAskKind") private var kindName = SessionKind.claude.rawValue
    @AppStorage("quickAskFolder") private var savedFolder = ""
    /// Which agents are installed, for previews; nil asks the PATH.
    var installedKinds: Set<SessionKind>? = nil
    @ObservedObject private var installed = InstalledAgents.shared
    @State private var text = ""
    @State private var pendingFiles = 0
    @FocusState private var focused: Bool

    /// The saved folder, if it still exists, or the newest one a terminal works in.
    private var knownFolder: String? {
        if !savedFolder.isEmpty, startsOnServer || FileManager.default.fileExists(atPath: expandTilde(savedFolder)) { return savedFolder }
        return folders.first
    }

    private var launchBlock: LaunchBlock? {
        LaunchBlock.quickAsk(kind: kind, installed: startsOnServer || installedKinds.map { $0.contains(kind) } ?? installed.isInstalled(kind),
                             hasFolder: knownFolder != nil)
    }

    /// Then what is installed on this Mac doesn't matter.
    private var startsOnServer: Bool { store.startsNewAgentsOnServer }

    private var kind: SessionKind { SessionKind(rawValue: kindName).flatMap { $0.isAgent ? $0 : nil } ?? .claude }

    private var folders: [String] {
        let roots = store.sessions.reversed().map { $0.git.map(GitInfo.mainRoot) ?? $0.spec.cwd }
        return Array(NSOrderedSet(array: roots).array as? [String] ?? [])
    }

    private var folder: String { knownFolder ?? NSHomeDirectory() }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                WaveMark(isSmall: true).frame(width: Size.avatar, height: Size.avatar)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - Space.xs }
                TextField("Ask a new maker…", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Typeface.title.weight(.regular))
                    .lineLimit(1...6)
                    .focused($focused)
                    .onSubmit(submit)
                    .acceptsAttachments($text, forNewAgentOf: store, pending: $pendingFiles)
            }
            HStack(spacing: Space.s) {
                SegmentedTabs(options: [(SessionKind.claude.rawValue, "Claude Code"), (SessionKind.codex.rawValue, "Codex"), (SessionKind.agy.rawValue, "Antigravity")],
                              selection: $kindName)
                    .fixedSize()
                GlowMenuButton(menu: folderMenu) {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "folder").accessibilityHidden(true)
                        Text(URL(fileURLWithPath: expandTilde(folder)).lastPathComponent).lineLimit(1)
                        Image(systemName: "chevron.down").font(Typeface.micro).accessibilityHidden(true)
                    }
                    .font(Typeface.callout)
                    .padding(.horizontal, Space.s)
                    .frame(height: Size.button)
                }
                .fixedSize()
                .help(abbreviateHome(folder))
                Spacer()
                HStack(spacing: Space.xs) { KeyboardHint(keys: "esc"); Text("Close") }
                Button(action: submit) {
                    HStack(spacing: Space.xs) {
                        Text(pendingFiles > 0 ? "Attaching…" : "Start")
                        if pendingFiles == 0 { Image(systemName: "return").accessibilityHidden(true) }
                    }
                }
                .buttonStyle(.primaryAction)
                .disabled(!canStart)
                .help("Start (Return)")
                .accessibilityLabel(pendingFiles > 0 ? "Attaching files" : launchBlock == nil ? "Start the maker" : "Start is unavailable")
            }
            .font(Typeface.caption)
            .foregroundStyle(Tone.muted)
            if let launchBlock {
                LaunchBlockRow(block: launchBlock) { launchBlock.perform(newAgent: newAgent) }
            }
        }
        .padding(Space.l)
        .frame(width: 640)
        .foregroundStyle(Tone.text)
        .floatingSurface(cornerRadius: Radius.panel)
        .onAppear {
            focused = true
            if installedKinds == nil { installed.refresh() }
        }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private var canStart: Bool {
        launchBlock == nil && pendingFiles == 0 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Recent folders only: an open panel would take focus and close Quick Ask.
    private func folderMenu() -> NSMenu {
        let (folders, current) = (self.folders, folder)
        return GlowLiveMenu("Folder") {
            if folders.isEmpty { return [.note("No folders yet. Start a maker in Sandtrout first.")] }
            return folders.map { dir in GlowMenuItem(abbreviateHome(dir), chosen: dir == current) { savedFolder = dir } }
        }
    }

    private func submit() {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canStart else { return }
        // Settings ▸ "New agents start with" covers agents started from here too.
        let options = AppSettings.defaultMode.map { AgentOptions(mode: $0) }
        let (store, kind, folder) = (self.store, self.kind, self.folder)
        Task { @MainActor in
            let models = await Task.detached { ModelMemory.choices(folder: folder) }.value
            store.dispatch(task, kinds: [kind], cwd: folder, options: options, models: models)
        }
        text = ""
        dismiss()
    }

    /// Brings Sandtrout forward with the New Terminal sheet, to pick the first agent's folder.
    private func newAgent() {
        dismiss()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.sendAction(#selector(AppDelegate.newSession(_:)), to: nil, from: nil)
    }
}
