import AppKit

extension SessionStore {
    /// Where the owner's new agents start, as far as it can be said before the project is known (startsOnBrain).
    var startsNewAgentsOnServer: Bool { brain?.isOn == true && !MacAgents.areOn }
}

/// Files and pictures of this Mac for an agent on a server: they are copied there first, and the
/// agent gets the server's path. Only what the owner dropped or pasted, never what the server asks for.
enum ServerUploads {
    enum Item {
        case file(URL)
        case picture(Data)
    }

    static let most = 20

    /// The files or the picture on a pasteboard; nil when it holds text, which goes in as text.
    static func items(on pasteboard: NSPasteboard) -> [Item]? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty, urls.allSatisfy(\.isFileURL) {
            return urls.map(Item.file)
        }
        // Programs put a picture of copied text beside it: the text is what is meant. A picture copied
        // in Safari has its address with it, but not as text.
        guard pasteboard.string(forType: .string) == nil, let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else { return nil }
        return [.picture(data)]
    }

    /// The paths on the server, in order, of those that arrived. What didn't is told to the owner.
    @MainActor static func send(_ items: [Item], for session: TerminalSession) async -> [String] {
        guard let place = ServerPlace.of(session) else {
            ServerWords.report("Nothing was sent.", "\(session.label)'s server isn't connected.")
            return []
        }
        return await send(items, through: place.files)
    }

    /// Paths of this Mac as the next new agent can read them: the server's, once the files are there,
    /// when new agents start there. Otherwise they stay as they are.
    @MainActor static func paths(_ onMac: [String], forNewAgentOf store: SessionStore?, through files: ServerFiles = ServerPlace.service) async -> [String] {
        guard !onMac.isEmpty, let store, store.startsNewAgentsOnServer, let brain = store.brain else { return onMac }
        guard brain.session.isLive else {
            store.report(UserFacingError(headline: "Nothing was sent.", detail: BrainWords.unreachable(brain.status)))
            return []
        }
        return await send(onMac.map { .file(URL(fileURLWithPath: $0)) }, through: files)
    }

    @MainActor private static func send(_ items: [Item], through files: ServerFiles) async -> [String] {
        guard items.count <= most else {
            ServerWords.report("Nothing was sent.", "Up to \(most) files go at once.")
            return []
        }
        var paths: [String] = []
        for item in items {
            do { paths.append(try await send(item, through: files)) }
            catch { ServerWords.report("\(name(of: item)) didn't get to the server.", why(error)) }
        }
        return paths
    }

    private static func send(_ item: Item, through files: ServerFiles) async throws -> String {
        switch item {
        case .file(let url):
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw Problem.folder }
            return try await files.send(url, as: safeName(url.lastPathComponent))
        case .picture(let data):
            let url = URL(fileURLWithPath: try Attachments.save(imageData: data))
            return try await files.send(url, as: safeName(url.lastPathComponent))
        }
    }

    enum Problem: Error { case folder }

    private static func why(_ error: Error) -> String {
        if case Problem.folder = error { return "Only files can be dropped here, no folders." }
        if case ServerFiles.Failure.tooLarge(let most) = error { return "Files up to \(ServerWords.size(most)) can be sent." }
        return ServerWords.why(error)
    }

    private static func name(of item: Item) -> String {
        guard case .file(let url) = item else { return "The picture" }
        return url.lastPathComponent
    }

    /// Plain letters only: agents and shells read the path without quotes.
    static func safeName(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let plain = String(name.map { allowed.contains($0) ? $0 : "-" })
        let start = String(plain.drop { "-.".contains($0) })
        let end = (start as NSString).pathExtension.prefix(12), base = (start as NSString).deletingPathExtension.prefix(80)
        guard !base.isEmpty else { return "file" }
        return end.isEmpty ? String(base) : base + "." + end
    }
}
