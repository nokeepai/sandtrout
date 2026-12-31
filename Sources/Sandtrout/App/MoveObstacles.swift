import Foundation

/// Whatever would make the move fail, found before anything is moved. Only reads.
enum MoveObstacles {
    /// Plain sentences; empty when nothing is in the way. `source` is the data folder now, `data` where it goes.
    static func find(_ source: URL, _ data: URL) throws -> [String] {
        do {
            _ = try MoveInventory.read(source)
            return try closedPlaces(source, data) + forgotten(source, data)
        } catch let error as MoveInventory.Unreadable {
            return [error.localizedDescription]
        }
    }

    private static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // MARK: - Rights

    /// Folders the move changes and may not.
    private static func closedPlaces(_ source: URL, _ data: URL) throws -> [String] {
        let home = data.deletingLastPathComponent(), library = home.appendingPathComponent("Library")
        let support = library.appendingPathComponent("Application Support"), caches = library.appendingPathComponent("Caches")
        // The backup goes there in any case.
        var places = [home, support]
        for name in LegacyNames.browserCaches {
            let old = caches.appendingPathComponent(name)
            // It changes its parent folder, which writes in the folder itself too.
            if isFolder(old), !isLink(old) { places += [caches, old.deletingLastPathComponent(), old] }
        }
        if !isLink(source) { places += try conversationPlaces(source, home) }
        var seen: Set<String> = []
        return places.compactMap { place in
            let nearest = nearestFolder(place)
            guard seen.insert(nearest.path).inserted, access(nearest.path, W_OK | X_OK) != 0 else { return nil }
            return "“\(nearest.path)” can’t be changed by this user, and the move has to write there."
        }
    }

    /// Claude Code's `projects` that hold folders named after the data folder, and those folders.
    private static func conversationPlaces(_ source: URL, _ home: URL) throws -> [URL] {
        let accounts = source.appendingPathComponent("accounts/claude")
        let roots = [home.appendingPathComponent(".claude")] + (try MoveInventory.list(accounts)).map(accounts.appendingPathComponent)
        let realHome = MoveInventory.realPath(home.path) ?? home.path
        let starts = LegacyNames.dataFolders.map { AgentTranscript.projectFolder("\(realHome)/\($0)") }
        return try roots.map { $0.appendingPathComponent("projects") }.filter { projects in
            try MoveInventory.list(projects).contains { name in starts.contains { name == $0 || name.hasPrefix($0 + "-") } }
        }
    }

    /// The folder itself, or the one it would be made in.
    private static func nearestFolder(_ place: URL) -> URL {
        var place = place
        while !FileManager.default.fileExists(atPath: place.path), place.path != "/" { place.deleteLastPathComponent() }
        return place
    }

    // MARK: - Conversations

    /// Agents that would forget theirs, with the reason.
    private static func forgotten(_ source: URL, _ data: URL) throws -> [String] {
        // A link's target keeps its path, so Claude Code's folders keep their names.
        guard !isLink(source) else { return [] }
        let root = MoveInventory.realPath(source.path) ?? source.path
        let home = data.deletingLastPathComponent()
        let newRoot = (MoveInventory.realPath(home.path) ?? home.path) + "/" + data.lastPathComponent
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        var damaged: [String: Data] = [:]
        let saved = try MoveInventory.sessionList(in: rootURL) + MoveInventory.lenientList("closed.json", in: rootURL, damaged: &damaged)

        var claude = ClaudeFolders(home: source.deletingLastPathComponent(), data: rootURL)
        var agents: [String: Set<String>] = [:]
        for (id, session) in MoveInventory.named(saved) {
            for place in try claude.places(of: session) where place.directory == root || place.directory.hasPrefix(root + "/") {
                guard let reason = try reason(place, newDirectory: newRoot + place.directory.dropFirst(root.count)) else { continue }
                let label = session["label"] as? String ?? ""
                agents[reason, default: []].insert(label.isEmpty ? "session \(id)" : "@\(label)")
            }
        }
        return agents.map { "\($0.value.sorted().joined(separator: ", ")): \($0.key)" }.sorted()
    }

    /// Why the conversation at `place` couldn't be found from `newDirectory`; nil when it can, or when there is none.
    private static func reason(_ place: ClaudeFolders.Place, newDirectory: String) throws -> String? {
        guard let old = place.folder else { return nil }
        guard place.isFound, ClaudeFolders.claudeFolder(for: place.directory) != nil,
              let new = ClaudeFolders.claudeFolder(for: newDirectory) else {
            return "Claude Code’s name for the conversation folder can’t be worked out, so the conversation would be lost from view. "
                + "The folder is “\(old)”."
        }
        let from = place.projects.appendingPathComponent(old), to = place.projects.appendingPathComponent(new)
        guard let file = try clash(from, to) else { return nil }
        return "Claude Code has a different “\(file)” under the old and the new name. The folders are “\(old)” and “\(new)”."
    }

    /// The first file that is in both folders and isn't the same, by its place in them. Folders are looked through.
    static func clash(_ one: URL, _ other: URL) throws -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: other.path) else { return nil }
        let both = Set(try MoveInventory.list(one)).intersection(try MoveInventory.list(other)).sorted()
        for name in both where name != ".DS_Store" {
            let first = one.appendingPathComponent(name), second = other.appendingPathComponent(name)
            // Of a link itself, not of what it leads to.
            let facts = try fm.attributesOfItem(atPath: first.path), others = try fm.attributesOfItem(atPath: second.path)
            if let number = facts[.systemFileNumber] as? Int, number == others[.systemFileNumber] as? Int { continue }
            let kind = facts[.type] as? FileAttributeType
            guard kind == others[.type] as? FileAttributeType else { return name }
            if kind == .typeDirectory {
                if let inner = try clash(first, second) { return "\(name)/\(inner)" }
            } else if !fm.contentsEqual(atPath: first.path, andPath: second.path) {
                return name
            }
        }
        return nil
    }
}
