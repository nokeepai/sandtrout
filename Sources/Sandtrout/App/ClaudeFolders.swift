import Foundation

/// Looks for conversations as `claude --resume` does: only in the folder named after the session's real directory. The app's
/// own search looks through every folder, and would find one that Claude Code no longer does.
struct ClaudeFolders {
    /// A directory a session may have worked in, and where its conversation is.
    struct Place {
        /// "cwd" or "worktree".
        let kind: String
        /// The real path.
        let directory: String
        let projects: URL
        /// The folder that holds the conversation; nil when there is none.
        var folder: String?
        /// Claude Code finds it there. False for a long name with another sum than expected.
        var isFound = false
        var conversation: MoveInventory.Conversation?
    }

    let home: URL
    let data: URL
    private var listed: [String: [String]] = [:]

    init(home: URL, data: URL) {
        self.home = home
        self.data = data
    }

    private static let longestName = 200
    /// The Claude Code whose rule `claudeFolder` follows. scripts/check-move.sh compares it with the installed one.
    static let measuredWith = "2.1.358"

    /// Claude Code's name for a directory's folder in `projects`, or nil when it isn't certain. Every UTF-16 unit that is no
    /// letter or digit becomes "-"; past 200 of them the rest is cut off and a sum of the whole path added.
    /// Measured in a made-up home. There an accent of its own stayed one; a Mac may join it to its
    /// letter first, so such a path isn't certain.
    static func claudeFolder(for realPath: String) -> String? {
        let units = Array(realPath.utf16)
        guard units == Array(realPath.precomposedStringWithCanonicalMapping.utf16) else { return nil }
        let name = String(units.map { unit in
            UInt8(exactly: unit).flatMap { isLetterOrDigit($0) ? Character(UnicodeScalar($0)) : nil } ?? "-"
        })
        guard units.count > longestName else { return name }
        let sum = units.reduce(Int32(0)) { $0 &* 31 &+ Int32($1) }
        return "\(name.prefix(longestName))-\(String(sum.magnitude, radix: 36))"
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// The directories of a saved session, deleted ones too. None for one that isn't Claude Code's or runs on a server.
    mutating func places(of saved: [String: Any]) throws -> [Place] {
        guard saved["kind"] as? String == "claude", saved["cloud"] as? Bool != true,
              let conversation = saved["agentSessionId"] as? String, Self.isPlain(conversation),
              let cwd = saved["cwd"] as? String, let projects = account(saved["account"] as? String) else { return [] }
        let start = cwd == "~" || cwd.hasPrefix("~/") ? home.path + cwd.dropFirst() : cwd
        var directories = [("cwd", start)]
        if let name = saved["worktreeName"] as? String { directories.append(("worktree", "\(start)/.claude/worktrees/\(name)")) }
        var places: [Place] = []
        for (kind, directory) in directories {
            var place = Place(kind: kind, directory: MoveInventory.futurePath(directory), projects: projects)
            try find("\(conversation).jsonl", for: &place)
            places.append(place)
        }
        return places
    }

    /// The real directories of all saved sessions, whether or not they have a conversation yet.
    static func directories(home: URL, data: URL) throws -> Set<String> {
        var claude = ClaudeFolders(home: home, data: data)
        let saved = try MoveInventory.savedList("sessions.json", in: data) + ((try? MoveInventory.savedList("closed.json", in: data)) ?? [])
        return Set(try saved.flatMap { try claude.places(of: $0).map(\.directory) })
    }

    private static func isPlain(_ name: String) -> Bool { !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") }

    private func account(_ id: String?) -> URL? {
        guard let id, id != "default" else { return home.appendingPathComponent(".claude/projects") }
        return Self.isPlain(id) ? data.appendingPathComponent("accounts/claude/\(id)/projects") : nil
    }

    private mutating func find(_ file: String, for place: inout Place) throws {
        let names = try listed[place.projects.path] ?? MoveInventory.list(place.projects)
        listed[place.projects.path] = names
        let sure = Self.claudeFolder(for: place.directory)
        // The likely names, should the certain one not hold it.
        let plain = AgentTranscript.projectFolder(place.directory), start = plain.prefix(Self.longestName) + "-"
        let likely = names.filter { $0 != sure && ($0 == plain || (plain.utf8.count > Self.longestName && $0.hasPrefix(start))) }
        for name in (sure.map { [$0] } ?? []) + likely where names.contains(name) {
            guard try MoveInventory.list(place.projects.appendingPathComponent(name)).contains(file) else { continue }
            place.folder = name
            let path = place.projects.appendingPathComponent(name).appendingPathComponent(file).resolvingSymlinksInPath().path
            let facts = try? FileManager.default.attributesOfItem(atPath: path)
            place.conversation = .init(number: facts?[.systemFileNumber] as? Int ?? 0, size: facts?[.size] as? Int ?? 0)
            place.isFound = name == sure || sure == nil
            return
        }
    }
}
