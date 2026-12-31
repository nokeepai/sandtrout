import Foundation

/// Agent CLIs write down which folders they trust by path. When the app's data folder gets a new name,
/// its worktrees and the leader's folder are the same folders under paths no CLI has seen, and each
/// agent there would stop at "trust this folder?". So what was trusted under the old path is trusted
/// under the new one: only those folders, and only where the old path was trusted.
///
/// These are the user's files. An entry is added as text and every other byte stays; a file that can't
/// be read as what it should be, or that changes meanwhile, is left alone and tried at the next launch.
/// Each file is done once: trust the user takes back later stays taken back.
enum CarriedTrust {
    /// Runs before agents may start (AgentIntegration.install). Does nothing while the folder has its old name.
    static func runAtLaunch(support: URL = ControlPaths.supportDirectory,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard !TestHost.isActive, (environment["HT_HOME"] ?? "").isEmpty else { return }
        run(support: support, home: home, defaults: .standard)
    }

    /// The files that are done, by path.
    static let doneKey = "trustCarriedIn"

    static func run(support: URL, home: URL, defaults: UserDefaults) {
        guard support.deletingLastPathComponent().standardizedFileURL.path == home.standardizedFileURL.path,
              !OutsideNames.oldDataFolders.contains(support.lastPathComponent) else { return }
        // Only an old name that leads to this very folder: a separate one still there has worktrees of its
        // own, and trust in those says nothing about the ones here.
        let real = support.resolvingSymlinksInPath().path, new = support.path
        let old = OutsideNames.oldDataFolders.map { home.appendingPathComponent($0) }
            .filter { $0.resolvingSymlinksInPath().path == real }.map(\.path)
        guard !old.isEmpty else { return }
        var done = Set(defaults.stringArray(forKey: doneKey) ?? [])
        func carry(_ file: URL, _ change: (Data) -> Data?) {
            guard !done.contains(file.path), FileManager.default.fileExists(atPath: file.path), rewrite(file, change) else { return }
            done.insert(file.path)
            defaults.set(done.sorted(), forKey: doneKey)
        }
        let accounts = support.appendingPathComponent("accounts")
        for file in [home.appendingPathComponent(".claude.json")] + files(".claude.json", in: accounts.appendingPathComponent("claude")) {
            carry(file) { claude($0, from: old, to: new) }
        }
        for file in [home.appendingPathComponent(".codex/config.toml")] + files("config.toml", in: accounts.appendingPathComponent("codex")) {
            carry(file) { codex($0, from: old, to: new) }
        }
        carry(home.appendingPathComponent(".gemini/antigravity-cli/settings.json")) { agy($0, from: old, to: new) }
    }

    private static func files(_ name: String, in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            .map { folder.appendingPathComponent($0).appendingPathComponent(name) }
    }

    // MARK: - Changing a file

    /// One rename(2) over the file a link leads to, with its permissions. True when the file is as it should
    /// be now: written, or `change` had nothing to add and gave back what it got. Nil from `change` means it
    /// can't be read. `beforeReplacing` is for tests.
    @discardableResult
    static func rewrite(_ file: URL, beforeReplacing: () -> Void = {}, _ change: (Data) -> Data?) -> Bool {
        let files = FileManager.default, file = file.resolvingSymlinksInPath()
        guard let before = try? Data(contentsOf: file), let after = change(before) else { return false }
        if after == before { return true }
        let mode = (try? files.attributesOfItem(atPath: file.path))?[.posixPermissions] ?? 0o600
        let part = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).part")
        defer { try? files.removeItem(at: part) }
        guard files.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: mode]),
              (try? after.write(to: part)) != nil, (try? Data(contentsOf: part)) == after else { return false }
        beforeReplacing()
        // The CLI may have saved it in the meantime: its version stands.
        guard (try? Data(contentsOf: file)) == before else { return false }
        return rename(part.path, file.path) == 0
    }

    /// The path under the new folder, or nil when it isn't in an old one.
    static func moved(_ path: String, from old: [String], to new: String) -> String? {
        old.first { path == $0 || path.hasPrefix($0 + "/") }.map { new + path.dropFirst($0.count) }
    }

    // MARK: - Claude: projects["<path>"].hasTrustDialogAccepted

    /// The whole entry is copied, as it stands: it also holds the folder's own MCP servers and tools.
    static func claude(_ data: Data, from old: [String], to new: String) -> Data? {
        guard var config = object(data) else { return nil }
        if config["projects"] == nil { return data }
        guard var projects = config["projects"] as? [String: Any] else { return nil }
        let text = [UInt8](data)
        guard let root = JSONSpans.start(text), let span = only("projects", in: JSONSpans.members(text, at: root)),
              let members = JSONSpans.members(text, at: span.value.lowerBound) else { return nil }
        var added: [(at: Int, bytes: [UInt8])] = []
        // Newest folder first: where two old paths lead to one new one its entry decides, also by a no.
        var decided = Set<String>()
        for folder in old {
            for member in members {
                guard let path = moved(member.key, from: [folder], to: new), projects[path] == nil, decided.insert(path).inserted,
                      let entry = projects[member.key] as? [String: Any], entry["hasTrustDialogAccepted"] as? Bool == true,
                      let name = quoted(path) else { continue }
                projects[path] = entry
                added.append((member.value.upperBound, Array(",".utf8) + JSONSpans.space(text, before: member.start) + name
                    + Array(text[member.keyEnd..<member.value.upperBound])))
            }
        }
        config["projects"] = projects
        return inserted(added, into: text, expecting: config)
    }

    // MARK: - agy: trustedWorkspaces

    static func agy(_ data: Data, from old: [String], to new: String) -> Data? {
        guard var settings = object(data) else { return nil }
        if settings["trustedWorkspaces"] == nil { return data }
        guard var trusted = settings["trustedWorkspaces"] as? [String] else { return nil }
        let text = [UInt8](data)
        guard let root = JSONSpans.start(text), let span = only("trustedWorkspaces", in: JSONSpans.members(text, at: root)) else { return nil }
        var names: [[UInt8]] = []
        for path in trusted {
            guard let next = moved(path, from: old, to: new), !trusted.contains(next), let name = quoted(next) else { continue }
            trusted.append(next)
            names.append(name)
        }
        settings["trustedWorkspaces"] = trusted
        // After the last one, which is there: a path was found among them.
        var end = span.value.upperBound - 1
        while end > 0, JSONSpans.isSpace(text[end - 1]) { end -= 1 }
        return inserted(names.map { (end, Array(", ".utf8) + $0) }, into: text, expecting: settings)
    }

    // MARK: - Codex: [projects."<path>"] trust_level = "trusted"

    /// Tables are added at the end. Only paths Codex itself wrote as such a table are carried, so
    /// `projects` can't be of a form that one more table would break.
    static func codex(_ data: Data, from old: [String], to new: String) -> Data? {
        // An odd number of these is an unfinished string: what is added would become part of it.
        guard let text = String(data: data, encoding: .utf8),
              [#"""""#, "'''"].allSatisfy({ (text.components(separatedBy: $0).count - 1) % 2 == 0 }) else { return nil }
        var added: [String] = []
        for path in FolderTrust.codexTrusted(text) where !path.contains("\\") {
            guard let index = old.firstIndex(where: { path == $0 || path.hasPrefix($0 + "/") }) else { continue }
            let next = new + path.dropFirst(old[index].count), inside = path.dropFirst(old[index].count)
            // The newest name that is there decides, also by a no, and however it is written.
            guard !old[..<index].contains(where: { text.contains("\"\($0)\(inside)\"") || text.contains("'\($0)\(inside)'") }), !text.contains("\"\(next)\""), !text.contains("'\(next)'"),
                  !added.contains(next) else { continue }
            added.append(next)
        }
        guard !added.isEmpty else { return data }
        let tables = added.sorted().map { "\n[projects.\"\($0)\"]\ntrust_level = \"trusted\"\n" }.joined()
        return Data((text + (text.hasSuffix("\n") ? "" : "\n") + tables).utf8)
    }

    // MARK: - JSON

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Nil when it is there twice: readers differ on which one counts.
    private static func only(_ key: String, in members: [JSONSpans.Member]?) -> JSONSpans.Member? {
        let found = (members ?? []).filter { $0.key == key }
        return found.count == 1 ? found[0] : nil
    }

    private static func quoted(_ text: String) -> [UInt8]? {
        (try? JSONSerialization.data(withJSONObject: [text], options: .withoutEscapingSlashes)).map { Array($0.dropFirst().dropLast()) }
    }

    /// The text with the pieces in it, or nil when that doesn't read as expected.
    private static func inserted(_ pieces: [(at: Int, bytes: [UInt8])], into text: [UInt8], expecting: [String: Any]) -> Data? {
        guard !pieces.isEmpty else { return Data(text) }
        var result: [UInt8] = [], from = 0
        for (_, piece) in pieces.enumerated().sorted(by: { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }) {
            result += text[from..<piece.at] + piece.bytes
            from = piece.at
        }
        let data = Data(result + text[from...])
        guard let read = object(data), NSDictionary(dictionary: read).isEqual(NSDictionary(dictionary: expecting)) else { return nil }
        return data
    }
}

/// Where the members of an object stand in JSON text already known to be valid.
enum JSONSpans {
    struct Member {
        var key: String
        /// Of the key's opening quote.
        var start: Int
        /// Just behind its closing quote.
        var keyEnd: Int
        var value: Range<Int>
    }

    static func isSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }

    /// The first thing that isn't space.
    static func start(_ text: [UInt8]) -> Int? { text.firstIndex { !isSpace($0) } }

    /// The space before a place, so what is added stands like its neighbour.
    static func space(_ text: [UInt8], before place: Int) -> [UInt8] {
        var from = place
        while from > 0, isSpace(text[from - 1]) { from -= 1 }
        return Array(text[from..<place])
    }

    static func members(_ text: [UInt8], at start: Int) -> [Member]? {
        guard start < text.count, text[start] == UInt8(ascii: "{") else { return nil }
        var members: [Member] = [], place = start + 1
        while true {
            place = skipSpace(text, place)
            guard place < text.count else { return nil }
            if text[place] == UInt8(ascii: "}") { return members }
            if text[place] == UInt8(ascii: ",") { place += 1; continue }
            guard let keyEnd = stringEnd(text, place),
                  let key = (try? JSONSerialization.jsonObject(with: Data([0x5B] + text[place..<keyEnd] + [0x5D]))) as? [String] else { return nil }
            var value = skipSpace(text, keyEnd)
            guard value < text.count, text[value] == UInt8(ascii: ":") else { return nil }
            value = skipSpace(text, value + 1)
            guard let end = valueEnd(text, value) else { return nil }
            members.append(Member(key: key[0], start: place, keyEnd: keyEnd, value: value..<end))
            place = end
        }
    }

    private static func skipSpace(_ text: [UInt8], _ from: Int) -> Int {
        var place = from
        while place < text.count, isSpace(text[place]) { place += 1 }
        return place
    }

    private static func stringEnd(_ text: [UInt8], _ from: Int) -> Int? {
        guard from < text.count, text[from] == UInt8(ascii: "\"") else { return nil }
        var place = from + 1
        while place < text.count {
            if text[place] == UInt8(ascii: "\\") { place += 2; continue }
            if text[place] == UInt8(ascii: "\"") { return place + 1 }
            place += 1
        }
        return nil
    }

    private static func valueEnd(_ text: [UInt8], _ from: Int) -> Int? {
        var place = from, depth = 0
        while place < text.count {
            switch text[place] {
            case UInt8(ascii: "\""):
                guard let end = stringEnd(text, place) else { return nil }
                place = end
                if depth == 0 { return place }
                continue
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                // The end of what a number or a word stands in.
                if depth == 0 { return place }
                depth -= 1
                if depth == 0 { return place + 1 }
            case UInt8(ascii: ","), 0x20, 0x09, 0x0A, 0x0D:
                if depth == 0 { return place }
            default: break
            }
            place += 1
        }
        return nil
    }
}
