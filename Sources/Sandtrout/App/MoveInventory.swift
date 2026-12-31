import Foundation

/// What a data folder holds, read before and after the move and compared. It names things by id or by their place inside
/// the folder, never by full path: the move changes those.
///
/// It can be saved, so that a launch after a crash can still compare.
/// A file that is there and can't be read is an error. Counted as empty, it would pass for "nothing is missing".
struct MoveInventory: Codable, Equatable {
    struct Session: Codable, Equatable {
        var label: String
        var isMaker = false
        var isLeader = false
    }

    /// Which file it is: another one under the same name is another conversation.
    struct Conversation: Codable, Equatable {
        var number: Int
        var size: Int

        /// A new name or a second one keeps the number, and so does an agent that writes on.
        func isSame(as other: Conversation?) -> Bool { other.map { $0.number == number || $0.size == size } ?? false }
    }

    struct Unreadable: LocalizedError, Equatable {
        let name: String
        let reason: String
        var errorDescription: String? { "“\(name)” can’t be read: \(reason)" }
    }

    /// By id: the open ones, and those that were closed and can be opened again.
    var sessions: [String: Session] = [:]
    var closed: [String: Session] = [:]
    /// Names by id.
    var rings: [String: String] = [:]
    /// Entries without an id. The app keeps what it can't read, so here they are only counted.
    var unnamed = 0
    /// "project/name".
    var worktrees: Set<String> = []
    /// "claude/work".
    var accounts: Set<String> = []
    /// The leader's own files, by their place in the data folder.
    var leaderFiles: Set<String> = []
    /// The folders and saved lists at the top.
    var entries: Set<String> = []
    /// Where Claude Code finds a session's conversation: "<session id> cwd" or "<session id> worktree".
    var conversations: [String: Conversation] = [:]
    var hasServer = false
    /// Lists the app opens with although they are damaged, keeping what it can't read: compared as they are, not counted.
    var damaged: [String: Data] = [:]
}

// MARK: - Reading

extension MoveInventory {
    /// `folder` may be a link to the data. Claude Code's own folder is looked for beside it, in the home folder.
    static func read(_ folder: URL) throws -> MoveInventory {
        let root = URL(fileURLWithPath: realPath(folder.path) ?? folder.path, isDirectory: true)
        var found = MoveInventory()
        let names = try list(root)
        found.entries = Set(names.filter { isKept($0, in: root) })

        let open = try sessionList(in: root)
        let closed = lenientList("closed.json", in: root, damaged: &found.damaged)
        let rings = lenientList("groups.json", in: root, damaged: &found.damaged)
        found.sessions = named(open).mapValues(session)
        found.closed = named(closed).mapValues(session)
        found.rings = named(rings).mapValues { $0["name"] as? String ?? "" }
        found.unnamed = [open, closed, rings].reduce(0) { $0 + $1.filter { id(of: $0) == nil }.count }

        found.worktrees = try pairs(in: root.appendingPathComponent("worktrees"))
        found.accounts = try pairs(in: root.appendingPathComponent("accounts"))
        found.leaderFiles = try leaderFiles(in: root)
        found.hasServer = try names.contains("server-outbox.json") || !list(root.appendingPathComponent("dedicated/sessions")).isEmpty

        var claude = ClaudeFolders(home: folder.deletingLastPathComponent(), data: root)
        for (id, saved) in named(open + closed) {
            for place in try claude.places(of: saved) where place.isFound { found.conversations["\(id) \(place.kind)"] = place.conversation }
        }
        return found
    }

    /// Sockets and logs come and go. Folders and saved lists don't.
    private static func isKept(_ name: String, in root: URL) -> Bool {
        isFolder(root.appendingPathComponent(name)) || name.hasSuffix(".json") || name.hasSuffix(".md")
    }

    /// Without it nobody can say who was there, so this one has to be readable.
    static func sessionList(in root: URL) throws -> [[String: Any]] {
        do { return try savedList("sessions.json", in: root) } catch let error as Unreadable {
            throw Unreadable(name: error.name, reason: error.reason + " \(LegacyNames.apps[0]) still works as before and can be opened.")
        }
    }

    static func lenientList(_ name: String, in root: URL, damaged: inout [String: Data]) -> [[String: Any]] {
        do { return try savedList(name, in: root) } catch {
            damaged[name] = asItIs(root.appendingPathComponent(name))
            return []
        }
    }

    /// The bytes, or for a file nobody may read what a new name doesn't change.
    private static func asItIs(_ file: URL) -> Data {
        if let data = try? Data(contentsOf: file) { return data }
        let facts = try? FileManager.default.attributesOfItem(atPath: file.path)
        let changed = (facts?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Data("\(facts?[.systemFileNumber] ?? 0) \(facts?[.size] ?? 0) \(changed)".utf8)
    }

    static func savedList(_ name: String, in root: URL) throws -> [[String: Any]] {
        let file = root.appendingPathComponent(name)
        // Asks for the entry itself, so a link that leads nowhere is an unreadable file and not a missing one.
        guard (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil else { return [] }
        let data: Data
        do { data = try Data(contentsOf: file) } catch { throw Unreadable(name: name, reason: error.localizedDescription) }
        if data.isEmpty { return [] }
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            throw Unreadable(name: name, reason: "it is damaged.")
        }
        return list.map { $0 as? [String: Any] ?? [:] }
    }

    private static func id(of entry: [String: Any]) -> String? {
        (entry["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func named(_ list: [[String: Any]]) -> [String: [String: Any]] {
        Dictionary(list.compactMap { entry in id(of: entry).map { ($0, entry) } }, uniquingKeysWith: { first, _ in first })
    }

    private static func session(_ saved: [String: Any]) -> Session {
        let isLeader = saved["organizer"] as? Bool == true
        let isAgent = ["claude", "codex", "agy"].contains(saved["kind"] as? String ?? "")
        return Session(label: saved["label"] as? String ?? "", isMaker: isAgent && !isLeader && saved["chromeHelperFor"] == nil,
                       isLeader: isLeader)
    }

    /// The folders two levels down: "project/name".
    private static func pairs(in folder: URL) throws -> Set<String> {
        var pairs: Set<String> = []
        for outer in try list(folder) where isFolder(folder.appendingPathComponent(outer)) {
            let place = folder.appendingPathComponent(outer)
            for inner in try list(place) where isFolder(place.appendingPathComponent(inner)) { pairs.insert("\(outer)/\(inner)") }
        }
        return pairs
    }

    private static func leaderFiles(in root: URL) throws -> Set<String> {
        let folder = root.appendingPathComponent("organizer"), notes = "organizer-notes.md"
        var files: Set<String> = FileManager.default.fileExists(atPath: root.appendingPathComponent(notes).path) ? [notes] : []
        guard isFolder(folder) else { return files }
        do {
            for file in try FileManager.default.subpathsOfDirectory(atPath: realPath(folder.path) ?? folder.path) {
                files.insert("organizer/\(file)")
            }
        } catch {
            throw Unreadable(name: "organizer", reason: error.localizedDescription)
        }
        return files
    }

    /// Empty when there is no such folder; an error when it is there and can't be read.
    static func list(_ folder: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        do { return try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            throw Unreadable(name: folder.lastPathComponent, reason: error.localizedDescription)
        }
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Where `path` leads, or would lead: of a folder that was deleted, by its nearest parent. Opened again, an agent gets
    /// its worktree back at the same place.
    static func futurePath(_ path: String) -> String {
        if let real = realPath(path) { return real }
        let place = path as NSString, parent = place.deletingLastPathComponent
        guard !parent.isEmpty, parent != path else { return path }
        return (futurePath(parent) as NSString).appendingPathComponent(place.lastPathComponent)
    }

    /// Nil when nothing is there.
    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}

// MARK: - Comparing

extension MoveInventory {
    /// In plain words, what was here and isn't in `after`; nil when all of it is. More than before is fine.
    func missing(in after: MoveInventory) -> String? {
        let forgot = conversations.filter { !$0.value.isSame(as: after.conversations[$0.key]) }
            .compactMap { $0.key.split(separator: " ").first.map(String.init) }
        let known = sessions.merging(closed) { open, _ in open }
        let lost: [(one: String, many: String, names: [String])] = [
            ("conversation", "conversations", Set(forgot).map { Self.address(known[$0]?.label) }),
            ("session", "sessions", Self.lost(sessions, after.sessions) { Self.address($0.label) }),
            ("closed session", "closed sessions", Self.lost(closed, after.closed) { Self.address($0.label) }),
            ("ring", "rings", Self.lost(rings, after.rings) { $0 }),
            ("worktree", "worktrees", Array(worktrees.subtracting(after.worktrees))),
            ("account", "accounts", Array(accounts.subtracting(after.accounts))),
            ("file of Naib", "files of Naib", Array(leaderFiles.subtracting(after.leaderFiles))),
            ("saved entry", "saved entries", Array(repeating: "", count: max(0, unnamed - after.unnamed))),
            ("damaged list", "damaged lists", damaged.filter { after.damaged[$0.key] != $0.value }.map(\.key)),
            ("file or folder", "files or folders", Array(entries.subtracting(after.entries))),
        ]
        let parts = lost.filter { !$0.names.isEmpty }.map { kind in
            "\(kind.names.count) \(kind.names.count == 1 ? kind.one : kind.many)\(Self.examples(kind.names))"
        }
        return parts.isEmpty ? nil : "Missing after the move: \(parts.joined(separator: ", "))."
    }

    /// What is here, for the panel's last line. Makers on a server aren't saved on this Mac, so it says they aren't counted.
    var summary: String {
        let makers = sessions.values.filter(\.isMaker).count
        var parts: [String] = []
        if makers > 0 { parts.append("\(makers) \(makers == 1 ? "maker" : "makers")") }
        if !rings.isEmpty { parts.append("\(rings.count) \(rings.count == 1 ? "ring" : "rings")") }
        if !leaderFiles.isEmpty || sessions.values.contains(where: \.isLeader) { parts.append("Naib") }
        let isOne = parts.count == 1 && (makers == 1 || rings.count == 1 || parts == ["Naib"])
        let words = parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1] : parts.first
        let here = words.map { "\($0) \(isOne ? "is" : "are") here." } ?? "Your settings and files are here."
        return hasServer ? here + " Makers on your server stay there and aren’t counted." : here
    }

    private static func lost<Value>(_ before: [String: Value], _ after: [String: Value], name: (Value) -> String) -> [String] {
        before.filter { after[$0.key] == nil }.map { name($0.value) }
    }

    private static func address(_ label: String?) -> String {
        label.flatMap { $0.isEmpty ? nil : "@\($0)" } ?? ""
    }

    private static func examples(_ names: [String]) -> String {
        let shown = names.filter { !$0.isEmpty }.sorted().prefix(3)
        guard !shown.isEmpty else { return "" }
        return " (\(shown.joined(separator: ", "))\(names.count > shown.count ? " and others" : ""))"
    }
}
