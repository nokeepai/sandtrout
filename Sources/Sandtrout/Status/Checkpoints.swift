import Foundation

/// Snapshots of an agent's workspace at each turn boundary, kept as hidden Git commits under
/// `refs/kuronami/<session>/`. A snapshot is built in a throwaway index, so the user's index,
/// HEAD, branches and stash are never touched, and .gitignored files are left out. So are large
/// files Git doesn't track (CheckpointSkips.swift), which each snapshot lists instead. What it
/// learns about the other untracked files is kept for the next one (CheckpointIndex.swift).
///
/// That gives three things the agent CLIs don't: the diff of exactly one turn, reverting files to
/// how they were before any turn, and undoing that revert (every restore snapshots first).
/// All calls block; run them off the main thread.
enum Checkpoints {
    struct Turn: Equatable, Identifiable {
        /// 1-based, in the order turns started.
        let index: Int
        let prompt: String
        let date: Date
        /// The workspace when the turn began.
        let start: String
        /// The workspace when it ended; nil while it is still running.
        var end: String?

        var id: Int { index }
    }

    enum Phase: String { case start, end }

    static let namespace = "refs/kuronami"

    static func prefix(session: String) -> String { "\(namespace)/\(session)/" }

    static func ref(session: String, turn: Int, phase: Phase) -> String {
        // Zero-padded so refs sort in turn order.
        prefix(session: session) + String(format: "%04d-%@", turn, phase.rawValue)
    }

    /// Files in a git dir that last only as long as a snapshot or a restore does.
    static let temporaryIndex = "kuronami-index-", temporaryRestore = "kuronami-restore-"
    /// Files in a git dir that make the next snapshot there quicker, and can go at any time.
    static let learned = [UntrackedCache.fileName, SlowSnapshot.fileName]

    // MARK: - Capture

    /// Snapshots the working tree (tracked and untracked, minus ignored files) as a commit whose
    /// parent is HEAD. Returns its hash, or nil outside a repository. `excluding` adds pathspecs.
    static func snapshot(at path: String, message: String, environment extra: [String: String] = [:], excluding: [String] = []) -> String? {
        take(at: path, message: message, environment: extra, excluding: excluding)?.commit
    }

    /// `snapshot`, with the large untracked files it left out.
    static func take(at path: String, message: String, environment extra: [String: String] = [:], excluding: [String] = []) -> Snapshot? {
        guard let place = Place(at: path),
              case .success(let written) = writeTree(at: path, place: place, environment: extra, excluding: excluding),
              let commit = Self.commit(written, at: path, place: place, message: message, date: Date(), environment: extra) else { return nil }
        return Snapshot(commit: commit, root: place.root, skipped: written.skipped)
    }

    /// Where a workspace's repository is, and the commit it is on.
    struct Place {
        let gitDir: String
        /// The main checkout's git dir, when this is a worktree.
        let commonDir: String
        let root: String
        /// Nil before the first commit.
        let head: String?

        init?(at path: String) {
            // `--revs-only` leaves out a HEAD that names no commit yet, where Git would fail.
            let arguments = ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir", "--show-toplevel", "--revs-only", "HEAD"]
            guard let lines = Git.run(arguments, at: path)?.split(separator: "\n").map(String.init),
                  lines.count == 3 || lines.count == 4 else { return nil }
            // A folder's name can hold a line break.
            if lines.count == 4, !lines[3].allSatisfy(\.isHexDigit) { return nil }
            gitDir = lines[0]
            commonDir = lines[1]
            root = lines[2]
            head = lines.count == 4 ? lines[3] : nil
        }
    }

    struct WrittenTree {
        let id: String
        let skipped: [Skipped]
    }

    enum SnapshotProblem: Error, Equatable {
        case git
        /// Files Git would have to store, and their bytes.
        case tooMuch(files: Int, bytes: Int64)
    }

    /// The most a turn's snapshot stores at once. Past this it would take minutes, twice a turn,
    /// and never finish within its time.
    static let mostNew = (files: 100_000, bytes: Int64(4) << 30)

    /// Writes the workspace's files as a tree. `limited`: gives up when more than `most` is new.
    static func writeTree(at path: String, place: Place, environment extra: [String: String] = [:], excluding: [String] = [],
                          limited most: (files: Int, bytes: Int64)? = nil,
                          slowAfter: TimeInterval = SlowSnapshot.after) -> Result<WrittenTree, SnapshotProblem> {
        let started = Date()
        let index = (place.gitDir as NSString).appendingPathComponent("\(temporaryIndex)\(UUID().uuidString)")
        // A long list of files to leave out wouldn't fit on a command line.
        let list = index + ".list"
        defer { for file in [index, list, index + ".lock"] { try? FileManager.default.removeItem(atPath: file) } }
        let environment = extra.merging(["GIT_INDEX_FILE": index]) { _, new in new }
        // Start from a copy of the real index: its stat cache lets `add -A` hash only files that
        // changed, instead of every file in the repository. Without one, start from HEAD.
        let realIndex = (place.gitDir as NSString).appendingPathComponent("index")
        let indexStamp = fileInfo(realIndex).map(FileTime.stamp)
        func copyIndex() -> Bool {
            try? FileManager.default.removeItem(atPath: index)
            return (try? FileManager.default.copyItem(atPath: realIndex, toPath: index)) != nil
        }
        func readHead() {
            try? FileManager.default.removeItem(atPath: index)
            if place.head != nil { _ = Git.run(["read-tree", "HEAD"], at: path, environment: environment) }
        }
        func addAndWriteTree(_ others: [Untracked]) -> WrittenTree? {
            let large = others.compactMap(\.skipped)
            var add = ["add", "-A", "--", ":/"] + excluding
            if !large.isEmpty {
                let specs = [":/"] + excluding + large.map { ":(top,exclude,literal)" + $0.path }
                guard FileManager.default.createFile(atPath: list, contents: Data(specs.joined(separator: "\0").utf8)) else { return nil }
                add = ["add", "-A", "--pathspec-from-file=" + list, "--pathspec-file-nul"]
            }
            // The first snapshot of many files hashes them all; cut short, it would start over every turn.
            guard Git.run(add, at: path, environment: environment, timeout: 120) != nil,
                  let tree = Git.run(["write-tree"], at: path, environment: environment) else { return nil }
            return WrittenTree(id: tree, skipped: large)
        }

        let seeded = copyIndex()
        if !seeded { readHead() }
        var written: WrittenTree?
        if let others = untracked(at: path, root: place.root, environment: environment, excluding: excluding) {
            // Objects in a scratch store are gone afterwards, so what such a snapshot learned is not kept.
            let keeps = extra.isEmpty && excluding.isEmpty
            let slow = keeps ? SlowSnapshot.load(place.gitDir) : nil
            let witness = slow == nil ? nil : SlowSnapshot.witness(at: path, place: place, environment: environment,
                                                                    indexStamp: seeded ? indexStamp : nil, others: others, started: started)
            if let slow, slow.stillHolds(witness) { return .success(WrittenTree(id: slow.tree, skipped: slow.skipped)) }

            let cache = seeded ? UntrackedCache(place: place, path: path, index: index, others: others) : nil
            if let most {
                let new = others.filter { $0.isSaved && cache?.knows($0) != true }
                let bytes = new.reduce(Int64(0)) { $0 + $1.bytes }
                if new.count > most.files || bytes > most.bytes { return .failure(.tooMuch(files: new.count, bytes: bytes)) }
            }
            if let cache, cache.fill(index, realIndex: realIndex) {
                written = addAndWriteTree(others)
                // Git may have cleaned up a file's old contents. Start again without them.
                if written == nil, !copyIndex() { readHead() }
            }
            if written == nil { written = addAndWriteTree(others) }
            if let written, keeps {
                cache?.save(from: index, started: started)
                if Date().timeIntervalSince(started) >= slowAfter {
                    SlowSnapshot(date: Date(), tree: written.id, skipped: written.skipped, witness: witness).save(place.gitDir)
                } else if slow != nil {
                    SlowSnapshot.remove(place.gitDir)
                }
            }
        }
        // A conflicted index (mid-merge) keeps unmerged entries `add` didn't reach, an excluded
        // path say, and write-tree refuses them. Start again from HEAD instead.
        if written == nil, seeded {
            readHead()
            // Listed again: starting from HEAD makes more files untracked.
            written = untracked(at: path, root: place.root, environment: environment, excluding: excluding).flatMap(addAndWriteTree)
        }
        guard let written else { return .failure(.git) }
        return .success(written)
    }

    private static let emptyMessage = "Sandtrout checkpoint"

    /// Commits a snapshot's tree on top of HEAD, with the files it left out in the message.
    private static func commit(_ written: WrittenTree, at path: String, place: Place, message: String, date: Date,
                               environment extra: [String: String] = [:]) -> String? {
        let subject = message.isEmpty ? emptyMessage : message
        // Their record wouldn't fit on a command line either.
        let file = (place.gitDir as NSString).appendingPathComponent("\(temporaryIndex)\(UUID().uuidString).message")
        defer { try? FileManager.default.removeItem(atPath: file) }
        var arguments = ["commit-tree", written.id, "-m", subject]
        if !written.skipped.isEmpty {
            guard FileManager.default.createFile(atPath: file, contents: Data(self.message(subject, skipped: written.skipped).utf8)) else { return nil }
            arguments = ["commit-tree", written.id, "-F", file]
        }
        if let head = place.head { arguments += ["-p", head] }
        let author = Git.identity.merging(["GIT_COMMITTER_DATE": "\(Int(date.timeIntervalSince1970)) +0000"]) { _, new in new }
        let commit = Git.run(arguments, at: path, environment: extra.merging(author) { _, new in new })
        // Git may have cleaned up a remembered tree: the next snapshot writes it again.
        if commit == nil { SlowSnapshot.remove(place.gitDir) }
        return commit
    }

    /// Runs `body` with Git writing new objects to a scratch store layered over the repository's
    /// own, deleted afterwards, so comparing against the live workspace leaves nothing behind.
    static func withScratchObjects<T>(at path: String, _ body: ([String: String]) -> T) -> T {
        guard let objects = Git.run(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: path) else {
            return body([:])
        }
        let scratch = (NSTemporaryDirectory() as NSString).appendingPathComponent("kuronami-objects-" + UUID().uuidString)
        try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        return body(["GIT_OBJECT_DIRECTORY": scratch, "GIT_ALTERNATE_OBJECT_DIRECTORIES": objects])
    }

    /// Snapshots and records the snapshot as `turn`'s start or end.
    @discardableResult
    static func capture(at path: String, session: String, turn: Int, phase: Phase, prompt: String) -> String? {
        guard let commit = snapshot(at: path, message: prompt) else { return nil }
        let name = ref(session: session, turn: turn, phase: phase)
        return Git.run(["update-ref", name, commit], at: path) != nil ? commit : nil
    }

    /// A session's turns once a boundary was recorded.
    struct Recorded {
        let turns: [Turn]
        /// Nil when it was recorded; `git` also outside a repository.
        var problem: SnapshotProblem?
    }

    /// Records a turn boundary. A start closes any turn left open (an interrupt never sends Stop),
    /// so turns never overlap; both are the same moment, so one snapshot serves both. Nil for an
    /// end with no turn open. The refs are listed once: what is written here is known.
    static func record(_ phase: Phase, at path: String, session: String, prompt: String,
                       limited most: (files: Int, bytes: Int64) = mostNew) -> Recorded? {
        var turns = Self.turns(at: path, session: session)
        let open = turns.last.flatMap { $0.end == nil ? $0 : nil }
        if phase == .end, open == nil { return nil }
        guard let place = Place(at: path) else { return Recorded(turns: turns, problem: .git) }
        let written: WrittenTree
        switch writeTree(at: path, place: place, limited: most) {
        case .success(let tree): written = tree
        case .failure(let problem): return Recorded(turns: turns, problem: problem)
        }
        // Whole seconds, as Git keeps them, so a turn listed later is equal to this one.
        let date = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        func store(_ turn: Int, _ phase: Phase, _ message: String) -> String? {
            guard let commit = Self.commit(written, at: path, place: place, message: message, date: date),
                  Git.run(["update-ref", ref(session: session, turn: turn, phase: phase), commit], at: path) != nil else { return nil }
            return commit
        }
        var problem: SnapshotProblem?
        if let open {
            if let end = store(open.index, .end, open.prompt) { turns[turns.count - 1].end = end } else { problem = .git }
        }
        if phase == .start {
            let next = (turns.last?.index ?? 0) + 1
            if let start = store(next, .start, prompt) {
                turns.append(Turn(index: next, prompt: prompt.isEmpty ? emptyMessage : prompt, date: date, start: start, end: nil))
                turns = trimmed(turns, at: path, session: session)
            } else {
                problem = .git
            }
        }
        return Recorded(turns: turns, problem: problem)
    }

    /// How many turns an open session keeps. Weeks of heavy use; each one is two refs, which every
    /// Git command that lists refs in the user's repository reads.
    static let mostTurns = 200
    /// Dropped this many at a time, so not every turn past the limit pays for it.
    static let trimStep = 20

    /// Drops the oldest turns past the limit. The newest, open or not, and the undo point stay.
    private static func trimmed(_ turns: [Turn], at path: String, session: String) -> [Turn] {
        guard turns.count >= mostTurns + trimStep else { return turns }
        let old = turns.dropLast(mostTurns)
        let refs = old.flatMap { [ref(session: session, turn: $0.index, phase: .start), ref(session: session, turn: $0.index, phase: .end)] }
        return deleteRefs(refs, at: path) ? Array(turns.suffix(mostTurns)) : turns
    }

    /// In one go; ones that don't exist are fine.
    private static func deleteRefs(_ refs: [String], at path: String) -> Bool {
        guard !refs.isEmpty else { return true }
        let input = Data(refs.map { "delete \($0)\n" }.joined().utf8)
        return Git.run(["update-ref", "--stdin"], at: path, input: input) != nil
    }

    // MARK: - Reading

    /// Every recorded turn, oldest first.
    static func turns(at path: String, session: String) -> [Turn] {
        let format = "%(refname)%09%(objectname)%09%(committerdate:unix)%09%(contents:subject)"
        guard let listing = Git.run(["for-each-ref", "--format=" + format, prefix(session: session)], at: path) else { return [] }
        var starts: [Int: (commit: String, date: Date, prompt: String)] = [:]
        var ends: [Int: String] = [:]
        for line in listing.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let name = (fields[0] as NSString).lastPathComponent
            let parts = name.split(separator: "-")
            guard parts.count == 2, let turn = Int(parts[0]) else { continue }
            if parts[1] == "start" {
                starts[turn] = (fields[1], Date(timeIntervalSince1970: Double(fields[2]) ?? 0), fields.count > 3 ? fields[3] : "")
            } else if parts[1] == "end" {
                ends[turn] = fields[1]
            }
        }
        return starts.keys.sorted().compactMap { index in
            guard let start = starts[index] else { return nil }
            return Turn(index: index, prompt: start.prompt, date: start.date, start: start.commit, end: ends[index])
        }
    }

    /// The next turn number for a session.
    static func nextTurn(at path: String, session: String) -> Int {
        (turns(at: path, session: session).last?.index ?? 0) + 1
    }

    /// Files changed between two snapshots, or between a snapshot and the live workspace.
    static func changedFiles(at path: String, from: String, to: String?) -> [String] {
        func changed(to other: String, _ environment: [String: String]) -> [String] {
            let found = changes(at: path, from: from, to: other, environment: environment)
            return found.files + found.large
        }
        if let to { return changed(to: to, [:]) }
        return withScratchObjects(at: path) { environment in
            guard let live = snapshot(at: path, message: "Sandtrout: compare", environment: environment) else { return [] }
            return changed(to: live, environment)
        }
    }

    /// A unified diff between two snapshots, or between a snapshot and the live workspace.
    static func diff(at path: String, from: String, to: String?, ignoreWhitespace: Bool = false) -> String {
        let args = ["-c", "core.quotePath=false", "diff", "--no-renames"] + (ignoreWhitespace ? ["-w"] : [])
        func text(to other: String, _ environment: [String: String]) -> String {
            let found = changes(at: path, from: from, to: other, environment: environment)
            let without = found.unsaved.isEmpty ? [] : ["--", ":/"] + found.unsaved.map { ":(top,exclude,literal)" + $0 }
            return (Git.run(args + [from, other] + without, at: path, environment: environment, trim: false) ?? "") + largePatch(found.large)
        }
        if let to { return text(to: to, [:]) }
        return withScratchObjects(at: path) { environment in
            guard let live = snapshot(at: path, message: "Sandtrout: compare", environment: environment) else { return "" }
            return text(to: live, environment)
        }
    }

    // MARK: - Restoring

    /// Puts the workspace's files back the way they were in `commit`. Files that didn't exist
    /// then are removed; ignored files are left alone. The index, HEAD and branches aren't
    /// touched. Returns a snapshot of the workspace from just before, so the restore can itself
    /// be undone, and the files it had no copy of: nothing is deleted or overwritten unless one
    /// of the two snapshots holds what is there now.
    /// `only` limits the restore to those repository-relative paths, so files other agents in the
    /// same folder changed are left alone; nil restores everything that differs.
    static func restore(at path: String, to commit: String, session: String, only: Set<String>? = nil) -> Result<Restored, CheckpointError> {
        guard let before = take(at: path, message: "Before restoring a checkpoint") else {
            return .failure(.notARepository)
        }
        guard let skippedThen = skipped(in: commit, at: path) else {
            return .failure(.git("couldn't read which large files the checkpoint left out, so nothing was changed"))
        }
        _ = Git.run(["update-ref", prefix(session: session) + "undo", before.commit], at: path)
        let root = before.root
        func full(_ file: String) -> String { (root as NSString).appendingPathComponent(file) }
        func differing(_ filter: String) -> [String] {
            let list = paths(at: path, from: commit, to: before.commit, filter: filter)
            return only.map { allowed in list.filter(allowed.contains) } ?? list
        }
        guard let gitDir = Git.run(["rev-parse", "--absolute-git-dir"], at: path) else { return .failure(.notARepository) }
        let index = (gitDir as NSString).appendingPathComponent("\(temporaryRestore)\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: index) }
        let environment = ["GIT_INDEX_FILE": index]
        // Not in the checkpoint: made since, unless it was there and too large to save.
        let tooLarge = Set(skippedThen.map { diskName($0.path) })
        let made = differing("A").filter { !tooLarge.contains(diskName($0)) }
        let added = made.filter { !isFolder(full($0)) }
        var left = made.filter { isFolder(full($0)) }.map { LeftFile(path: $0, reason: .repository) }
        // Only files that differ are written, so untouched files keep their modification times
        // and file watchers (dev servers, test runners) don't rebuild everything.
        let edited = differing("MT"), missing = differing("D")
        // Undoing this restore touches exactly these files.
        saveUndoScope(Set(edited + missing + added), gitDir: gitDir, session: session)
        guard Git.run(["read-tree", commit], at: path, environment: environment) != nil else {
            return .failure(.git("couldn't read the checkpoint"))
        }
        // Removed before anything is written: a new "Notes.md" is the same file as an old
        // "notes.md" on most Macs, and a new file can sit where an old folder was.
        for file in added {
            try? FileManager.default.removeItem(atPath: full(file))
            removeEmptyParents(of: full(file), upTo: root)
        }
        var changed: [String] = []
        for file in missing {
            // An empty folder holds nothing to lose; one with anything in it stays.
            if isFolder(full(file)) { rmdir(full(file)) }
            guard fileInfo(full(file)) != nil else { changed.append(file); continue }
            // Something is there that the snapshot from just before doesn't hold (it grew too
            // large, or is ignored now), so overwriting it couldn't be undone.
            if isFolder(full(file)) || !matches(file, commit: commit, root: root) {
                let large = before.skipped.contains { diskName($0.path) == diskName(file) }
                left.append(LeftFile(path: file, reason: large ? .changed : .unsaved))
            }
        }
        for file in edited + changed where isBlocked(file, root: root) {
            left.append(LeftFile(path: file, reason: edited.contains(file) ? .repository : .unsaved))
        }
        let blocked = Set(left.map(\.path))
        changed = (edited + changed).filter { !blocked.contains($0) }
        var start = 0
        while start < changed.count {
            let batch = Array(changed[start..<min(start + 200, changed.count)])
            guard Git.run(["checkout-index", "-f", "--"] + batch, at: root, environment: environment) != nil else {
                return .failure(.git("couldn't write the checkpoint's files"))
            }
            start += 200
        }
        left += leftLarge(then: skippedThen, now: before.skipped, root: root, handled: Set(missing), scope: only)
        return .success(Restored(undo: before.commit, left: left.sorted { $0.path < $1.path }))
    }

    /// Files a session's turns changed from turn `from` on: what reverting to before that turn
    /// should touch. Other sessions' edits in the same folder aren't in it.
    static func touched(at path: String, session: String, from turn: Int) -> Set<String> {
        withScratchObjects(at: path) { environment in
            var result = Set<String>()
            var live: String?
            for entry in turns(at: path, session: session) where entry.index >= turn {
                if entry.end == nil, live == nil { live = snapshot(at: path, message: "Sandtrout: compare", environment: environment) }
                guard let end = entry.end ?? live else { continue }
                let found = changes(at: path, from: entry.start, to: end, environment: environment)
                result.formUnion(found.files + found.large)
            }
            return result
        }
    }

    /// The files the last restore changed, so undoing it touches nothing else.
    static func undoScope(at path: String, session: String) -> Set<String>? {
        guard let gitDir = Git.run(["rev-parse", "--absolute-git-dir"], at: path),
              let data = FileManager.default.contents(atPath: undoScopeFile(gitDir: gitDir, session: session)) else { return nil }
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\0").map(String.init))
    }

    private static func undoScopeFile(gitDir: String, session: String) -> String {
        (gitDir as NSString).appendingPathComponent("kuronami-undo-\(session)")
    }

    private static func saveUndoScope(_ files: Set<String>, gitDir: String, session: String) {
        let data = Data(files.sorted().joined(separator: "\0").utf8)
        FileManager.default.createFile(atPath: undoScopeFile(gitDir: gitDir, session: session), contents: data)
    }

    /// The snapshot taken before the most recent restore, if any.
    static func undoPoint(at path: String, session: String) -> String? {
        Git.run(["rev-parse", "--verify", "-q", prefix(session: session) + "undo"], at: path)
    }

    /// Deletes a session's checkpoints (when it's closed or its worktree archived).
    static func prune(at path: String, session: String) {
        // The undo scope sits in the git dir of whichever checkout restored: this one's, or
        // the main repository's when `path` is a worktree. What snapshots there learned goes too:
        // nothing may refer to those objects now. An agent still at work there hashes once more.
        let folders = Git.run(["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"], at: path) ?? ""
        for gitDir in Set(folders.split(separator: "\n").map(String.init)) {
            let files = [undoScopeFile(gitDir: gitDir, session: session)] + learned.map { (gitDir as NSString).appendingPathComponent($0) }
            for file in files { try? FileManager.default.removeItem(atPath: file) }
        }
        guard let listing = Git.run(["for-each-ref", "--format=%(refname)", prefix(session: session)], at: path) else { return }
        _ = deleteRefs(listing.split(separator: "\n").map(String.init), at: path)
    }

    /// Paths (from the repository root) that differ between two commits. NUL-separated, so Git
    /// never quotes a name ("\303\251.txt" for "é.txt") into one that doesn't exist.
    static func paths(at path: String, from: String, to: String, filter: String?,
                              environment: [String: String] = [:]) -> [String] {
        var args = ["diff", "--name-only", "-z", "--no-renames"]
        if let filter { args.append("--diff-filter=" + filter) }
        return (Git.run(args + [from, to], at: path, environment: environment, trim: false) ?? "").split(separator: "\0").map(String.init)
    }

    private static func removeEmptyParents(of file: String, upTo root: String) {
        var directory = (file as NSString).deletingLastPathComponent
        while directory.count > root.count, directory.hasPrefix(root),
              let contents = try? FileManager.default.contentsOfDirectory(atPath: directory), contents.isEmpty {
            try? FileManager.default.removeItem(atPath: directory)
            directory = (directory as NSString).deletingLastPathComponent
        }
    }
}

enum CheckpointError: Error, Equatable, CustomStringConvertible {
    case notARepository
    case git(String)

    var description: String {
        switch self {
        case .notARepository: return "this folder isn't a Git repository"
        case .git(let message): return message
        }
    }
}

/// A small Git runner with its own environment, independent of AppKit so the logic built on it
/// is tested anywhere Git is installed.
enum Git {
    static var executable: String { GitBinary.path }

    /// Snapshots need an author even on machines with no Git identity configured.
    static let identity = [
        "GIT_AUTHOR_NAME": "Sandtrout", "GIT_AUTHOR_EMAIL": "kuronami@localhost",
        "GIT_COMMITTER_NAME": "Sandtrout", "GIT_COMMITTER_EMAIL": "kuronami@localhost",
    ]

    /// Output (trimmed unless `trim` is false), or nil when Git fails.
    static func run(_ arguments: [String], at path: String, environment extra: [String: String] = [:],
                    input: Data? = nil, trim: Bool = true, timeout: TimeInterval = 30) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.qualityOfService = .utility
        // No hooks or fsmonitor: snapshots must never run repository code.
        process.arguments = ["-C", path, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                             "-c", "commit.gpgsign=false"] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment.merge(extra) { _, new in new }
        process.environment = environment
        guard let result = try? ChildProcess.run(process, input: input, timeout: timeout), result.succeeded else { return nil }
        let text = String(decoding: result.output, as: UTF8.self)
        return trim ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}
