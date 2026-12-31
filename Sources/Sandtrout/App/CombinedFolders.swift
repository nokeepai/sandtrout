import Foundation

/// Puts two of Claude Code's conversation folders together, so that the one in use holds both. The combined folder is built
/// under a hidden name and exchanged in, in one step.
///
/// Built in place, one file after another, a crash could leave a file under two names. The older app would then go on
/// with one of them, and the two would differ at every later try.
struct CombinedFolders {
    /// Claude Code's folder with one folder for each directory. Its real path.
    let projects: URL
    let exchange: (String, String) -> Int32
    let checkpoint: (String) throws -> Void

    private static let building = ".combining-", aside = ".aside-"

    /// `live` gets what is in `other`, which goes out of the way first. Nothing is copied: a file gets a second name.
    /// There must be no clash between the two (`MoveObstacles.clash`).
    func combine(_ live: URL, with other: URL, undo: inout [() throws -> Void]) throws {
        guard let number = Self.number(live) else { throw failure(live) }
        let name = other.lastPathComponent
        let old = projects.appendingPathComponent("\(Self.aside)\(number)-\(name)")
        let new = projects.appendingPathComponent(Self.building + name)
        try checkpoint("aside \(name)")
        try rename(other, old)
        undo.append { try rename(old, other) }

        try checkpoint("build \(name)")
        undo.append { try? FileManager.default.removeItem(at: new) }
        try fill(new, from: live, and: old)

        try checkpoint("combine \(name)")
        let problem = exchange(live.path, new.path)
        guard problem == 0 else { throw failure(live, problem) }
        let exchange = exchange
        undo.append {
            let problem = exchange(live.path, new.path)
            guard problem == 0 else { throw failure(live, problem) }
        }
        try checkpoint("combined \(name)")
    }

    /// After a crash. As long as the folder in use is the one from before, nothing was exchanged: the other one goes back.
    /// Afterwards the folder in use has everything, and what lies aside is only a second name for it.
    func recover() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
        let numbers = Set(names.filter { !$0.hasPrefix(".") }.compactMap { Self.number(projects.appendingPathComponent($0)) })
        for hidden in names where hidden.hasPrefix(Self.aside) {
            let parts = hidden.dropFirst(Self.aside.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let number = Int(parts[0]), numbers.contains(number) else { continue }
            let other = projects.appendingPathComponent(String(parts[1]))
            // Half built, and holds nothing but second names.
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(Self.building + parts[1]))
            if Self.number(other) == nil { try? rename(projects.appendingPathComponent(hidden), other) }
        }
    }

    /// Once the move is checked: out of Claude Code's sight, into the backup. Where that is another disk they stay hidden.
    func clear(into backup: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
        for hidden in names where hidden.hasPrefix(Self.aside) || hidden.hasPrefix(Self.building) {
            try? FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? rename(projects.appendingPathComponent(hidden), backup.appendingPathComponent("\(hidden.dropFirst()) \(UUID().uuidString.prefix(4))"))
        }
    }

    private func fill(_ new: URL, from one: URL, and other: URL) throws {
        let fm = FileManager.default
        let rights = try fm.attributesOfItem(atPath: one.path)[.posixPermissions] ?? 0o700
        try fm.createDirectory(at: new, withIntermediateDirectories: false, attributes: [.posixPermissions: rights])
        let first = Set(try fm.contentsOfDirectory(atPath: one.path)), second = Set(try fm.contentsOfDirectory(atPath: other.path))
        for name in first.union(second).sorted() {
            let source = (first.contains(name) ? one : other).appendingPathComponent(name), place = new.appendingPathComponent(name)
            switch try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType {
            case .typeDirectory?:
                try fill(place, from: source, and: second.contains(name) ? other.appendingPathComponent(name) : source)
            case .typeSymbolicLink?:
                // A second name for a link would be one for what it leads to, on a Mac.
                try fm.createSymbolicLink(atPath: place.path, withDestinationPath: fm.destinationOfSymbolicLink(atPath: source.path))
            default:
                guard link(source.path, place.path) == 0 else { throw failure(source) }
            }
        }
    }

    private func rename(_ old: URL, _ new: URL) throws {
        guard Foundation.rename(old.path, new.path) == 0 else { throw failure(old) }
    }

    private func failure(_ url: URL, _ problem: Int32 = errno) -> DataDirectoryMigration.Failure {
        .init(reason: "“\(url.lastPathComponent)” couldn’t be brought along: \(String(cString: strerror(problem)))")
    }

    private static func number(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int
    }
}
