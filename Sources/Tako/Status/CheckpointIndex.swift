import CryptoKit
import Foundation

/// Snapshots start from a copy of the real index, which knows nothing of untracked files, so Git
/// would hash every one of them again each time (12 s for 61,000 files). This keeps what the last
/// snapshot learned about them and puts it into the next copy.
///
/// The real index stays the only word on what is tracked, and Git's own listing the only word on
/// what is untracked and not ignored: nothing here is ever a reason for a file to be in a
/// snapshot, only a hash Git needn't work out again. So a branch switch, a reset or a new ignore
/// rule can't make the two drift apart. Whatever isn't certain is left for Git to hash.
///
/// One per workspace, not per session: it describes files on disk, which agents in a folder share.
struct UntrackedCache {
    /// In the workspace's own git dir, so a worktree's goes away with it.
    static let fileName = "kuronami-untracked"
    /// Hashing fewer than this takes less time than keeping count of them.
    static let worthwhile = (files: 100, bytes: Int64(8 << 20))

    private let file: String
    private let rules: String
    private let tracked: GitIndex
    /// Untracked files that go into a snapshot, by name.
    private let wanted: Set<[UInt8]>
    /// The ones that are as the last snapshot saw them.
    private let known: [GitIndex.Entry]
    private let knownPaths: Set<[UInt8]>
    private let isCurrent: Bool

    /// `index` is the copy of the real one. Nil when there is little to save, or any doubt that the
    /// outcome would be the same: an index with entries only some of Git's rules apply to (sparse,
    /// split, unmerged, intent-to-add), or a filter that may answer differently each time.
    init?(place: Checkpoints.Place, path: String, index: String, others: [Checkpoints.Untracked]) {
        let small = others.filter(\.isSaved)
        guard small.count >= Self.worthwhile.files || small.reduce(0, { $0 + $1.bytes }) >= Self.worthwhile.bytes,
              let tracked = GitIndex(contentsOf: index) else { return nil }
        // Git falls back to a tracked .gitattributes that is missing on disk.
        let attributes = tracked.entries.filter { $0.path.suffix(14).elementsEqual(".gitattributes".utf8) }
            .map { String(decoding: $0.path, as: UTF8.self) + " " + $0.hash }
        guard let found = CheckpointRules(at: path, place: place, files: others.map(\.path)), found.isPlain else { return nil }
        let rules = CheckpointRules.digest([found.text] + attributes)
        let file = (place.gitDir as NSString).appendingPathComponent(Self.fileName)
        let saved = Self.load(file, rules: rules)
        let entries = Dictionary(saved.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let names = TrackedNames(tracked)
        let known = small.compactMap { other -> GitIndex.Entry? in
            guard let info = other.info, let entry = entries[Array(other.path.utf8)], entry.matches(info),
                  !names.clash(with: entry.path) else { return nil }
            return entry
        }
        self.file = file
        self.rules = rules
        self.tracked = tracked
        self.known = known
        knownPaths = Set(known.map(\.path))
        wanted = Set(small.map { Array($0.path.utf8) })
        isCurrent = known.count == small.count && saved.count == small.count
    }

    func knows(_ other: Checkpoints.Untracked) -> Bool { knownPaths.contains(Array(other.path.utf8)) }

    /// Rewrites the copy at `index` with the known files in it. False when it is as it was.
    func fill(_ index: String, realIndex: String) -> Bool {
        guard !known.isEmpty, let copied = Checkpoints.fileInfo(index), let real = Checkpoints.fileInfo(realIndex) else { return false }
        // Git trusts an entry only if its file is older than the index it is in. This one is new,
        // so entries it would have looked at again are marked the way Git marks them: size 0.
        let written = min(FileTime.modified(copied).seconds, FileTime.modified(real).seconds)
        let entries = tracked.entries.map { $0.isLink || Int64($0.modified) < written ? $0 : $0.unsure }
        let all = (entries + known).sorted { $0.path.lexicographicallyPrecedes($1.path) }
        // Atomically: a copy cut short must not be read as a shorter index.
        return (try? Data(GitIndex(entries: all).encoded).write(to: URL(fileURLWithPath: index), options: .atomic)) != nil
    }

    /// Keeps what Git just hashed. `started` is from before Git read any file.
    func save(from index: String, started: Date) {
        guard !isCurrent, let filled = GitIndex(contentsOf: index) else { return }
        // A file written this very second could change again and keep its date.
        let settled = Int64(started.timeIntervalSince1970)
        let entries = filled.entries.filter {
            !$0.isLink && Int64($0.modified) < settled && Int64($0.changed) < settled && wanted.contains($0.path)
        }
        let data = Data(Array(rules.utf8) + GitIndex(entries: entries).encoded)
        try? data.write(to: URL(fileURLWithPath: file), options: .atomic)
    }

    private static func load(_ file: String, rules: String) -> [GitIndex.Entry] {
        guard let data = FileManager.default.contents(atPath: file), data.starts(with: rules.utf8) else { return [] }
        return GitIndex([UInt8](data.dropFirst(rules.utf8.count)))?.entries ?? []
    }
}

/// Tracked names, to tell when an untracked one would meet them: a file where a folder was, or the
/// same name in another case, which Git may turn into the tracked spelling.
private struct TrackedNames {
    private var files: Set<[UInt8]> = []
    /// By lowercase name; empty when it is spelled in more than one way.
    private var folders: [[UInt8]: [UInt8]] = [:]

    init(_ index: GitIndex) {
        for entry in index.entries {
            files.insert(Self.lower(entry.path))
            for folder in Self.parents(of: entry.path) {
                let key = Self.lower(folder)
                guard let known = folders[key] else { folders[key] = folder; continue }
                // Its own parents are in already.
                if known == folder { break }
                folders[key] = []
            }
        }
    }

    func clash(with path: [UInt8]) -> Bool {
        let name = Self.lower(path)
        if files.contains(name) || folders[name] != nil { return true }
        return Self.parents(of: path).contains { folder in
            let key = Self.lower(folder)
            return files.contains(key) || (folders[key].map { $0 != folder } ?? false)
        }
    }

    /// Git ignores the case of ASCII letters only.
    private static func lower(_ path: [UInt8]) -> [UInt8] { path.map { (65...90).contains($0) ? $0 + 32 : $0 } }

    /// The folders a path is in, innermost first.
    private static func parents(of path: [UInt8]) -> [[UInt8]] {
        path.indices.reversed().filter { path[$0] == UInt8(ascii: "/") }.map { Array(path[..<$0]) }
    }
}

/// Git's index file, version 2: the plain kind, whose entries have no flags for only some of
/// Git's rules. Anything else can't be read here, on purpose.
struct GitIndex {
    struct Entry {
        let path: [UInt8]
        /// As Git wrote it: ten numbers about the file, its hash, flags, name and padding.
        fileprivate(set) var bytes: [UInt8]

        fileprivate func number(_ position: Int) -> UInt32 { GitIndex.number(bytes, position * 4) }
        var changed: UInt32 { number(0) }
        var modified: UInt32 { number(2) }
        /// A submodule or another repository: Git keeps only its commit.
        var isLink: Bool { number(6) == 0o160000 }
        var hash: String { bytes[40..<60].map { String(format: "%02x", $0) }.joined() }

        /// With its size gone, which makes Git read the file again.
        var unsure: Entry {
            var entry = self
            for position in 36..<40 { entry.bytes[position] = 0 }
            return entry
        }

        /// Whether the file is exactly as it was when Git hashed it. Stricter than Git, which
        /// ignores the fractions of a second.
        func matches(_ info: stat) -> Bool {
            let mode: UInt32
            switch info.st_mode & S_IFMT {
            case S_IFREG: mode = info.st_mode & S_IXUSR != 0 ? 0o100755 : 0o100644
            case S_IFLNK: mode = 0o120000
            default: return false
            }
            let (changed, modified) = (FileTime.changed(info), FileTime.modified(info))
            let now: [UInt32] = [
                UInt32(truncatingIfNeeded: changed.seconds), UInt32(truncatingIfNeeded: changed.nanoseconds),
                UInt32(truncatingIfNeeded: modified.seconds), UInt32(truncatingIfNeeded: modified.nanoseconds),
                // Not the device (4), which changes when a disk is mounted again.
                number(4), UInt32(truncatingIfNeeded: info.st_ino), mode,
                UInt32(truncatingIfNeeded: info.st_uid), UInt32(truncatingIfNeeded: info.st_gid), UInt32(truncatingIfNeeded: info.st_size),
            ]
            return now.indices.allSatisfy { now[$0] == number($0) }
        }
    }

    private static let headerSize = 12, fixedSize = 62, checksumSize = 20

    let entries: [Entry]

    init(entries: [Entry]) { self.entries = entries }

    init?(contentsOf file: String) {
        guard let data = FileManager.default.contents(atPath: file) else { return nil }
        self.init([UInt8](data))
    }

    init?(_ bytes: [UInt8]) {
        let end = bytes.count - Self.checksumSize
        guard end >= Self.headerSize, bytes.starts(with: "DIRC".utf8), Self.number(bytes, 4) == 2 else { return nil }
        let count = Int(Self.number(bytes, 8))
        var entries: [Entry] = []
        entries.reserveCapacity(min(count, bytes.count / Self.fixedSize))
        var at = Self.headerSize
        for _ in 0..<count {
            let name = at + Self.fixedSize
            guard name < end else { return nil }
            let flags = Int(bytes[at + 60]) << 8 | Int(bytes[at + 61])
            // Extended flags, or one side of a conflict.
            guard flags & 0x7000 == 0 else { return nil }
            // A longer name than the flags can count ends at its NUL.
            let short = flags & 0xFFF
            guard let stop = short < 0xFFF ? name + short : bytes[name..<end].firstIndex(of: 0), stop < end, bytes[stop] == 0 else { return nil }
            let next = at + (Self.fixedSize + stop - name + 8) / 8 * 8
            guard next <= end else { return nil }
            entries.append(Entry(path: Array(bytes[name..<stop]), bytes: Array(bytes[at..<next])))
            at = next
        }
        while at + 8 <= end {
            // A lowercase extension must be understood to read the index (a split or sparse one).
            guard (65...90).contains(bytes[at]) else { return nil }
            at += 8 + Int(Self.number(bytes, at + 4))
        }
        // Cut short, or not laid out as expected.
        guard at == end else { return nil }
        self.entries = entries
    }

    /// Without the extensions, which only save Git time and no longer fit the entries. The zero
    /// checksum is Git's own way of saying there is none.
    var encoded: [UInt8] {
        var bytes = Array("DIRC".utf8)
        bytes.reserveCapacity(entries.reduce(Self.headerSize + Self.checksumSize) { $0 + $1.bytes.count })
        for number in [2, UInt32(entries.count)] { withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) } }
        for entry in entries { bytes.append(contentsOf: entry.bytes) }
        return bytes + [UInt8](repeating: 0, count: Self.checksumSize)
    }

    fileprivate static func number(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }
}

/// A file's dates, whose field names differ between systems.
enum FileTime {
    static func modified(_ info: stat) -> (seconds: Int64, nanoseconds: Int64) {
        #if canImport(Darwin)
        return (Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec))
        #else
        return (Int64(info.st_mtim.tv_sec), Int64(info.st_mtim.tv_nsec))
        #endif
    }

    static func changed(_ info: stat) -> (seconds: Int64, nanoseconds: Int64) {
        #if canImport(Darwin)
        return (Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec))
        #else
        return (Int64(info.st_ctim.tv_sec), Int64(info.st_ctim.tv_nsec))
        #endif
    }

    /// Differs whenever the file was written, replaced or renamed.
    static func stamp(_ info: stat) -> String {
        let changed = Self.changed(info), modified = Self.modified(info)
        return "\(changed.seconds).\(changed.nanoseconds) \(modified.seconds).\(modified.nanoseconds) \(info.st_size) \(info.st_ino) \(info.st_mode)"
    }
}

/// What besides a file's bytes decides the blob Git makes of it: line endings, filters and
/// attributes, from the config and from every .gitattributes that applies to `files`.
struct CheckpointRules {
    let text: String
    /// Neither a sparse checkout nor SHA-256, which `GitIndex` doesn't read.
    let isPlain: Bool

    /// Nil when the config can't be read, or has a filter of the user's own: only Git LFS's is
    /// known to give the same answer every time.
    init?(at path: String, place: Checkpoints.Place, files: [String]) {
        guard let listing = Git.run(["config", "--list", "-z"], at: path, trim: false) else { return nil }
        let sections = ["core.", "filter.", "attr.", "extensions.", "index.", "feature.", "sparse."]
        let settings = listing.split(separator: "\0").filter { line in sections.contains { line.hasPrefix($0) } }
        var plain = true
        var attributes = ["/etc/gitattributes", "/usr/local/etc/gitattributes", "/opt/homebrew/etc/gitattributes",
                          place.commonDir + "/info/attributes", place.gitDir + "/info/attributes", place.gitDir + "/info/sparse-checkout"]
        let home = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? "~/.config"
        var global = home + "/git/attributes"
        for setting in settings {
            let parts = setting.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            // A key on its own means true.
            let key = String(parts[0]), value = parts.count > 1 ? String(parts[1]) : "true"
            let isFilter = key.hasPrefix("filter.") && (key.hasSuffix(".clean") || key.hasSuffix(".process"))
            if isFilter, !key.hasPrefix("filter.lfs.") { return nil }
            if key == "core.sparsecheckout", !["false", "no", "off", "0", ""].contains(value.lowercased()) { plain = false }
            if key == "extensions.objectformat", value.lowercased() != "sha1" { plain = false }
            if key == "core.attributesfile" { global = value }
        }
        attributes.append((global as NSString).expandingTildeInPath)
        attributes += Self.folders(of: files).map { (place.root as NSString).appendingPathComponent($0 + ".gitattributes") }
        let stamps = attributes.sorted().compactMap { file -> String? in
            var info = stat()
            // Followed when it is a link: dotfiles often are.
            return stat(file, &info) == 0 ? file + " " + FileTime.stamp(info) : nil
        }
        text = (settings.map(String.init) + stamps).joined(separator: "\0")
        isPlain = plain
    }

    /// Every folder with one of `files` somewhere in it, each ending in "/"; "" is the root.
    private static func folders(of files: [String]) -> Set<String> {
        var found: Set<String> = [""]
        for file in files {
            var rest = file[...]
            while let slash = rest.utf8.lastIndex(of: UInt8(ascii: "/")) {
                guard found.insert(String(rest[...slash])).inserted else { break }
                rest = rest[..<slash]
            }
        }
        return found
    }

    static func digest(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A workspace whose last snapshot took long. A turn usually starts from exactly what the one
/// before ended with, so the next snapshot first looks whether any file changed at all, and if
/// none did it has the same tree. That look reads no file, and is only taken here: elsewhere the
/// snapshot itself is as quick.
struct SlowSnapshot: Codable {
    static let fileName = "kuronami-slow"
    /// Longer than this is slow.
    static let after: TimeInterval = 3
    /// Git may clean up a tree no checkpoint refers to any more, but not one this young.
    private static let goodFor: TimeInterval = 24 * 3600

    let date: Date
    let tree: String
    let skipped: [Checkpoints.Skipped]
    /// Everything the tree was made from; nil when that couldn't be told.
    let witness: String?

    private static func file(_ gitDir: String) -> String { (gitDir as NSString).appendingPathComponent(fileName) }

    static func load(_ gitDir: String) -> SlowSnapshot? {
        FileManager.default.contents(atPath: file(gitDir)).flatMap { try? JSONDecoder().decode(SlowSnapshot.self, from: $0) }
    }

    static func remove(_ gitDir: String) { try? FileManager.default.removeItem(atPath: file(gitDir)) }

    func save(_ gitDir: String) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: URL(fileURLWithPath: Self.file(gitDir)), options: .atomic)
    }

    func stillHolds(_ now: String?) -> Bool {
        guard let witness, let now else { return false }
        return witness == now && (0..<Self.goodFor).contains(Date().timeIntervalSince(date))
    }

    /// Names and dates of the index and of every file a snapshot would hold. Nil when they don't
    /// tell everything: a repository inside this one, a filter, or a disk that keeps whole seconds.
    static func witness(at path: String, place: Checkpoints.Place, environment: [String: String], indexStamp: String?,
                        others: [Checkpoints.Untracked], started: Date) -> String? {
        guard let indexStamp, !others.contains(where: { $0.path.hasSuffix("/") }),
              let listing = Git.run(["ls-files", "--stage", "-z", "--full-name", "--", ":/"], at: path, environment: environment, trim: false)
        else { return nil }
        var files: [(path: String, info: stat?)] = others.map { ($0.path, $0.info) }
        for line in listing.split(separator: "\0") {
            guard let tab = line.firstIndex(of: "\t"), !line.hasPrefix("160000 ") else { return nil }
            let name = String(line[line.index(after: tab)...])
            files.append((name, Checkpoints.fileInfo((place.root as NSString).appendingPathComponent(name))))
        }
        guard let rules = CheckpointRules(at: path, place: place, files: files.map(\.path)) else { return nil }
        var parts = [indexStamp, rules.text]
        for (name, info) in files {
            // Not valid UTF-8, so the file wasn't found under this name.
            if name.unicodeScalars.contains("\u{FFFD}") { return nil }
            guard let info else { parts.append(name); continue }
            let changed = FileTime.changed(info)
            if changed.nanoseconds == 0, changed.seconds >= Int64(started.timeIntervalSince1970) { return nil }
            parts.append(name + " " + FileTime.stamp(info))
        }
        return CheckpointRules.digest(parts)
    }
}
