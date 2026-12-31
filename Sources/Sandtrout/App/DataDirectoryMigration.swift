import Foundation

/// Moves the data kept under an older name of the app to the present one, once, at launch and before anything reads it:
/// the data folder in the home folder, Chromium's download, and what Claude Code files under the data folder's path.
///
/// Each folder changes its name in one atomic exchange with a link that is already there, so at every moment both names
/// lead to the data. Nothing is copied and then deleted: the folders hold git worktrees and the browser's logins.
/// The old path stays a link for good, because the user's PATH line, git's records, saved sessions and agents'
/// configs hold it.
///
/// The data folder comes last. Stopped anywhere before it, by a failure or a crash, the older app works as before, and
/// the next launch starts over. Where the file system can't exchange two names, nothing is moved.
struct DataDirectoryMigration {
    struct Names {
        var folder = ControlPaths.directoryName
        var oldFolders = LegacyNames.dataFolders
        var cache = "Sandtrout/cef"
        var oldCaches = LegacyNames.browserCaches
        var support = "Sandtrout"
        var oldSupport = LegacyNames.supportFolders
    }

    enum Need: Equatable {
        /// A fresh install, or an earlier launch did it.
        case nothing
        /// `from` is a folder that gets the new name.
        case move(from: URL)
        /// `from` is the user's own link, to another disk perhaps. The data stays there; the new name leads to it too.
        case link(from: URL, target: URL)
        /// The data is behind a link that leads nowhere now: a disk that isn't connected. Opened like this, the app would be
        /// empty, and what it saved would later pass for the user's work.
        case unreachable(link: URL, target: String)
        /// Work under both names. The user says which one to use; the other stays as it is.
        case both(old: URL)
    }

    struct Failure: Error, Equatable {
        let reason: String
        /// False if a folder couldn't be put back. Both names still lead to the data then.
        var isUndone = true
    }

    let home: URL
    let library: URL
    var names = Names()
    /// The app's own settings, for the backup.
    var settings: [String: Any] = [:]
    var now = Date()
    /// Exchanges two names in one step; 0, or errno. A test makes it fail.
    var exchange: (String, String) -> Int32 = DataDirectoryMigration.exchangeNames
    /// What is in a data folder. Read before and after; something missing is a failed step, and everything goes back.
    var inventory: (URL) throws -> MoveInventory = MoveInventory.read
    /// Looks, before the first change, for what would make the check fail (the data folder now and then). Plain sentences.
    var obstacles: (URL, URL) throws -> [String] = MoveObstacles.find
    /// Before each change to the disk. A test stops here, as a crash would.
    var checkpoint: (String) throws -> Void = { _ in }

    init(home: URL) {
        self.home = home
        library = home.appendingPathComponent("Library")
    }

    var data: URL { home.appendingPathComponent(names.folder) }
    private var oldFolders: [URL] { names.oldFolders.filter { $0 != names.folder }.map(home.appendingPathComponent) }

    // MARK: - What is needed

    func need() -> Need {
        if let lost = unreachable() { return lost }
        // The folder the app would open now: the one that shows the most use.
        let used = ControlPaths.resolveSupportDirectory(home: home, environment: [:], current: names.folder)
        guard isFolder(used), real(used) != real(data) else {
            let others = oldFolders.filter { real($0) != real(data) }
            // Without a session in either, one that was used still counts for more than nothing.
            let other = others.first(where: hasSessions) ?? (hasSessions(data) ? nil : others.first(where: wasUsed))
            return other.map { .both(old: $0) } ?? .nothing
        }
        return taking(used)
    }

    /// What it takes to use `old`, whatever is under the new name.
    func taking(_ old: URL) -> Need {
        kind(old) == .typeSymbolicLink ? .link(from: old, target: URL(fileURLWithPath: real(old))) : .move(from: old)
    }

    private func unreachable() -> Need? {
        let folders = [data] + oldFolders
        let own = Set(folders.map(\.path))
        // Newest first: an old list of sessions must not stand in for a newer one on that disk.
        for link in folders {
            if hasSessions(link) { return nil }
            // Where the last of our own links leads. One that leads to a folder of ours that was deleted is no disk.
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { continue }
            let full = target.hasPrefix("/") ? target : link.deletingLastPathComponent().appendingPathComponent(target).path
            if !own.contains(full), !FileManager.default.fileExists(atPath: full) { return .unreachable(link: link, target: full) }
        }
        return nil
    }

    // MARK: - The move

    /// All of it or nothing. Returns what is there now, and what the user should know although it worked.
    func run(_ need: Need, progress: (MoveStep) -> Void = { _ in }) throws -> (inventory: MoveInventory, notes: [String]) {
        let source: URL, target: URL?
        switch need {
        case .move(let from): (source, target) = (from, nil)
        case .link(let from, let place): (source, target) = (from, place)
        case .nothing, .both, .unreachable: return (try read(data), [])
        }
        let lock = try holdLock(source)
        defer { close(lock) }
        // Another copy may have done it while this one waited.
        guard real(source) != real(data) else { return (try read(data), []) }
        var undo: [() throws -> Void] = [], notes: [String] = []
        do {
            progress(.backup)
            let before = try read(source)
            let problems = try obstacles(source, data)
            guard problems.isEmpty else { throw Failure(reason: problems.joined(separator: "\n")) }
            try backUp(source, notes: &notes)
            try remember(before)
            progress(.conversations)
            // A link's target keeps its path, and Claude Code files by the real one.
            if target == nil { try moveConversations(source, undo: &undo, notes: &notes) }
            progress(.caches)
            try moveLibraryFolders(undo: &undo, notes: &notes)
            progress(.data)
            try setAside(data, undo: &undo, notes: &notes)
            if let target {
                try link(data, to: target)
                let data = data
                undo.append { unlink(data.path) }
            } else {
                try rename(source, to: data, undo: &undo)
            }
            progress(.check)
            try checkpoint("check")
            if let words = before.missing(in: try read(data)) { throw Failure(reason: words) }
            forgetInventory()
        } catch {
            throw putBack(undo, after: error)
        }
        straightenLinks()
        clearAside()
        // An older app opened by mistake finds the data here too, whatever its own name for it was.
        for old in oldFolders where kind(old) == nil { symlink(data.path, old.path) }
        return (try read(data), notes)
    }

    /// Points links of older names straight at the new folder, so that one still works when another is deleted.
    func straightenLinks() {
        for old in oldFolders where kind(data) == .typeDirectory { straighten(old, to: data) }
        for (new, olds) in libraryFolders where kind(new) == .typeDirectory {
            for old in olds { straighten(old, to: new) }
        }
    }

    private func putBack(_ undo: [() throws -> Void], after error: Error) -> Error {
        // Stands for a crash in a test: nobody is there to put anything back.
        if error is CancellationError { return error }
        var failure = error as? Failure ?? Failure(reason: error.localizedDescription)
        for step in undo.reversed() {
            do { try step() } catch { failure.isUndone = false }
        }
        forgetInventory()
        return failure
    }

    // MARK: - The check

    /// In words for the panel, also when the inventory itself failed.
    private func read(_ folder: URL) throws -> MoveInventory {
        do { return try inventory(folder) } catch { throw error is CancellationError ? error : Failure(reason: error.localizedDescription) }
    }

    private var backups: URL { library.appendingPathComponent("Application Support/\(names.support) backup") }
    private var remembered: URL { backups.appendingPathComponent("unfinished.json") }

    private func remember(_ inventory: MoveInventory) throws {
        do { try JSONEncoder().encode(inventory).write(to: remembered, options: .atomic) } catch {
            throw Failure(reason: "The backup couldn’t be written: \(error.localizedDescription)")
        }
    }

    private func forgetInventory() { try? FileManager.default.removeItem(at: remembered) }

    /// A crash between the last exchange and the check leaves the data moved and not compared. The next launch does it.
    /// What is missing, in plain words, or nil.
    func finishCheck() -> String? {
        guard let saved = try? Data(contentsOf: remembered) else { return nil }
        defer {
            forgetInventory()
            clearAside()
        }
        do {
            return try JSONDecoder().decode(MoveInventory.self, from: saved).missing(in: read(data)).map {
                "\($0) A copy of your lists from before the move is in “\(backups.path)”."
            }
        } catch {
            return "What was there before the move couldn’t be compared: \(error.localizedDescription)"
        }
    }

    // MARK: - Steps

    /// Settings and the small files of the data folder. Not what holds secrets, and not the gigabytes.
    private func backUp(_ source: URL, notes: inout [String]) throws {
        let fm = FileManager.default
        // Each try has its own: if one did harm, the copy from before it is still there.
        let folder = backups.appendingPathComponent("\(Self.moment.string(from: now)) \(UUID().uuidString.prefix(4))")
        try checkpoint("backup")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for name in try fm.contentsOfDirectory(atPath: source.path) where Self.isBackedUp(name) {
                let file = source.appendingPathComponent(name), copy = folder.appendingPathComponent(name)
                let facts = try fm.attributesOfItem(atPath: file.path)
                guard facts[.type] as? FileAttributeType == .typeRegular, (facts[.size] as? Int ?? 0) < 50_000_000 else { continue }
                // One the app can't read either must not stop the move.
                guard fm.isReadableFile(atPath: file.path) else {
                    notes.append("“\(name)” can’t be read, so it isn’t in the backup. It moved with the rest.")
                    continue
                }
                try fm.copyItem(at: file, to: copy)
            }
            let plist = try PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0)
            try plist.write(to: folder.appendingPathComponent("settings.plist"), options: .atomic)
        } catch {
            throw Failure(reason: "The backup couldn’t be written: \(error.localizedDescription)")
        }
    }

    static func isBackedUp(_ name: String) -> Bool {
        (name.hasSuffix(".json") || name.hasSuffix(".md")) && !["auth", "link", "token", "secret", "key"].contains { name.lowercased().contains($0) }
    }

    private static let moment: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return format
    }()

    /// Claude Code files conversations and memory under the real path of their folder. Without this, `claude --resume`
    /// finds nothing in the moved folders, and the leader has forgotten everything.
    private func moveConversations(_ source: URL, undo: inout [() throws -> Void], notes: inout [String]) throws {
        let children = try FileManager.default.contentsOfDirectory(atPath: source.path).map(Self.claudeName)
        let known = try knownFolders(source)
        var left = 0
        for projects in projectFolders(source) {
            let folders = CombinedFolders(projects: projects, exchange: exchange, checkpoint: checkpoint)
            folders.recover()
            // The folder in use first: the older app goes on with it, should the move stop here.
            let old = [source] + oldFolders.filter { $0 != source }
            for (from, to) in try pairs(in: projects, old: old, children: children, known: known) {
                if try !bring(from, to, isInUse: from.old == source, folders, undo: &undo) { left += 1 }
            }
        }
        if left > 0 {
            notes.append("\(left) older conversation \(left == 1 ? "folder" : "folders") of Claude Code kept the old name. Nothing in \(left == 1 ? "it" : "them") was lost.")
        }
    }

    /// Every `projects` folder of Claude Code, the common one first, each once. Any of them may be a link: to the user's
    /// dotfiles, or an account's to the common one.
    private func projectFolders(_ data: URL) -> [URL] {
        let accounts = data.appendingPathComponent("accounts/claude")
        let own = ((try? FileManager.default.contentsOfDirectory(atPath: accounts.path)) ?? []).sorted().map(accounts.appendingPathComponent)
        var done: Set<String> = []
        return ([home.appendingPathComponent(".claude")] + own).compactMap { root in
            let projects = URL(fileURLWithPath: real(root.appendingPathComponent("projects")), isDirectory: true)
            return isFolder(projects) && done.insert(projects.path).inserted ? projects : nil
        }
    }

    private func clearAside() {
        for projects in projectFolders(data) {
            CombinedFolders(projects: projects, exchange: exchange, checkpoint: checkpoint)
                .clear(into: backups.appendingPathComponent("conversations"))
        }
    }

    /// False if it has to keep its old name.
    private func bring(_ from: (old: URL, folder: URL), _ to: URL?, isInUse: Bool, _ folders: CombinedFolders,
                       undo: inout [() throws -> Void]) throws -> Bool {
        guard let to else { return false }
        guard kind(to) == .typeDirectory else {
            guard kind(to) == nil || isLinkToItself(to) else { return false }
            try rename(from.folder, to: to, undo: &undo)
            return true
        }
        guard try MoveObstacles.clash(from.folder, to) == nil else { return false }
        if isInUse {
            try folders.combine(from.folder, with: to, undo: &undo)
            try rename(from.folder, to: to, undo: &undo)
        } else {
            try folders.combine(to, with: from.folder, undo: &undo)
        }
        return true
    }

    /// Claude Code's folders that need a new name, with that name; nil where it can't be known.
    private func pairs(in projects: URL, old: [URL], children: [String],
                       known: [String: String]) throws -> [((old: URL, folder: URL), URL?)] {
        let names = try FileManager.default.contentsOfDirectory(atPath: projects.path).sorted()
        return old.flatMap { old in
            names.compactMap { name in
                let folder = projects.appendingPathComponent(name)
                guard kind(folder) == .typeDirectory, let new = renamed(name, from: old, children: children) else { return nil }
                // Past 200 characters a name ends in a sum of the whole path, which only a saved session can tell.
                let sure = known[name] ?? (new.utf8.count <= 200 ? new : nil)
                return ((old, folder), sure.map(projects.appendingPathComponent))
            }
        }
    }

    /// Old and new names for the folders of the saved sessions, from their real paths.
    private func knownFolders(_ source: URL) throws -> [String: String] {
        let root = real(source), new = real(home) + "/" + names.folder
        var known: [String: String] = [:]
        for directory in try ClaudeFolders.directories(home: home, data: URL(fileURLWithPath: root, isDirectory: true)) {
            guard directory == root || directory.hasPrefix(root + "/"), let old = ClaudeFolders.claudeFolder(for: directory) else { continue }
            known[old] = ClaudeFolders.claudeFolder(for: new + directory.dropFirst(root.count))
        }
        return known
    }

    /// The name Claude Code will look for, or nil if `name` isn't for something in the data folder. What follows the path
    /// must be one of its entries: "-Users-me--sandtrout-dev" is another folder.
    private func renamed(_ name: String, from old: URL, children: [String]) -> String? {
        let base = URL(fileURLWithPath: real(home))
        let prefix = Self.claudeName(base.appendingPathComponent(old.lastPathComponent).path)
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        guard rest.isEmpty || children.contains(where: { rest == "-" + $0 || rest.hasPrefix("-" + $0 + "-") }) else { return nil }
        return Self.claudeName(base.appendingPathComponent(names.folder).path) + rest
    }

    static func claudeName(_ path: String) -> String { AgentTranscript.projectFolder(path) }

    private var libraryFolders: [(new: URL, olds: [URL])] {
        func places(_ folder: String, _ name: String, _ olds: [String]) -> (new: URL, olds: [URL]) {
            let place = library.appendingPathComponent(folder)
            return (place.appendingPathComponent(name), olds.filter { $0 != name }.map(place.appendingPathComponent))
        }
        return [places("Caches", names.cache, names.oldCaches), places("Application Support", names.support, names.oldSupport)]
    }

    private func moveLibraryFolders(undo: inout [() throws -> Void], notes: inout [String]) throws {
        for (new, olds) in libraryFolders {
            guard let old = olds.first(where: { kind($0) == .typeDirectory }) else { continue }
            if isEmptyFolder(new) { removeEmpty(new) }
            if kind(new) == nil || isLinkToItself(new) {
                try rename(old, to: new, undo: &undo)
            } else if new.lastPathComponent == names.support, real(old) != real(new) {
                // Chromium's download needs no word: it loads again.
                notes.append("“Application Support/\(old.lastPathComponent)” stayed where it is, as there is a new one already.")
            }
        }
    }

    /// Something of the new app ran before the move and made its folder. It holds less than the old one, or the user chose the
    /// old one, so it makes room; nothing in it is deleted.
    private func setAside(_ folder: URL, undo: inout [() throws -> Void], notes: inout [String]) throws {
        if isEmptyFolder(folder) { removeEmpty(folder) }
        guard kind(folder) != nil, !isLinkToItself(folder) else { return }
        try checkpoint("set aside \(folder.lastPathComponent)")
        let place = URL(fileURLWithPath: "\(folder.path)-\(Self.moment.string(from: now).replacingOccurrences(of: " ", with: "-"))")
        guard Foundation.rename(folder.path, place.path) == 0 else {
            throw Failure(reason: "“\(folder.lastPathComponent)” is in the way: \(String(cString: strerror(errno)))")
        }
        undo.append {
            guard Foundation.rename(place.path, folder.path) == 0 else { throw Failure(reason: String(cString: strerror(errno))) }
        }
        notes.append("There was a “\(folder.lastPathComponent)” folder already. It is now “\(place.lastPathComponent)”.")
    }

    // MARK: - On the disk

    /// `new` becomes the folder and `old` a link to it, in one exchange.
    private func rename(_ old: URL, to new: URL, undo: inout [() throws -> Void]) throws {
        try checkpoint("link \(new.lastPathComponent)")
        try? FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        // It leads to itself, so until the exchange nobody can follow it or put anything there.
        if isLinkToItself(new) { unlink(new.path) }
        try link(new, to: new)
        do {
            try checkpoint("exchange \(new.lastPathComponent)")
        } catch {
            if !(error is CancellationError) { removeLink(new) }
            throw error
        }
        let problem = exchange(old.path, new.path)
        guard problem == 0 else {
            removeLink(new)
            throw Failure(reason: "“\(old.lastPathComponent)” couldn’t get its new name: \(String(cString: strerror(problem)))")
        }
        let exchange = exchange
        undo.append {
            let problem = exchange(new.path, old.path)
            guard problem == 0 else { throw Failure(reason: String(cString: strerror(problem))) }
            removeLink(new)
        }
    }

    private func removeLink(_ link: URL) {
        unlink(link.path)
        // Its folder too, if it was made for it. This never removes one that holds anything.
        rmdir(link.deletingLastPathComponent().path)
    }

    private func link(_ place: URL, to target: URL) throws {
        guard symlink(target.path, place.path) == 0 else {
            throw Failure(reason: "“\(place.lastPathComponent)” couldn’t be made: \(String(cString: strerror(errno)))")
        }
    }

    private func straighten(_ old: URL, to new: URL) {
        guard kind(old) == .typeSymbolicLink, real(old) == real(new),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: old.path)) != new.path else { return }
        // Made beside it and put over it, so there is no moment without a link. If it fails, the longer way still works.
        let fresh = old.path + ".new"
        unlink(fresh)
        if symlink(new.path, fresh) == 0, Foundation.rename(fresh, old.path) != 0 { unlink(fresh) }
    }

    /// Two copies opened at once must not both move.
    private func holdLock(_ folder: URL) throws -> Int32 {
        let file = open(folder.path, O_RDONLY)
        guard file >= 0 else { throw Failure(reason: "“\(folder.lastPathComponent)” can’t be read: \(String(cString: strerror(errno)))") }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            close(file)
            throw Failure(reason: "Another copy of the app is moving your data right now.")
        }
        return file
    }

    private func kind(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    private func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func hasSessions(_ url: URL) -> Bool {
        ControlPaths.shows(ControlPaths.stateFileName, in: url)
    }

    private func wasUsed(_ url: URL) -> Bool {
        ControlPaths.signsOfUse.dropLast().contains { ControlPaths.shows($0, in: url) }
    }

    private func isEmptyFolder(_ url: URL) -> Bool {
        kind(url) == .typeDirectory && (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.allSatisfy { $0 == ".DS_Store" } == true
    }

    /// Only for a folder that `isEmptyFolder`.
    private func removeEmpty(_ url: URL) {
        unlink(url.appendingPathComponent(".DS_Store").path)
        rmdir(url.path)
    }

    private func isLinkToItself(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == url.path
    }

    private func real(_ url: URL) -> String {
        guard let path = realpath(url.path, nil) else { return url.path }
        defer { free(path) }
        return String(cString: path)
    }

    static func exchangeNames(_ one: String, _ other: String) -> Int32 {
        #if canImport(Darwin)
        renamex_np(one, other, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
        #else
        ENOTSUP
        #endif
    }
}
