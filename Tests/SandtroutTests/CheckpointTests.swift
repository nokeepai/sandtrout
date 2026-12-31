import Foundation
import XCTest
@testable import Sandtrout

final class CheckpointTests: XCTestCase {
    private var repo: String!
    private let session = "B9C1A0F2-0000-4000-8000-000000000001"

    override func setUpWithError() throws {
        repo = NSTemporaryDirectory() + "kuronami-checkpoints-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        XCTAssertNotNil(Git.run(["init", "-q", "-b", "main"], at: repo))
        try write("README.md", "hello\n")
        try write(".gitignore", "secret.env\n")
        XCTAssertNotNil(Git.run(["add", "-A"], at: repo))
        XCTAssertNotNil(Git.run(["commit", "-q", "-m", "first"], at: repo, environment: Git.identity))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: repo)
    }

    private func write(_ name: String, _ text: String) throws {
        let url = URL(fileURLWithPath: repo).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ name: String) -> String? {
        try? String(contentsOfFile: (repo as NSString).appendingPathComponent(name), encoding: .utf8)
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: (repo as NSString).appendingPathComponent(name))
    }

    func testSnapshotLeavesIndexAndHeadAlone() throws {
        try write("README.md", "changed\n")
        try write("new.txt", "new\n")
        let head = Git.run(["rev-parse", "HEAD"], at: repo)
        let status = Git.run(["status", "--porcelain"], at: repo)
        XCTAssertNotNil(Checkpoints.snapshot(at: repo, message: "x"))
        XCTAssertEqual(Git.run(["rev-parse", "HEAD"], at: repo), head)
        XCTAssertEqual(Git.run(["status", "--porcelain"], at: repo), status)
        XCTAssertEqual(Git.run(["stash", "list"], at: repo), "")
    }

    func testTurnsRecordStartAndEndInOrder() throws {
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "add a feature")
        try write("feature.swift", "let x = 1\n")
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .end, prompt: "add a feature")
        Checkpoints.capture(at: repo, session: session, turn: 2, phase: .start, prompt: "now test it")
        let turns = Checkpoints.turns(at: repo, session: session)
        XCTAssertEqual(turns.map(\.index), [1, 2])
        XCTAssertEqual(turns[0].prompt, "add a feature")
        XCTAssertNotNil(turns[0].end)
        XCTAssertNil(turns[1].end)
        XCTAssertEqual(Checkpoints.nextTurn(at: repo, session: session), 3)
    }

    func testTurnDiffShowsOnlyThatTurn() throws {
        try write("before.txt", "earlier work\n")
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        try write("feature.swift", "let x = 1\n")
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .end, prompt: "one")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        XCTAssertEqual(Checkpoints.changedFiles(at: repo, from: turn.start, to: turn.end), ["feature.swift"])
        XCTAssertTrue(Checkpoints.diff(at: repo, from: turn.start, to: turn.end).contains("+let x = 1"))
    }

    func testDiffAgainstTheLiveWorkspace() throws {
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        try write("README.md", "hello\nmore\n")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        let objects = (Git.run(["count-objects", "-v"], at: repo) ?? "")
        XCTAssertEqual(Checkpoints.changedFiles(at: repo, from: turn.start, to: nil), ["README.md"])
        XCTAssertTrue(Checkpoints.diff(at: repo, from: turn.start, to: nil).contains("+more"))
        XCTAssertEqual(Git.run(["count-objects", "-v"], at: repo), objects, "comparing writes nothing into the repository")
    }

    func testRestoreRevertsEditsRemovesNewFilesAndKeepsIgnored() throws {
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        try write("README.md", "maker rewrote this\n")
        try write("src/deep/new.swift", "new\n")
        try write("secret.env", "TOKEN=1\n")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)

        guard case .success(let restored) = Checkpoints.restore(at: repo, to: turn.start, session: session) else {
            return XCTFail("restore failed")
        }
        XCTAssertEqual(read("README.md"), "hello\n")
        XCTAssertFalse(exists("src/deep/new.swift"))
        XCTAssertFalse(exists("src"), "empty folders the maker created go too")
        XCTAssertEqual(read("secret.env"), "TOKEN=1\n", "ignored files are never touched")
        XCTAssertEqual(restored.left, [])
        XCTAssertEqual(Checkpoints.undoPoint(at: repo, session: session), restored.undo)

        // The restore itself can be undone.
        _ = Checkpoints.restore(at: repo, to: restored.undo, session: session)
        XCTAssertEqual(read("README.md"), "maker rewrote this\n")
        XCTAssertEqual(read("src/deep/new.swift"), "new\n")
    }

    func testRestoreOnlyRewritesFilesThatDiffer() throws {
        try write("untouched.txt", "same\n")
        XCTAssertNotNil(Git.run(["add", "-A"], at: repo))
        XCTAssertNotNil(Git.run(["commit", "-q", "-m", "second"], at: repo, environment: Git.identity))
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        let untouched = (repo as NSString).appendingPathComponent("untouched.txt")
        let past = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: untouched)
        try write("README.md", "changed\n")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        _ = Checkpoints.restore(at: repo, to: turn.start, session: session)
        XCTAssertEqual(read("README.md"), "hello\n")
        let modified = try FileManager.default.attributesOfItem(atPath: untouched)[.modificationDate] as? Date
        XCTAssertEqual(modified, past, "files that didn't change aren't rewritten")
    }

    func testRestoreWorksFromASubfolder() throws {
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        try write("src/a.swift", "new\n")
        try write("README.md", "changed\n")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        let sub = (repo as NSString).appendingPathComponent("src")
        _ = Checkpoints.restore(at: sub, to: turn.start, session: session)
        XCTAssertEqual(read("README.md"), "hello\n")
        XCTAssertFalse(exists("src/a.swift"))
    }

    func testRestoreHandlesNamesGitWouldQuote() throws {
        try write("café.txt", "before\n")
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        try write("café.txt", "after\n")
        try write("naïve new.txt", "new\n")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        XCTAssertEqual(Set(Checkpoints.changedFiles(at: repo, from: turn.start, to: nil)), ["café.txt", "naïve new.txt"])
        guard case .success = Checkpoints.restore(at: repo, to: turn.start, session: session) else { return XCTFail("restore failed") }
        XCTAssertEqual(read("café.txt"), "before\n")
        XCTAssertFalse(exists("naïve new.txt"))
    }

    func testRevertLeavesOtherAgentsFilesAlone() throws {
        let other = "B9C1A0F2-0000-4000-8000-000000000002"
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "mine")
        try write("mine.swift", "mine\n")
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .end, prompt: "mine")
        // Another agent in the same folder edits meanwhile.
        Checkpoints.capture(at: repo, session: other, turn: 1, phase: .start, prompt: "theirs")
        try write("README.md", "theirs\n")
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        let scope = Checkpoints.touched(at: repo, session: session, from: 1)
        XCTAssertEqual(scope, ["mine.swift"])
        _ = Checkpoints.restore(at: repo, to: turn.start, session: session, only: scope)
        XCTAssertFalse(exists("mine.swift"))
        XCTAssertEqual(read("README.md"), "theirs\n", "the other maker's edit survives")

        // Undo touches only what the revert changed.
        try write("README.md", "theirs, later\n")
        let undo = try XCTUnwrap(Checkpoints.undoPoint(at: repo, session: session))
        _ = Checkpoints.restore(at: repo, to: undo, session: session, only: Checkpoints.undoScope(at: repo, session: session))
        XCTAssertEqual(read("mine.swift"), "mine\n")
        XCTAssertEqual(read("README.md"), "theirs, later\n")
    }

    func testRestoreLeavesIndexAlone() throws {
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        try write("README.md", "staged change\n")
        XCTAssertNotNil(Git.run(["add", "README.md"], at: repo))
        let turn = try XCTUnwrap(Checkpoints.turns(at: repo, session: session).first)
        _ = Checkpoints.restore(at: repo, to: turn.start, session: session)
        XCTAssertEqual(Git.run(["diff", "--cached", "--name-only"], at: repo), "README.md")
    }

    func testPruneRemovesASessionsRefs() {
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "one")
        Checkpoints.prune(at: repo, session: session)
        XCTAssertTrue(Checkpoints.turns(at: repo, session: session).isEmpty)
    }

    // MARK: - Reusing what the last snapshot learned

    /// The tree as it was made before anything was kept between snapshots: everything is hashed.
    private func treeFromScratch() -> String? {
        let index = NSTemporaryDirectory() + "tako-reference-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: index) }
        let environment = ["GIT_INDEX_FILE": index]
        func tree() -> String? {
            guard Git.run(["add", "-A", "--", ":/"], at: repo, environment: environment) != nil else { return nil }
            return Git.run(["write-tree"], at: repo, environment: environment)
        }
        XCTAssertNoThrow(try FileManager.default.copyItem(atPath: repo + "/.git/index", toPath: index))
        if let written = tree() { return written }
        try? FileManager.default.removeItem(atPath: index)
        _ = Git.run(["read-tree", "HEAD"], at: repo, environment: environment)
        return tree()
    }

    private func tree(of commit: String?) -> String? { commit.flatMap { Git.run(["rev-parse", $0 + "^{tree}"], at: repo) } }

    @discardableResult
    private func git(_ arguments: String...) -> String? { Git.run(arguments, at: repo, environment: Git.identity) }

    /// Enough untracked files to be worth remembering, and old enough to be trusted.
    private func generate() throws {
        for index in 0..<150 { try write("gen/\(index % 5)/f\(index).txt", "line \(index)\r\nmore\r\n") }
        Thread.sleep(forTimeInterval: 1.1)
    }

    private func cache() throws -> (cache: UntrackedCache?, others: [Checkpoints.Untracked]) {
        let place = try XCTUnwrap(Checkpoints.Place(at: repo))
        let others = try XCTUnwrap(Checkpoints.untracked(at: repo, root: place.root, environment: [:], excluding: []))
        return (UntrackedCache(place: place, path: repo, index: place.gitDir + "/index", others: others), others)
    }

    func testUntrackedFilesAreHashedOnce() throws {
        try generate()
        XCTAssertNotNil(Checkpoints.snapshot(at: repo, message: "x"))
        var (known, others) = try cache()
        XCTAssertEqual(others.count, 150)
        XCTAssertTrue(others.allSatisfy { known?.knows($0) == true })

        try write("gen/0/f0.txt", "changed\n")
        (known, others) = try cache()
        XCTAssertEqual(others.filter { known?.knows($0) != true }.map(\.path), ["gen/0/f0.txt"])
        XCTAssertEqual(tree(of: Checkpoints.snapshot(at: repo, message: "x")), treeFromScratch())
    }

    /// The tree must not depend on what an earlier snapshot saw, whatever happened since.
    func testTheTreeIsTheSameAsFromScratchInEveryState() throws {
        try generate()
        let object = try XCTUnwrap(git("hash-object", "gen/4/f4.txt"))
        func check(_ name: String, after change: () throws -> Void) throws {
            try change()
            // First: from scratch writes objects this one must be able to do without.
            let commit = Checkpoints.snapshot(at: repo, message: name)
            let expected = treeFromScratch()
            XCTAssertNotNil(expected, name)
            XCTAssertEqual(tree(of: commit), expected, name)
        }
        try check("nothing changed") {}
        try check("edited, deleted and new files") {
            try write("gen/0/f0.txt", "changed\n")
            try FileManager.default.removeItem(atPath: repo + "/gen/0/f5.txt")
            try write("gen/0/new.txt", "new\n")
        }
        try check("a saved object is gone") {
            try FileManager.default.removeItem(atPath: repo + "/.git/objects/\(object.prefix(2))/\(object.dropFirst(2))")
        }
        try check("committed on a branch") {
            git("checkout", "-q", "-b", "other")
            git("add", "gen/1")
            git("commit", "-q", "-m", "gen/1")
        }
        try check("back on main, without them") { git("checkout", "-q", "main") }
        try check("on the branch, then reset") {
            git("checkout", "-q", "other")
            git("reset", "-q", "HEAD~1")
        }
        try check("ignored since") { try write(".gitignore", "secret.env\ngen/2/\n") }
        try check("ignored but tracked") { git("add", "-f", "gen/2/f2.txt") }
        try check("not ignored any more") { try write(".gitignore", "secret.env\n") }
        try check("other line endings by attribute") { try write("gen/.gitattributes", "* text\n") }
        try check("other line endings by config") {
            try FileManager.default.removeItem(atPath: repo + "/gen/.gitattributes")
            git("config", "core.autocrlf", "input")
        }
        try check("renamed in case only") {
            XCTAssertEqual(rename(repo + "/gen/3/f3.txt", repo + "/gen/3/F3.txt"), 0)
            XCTAssertEqual(rename(repo + "/gen/4", repo + "/gen/tmp"), 0)
            XCTAssertEqual(rename(repo + "/gen/tmp", repo + "/gen/Four"), 0)
        }
        try check("a file where a folder was") {
            try FileManager.default.removeItem(atPath: repo + "/gen/0")
            try write("gen/0", "a file\n")
        }
        try check("intent to add") { git("add", "-N", "gen/3/f8.txt") }
        try check("no longer") { git("reset", "-q") }
        try check("executable, and a link") {
            XCTAssertEqual(chmod(repo + "/gen/3/f8.txt", 0o755), 0)
            try FileManager.default.removeItem(atPath: repo + "/gen/3/f13.txt")
            try FileManager.default.createSymbolicLink(atPath: repo + "/gen/3/f13.txt", withDestinationPath: "f8.txt")
        }
        try check("a repository of its own") {
            for arguments in [["init", "-q"], ["add", "f18.txt"], ["commit", "-q", "-m", "nested"]] {
                XCTAssertNotNil(Git.run(arguments, at: repo + "/gen/3", environment: Git.identity))
            }
        }
        try check("tracked as a submodule") { git("add", "gen/3") }
        try check("not a repository any more") {
            git("reset", "-q")
            try FileManager.default.removeItem(atPath: repo + "/gen/3/.git")
        }
        try check("merge in progress") {
            git("checkout", "-q", "main")
            try write("README.md", "ours\n")
            git("commit", "-q", "-a", "-m", "ours")
            git("checkout", "-q", "other")
            try write("README.md", "theirs\n")
            git("commit", "-q", "-a", "-m", "theirs")
            XCTAssertNil(git("merge", "main"))
        }
        try check("merge undone") { git("reset", "-q", "--hard") }
        try check("rebase in progress") { XCTAssertNil(git("rebase", "main")) }
        try check("rebase undone") { git("rebase", "--abort") }
        try check("the index is being written") { try write(".git/index.lock", "") }
        try check("left behind by a crash") {
            try FileManager.default.removeItem(atPath: repo + "/.git/index.lock")
            let saved = repo + "/.git/" + UntrackedCache.fileName
            let data = try XCTUnwrap(FileManager.default.contents(atPath: saved))
            try data.prefix(data.count / 2).write(to: URL(fileURLWithPath: saved))
            try write(".git/kuronami-index-crashed", "junk")
        }
        try check("index version 4") { git("update-index", "--index-version", "4") }
        try check("sparse checkout") { git("sparse-checkout", "set", "--no-cone", "/*", "!/README.md") }
    }

    /// Comparing writes objects to a scratch store; the next checkpoint must not count on them.
    func testComparingLeavesNothingToCountOn() throws {
        let commit = try XCTUnwrap(Checkpoints.snapshot(at: repo, message: "x"))
        try generate()
        XCTAssertEqual(Checkpoints.changedFiles(at: repo, from: commit, to: nil).count, 150)
        XCTAssertFalse(exists(".git/" + UntrackedCache.fileName))
    }

    // MARK: - Turn boundaries

    /// The Git commands `body` runs, in order.
    private func commands(_ body: () throws -> Void) throws -> [String] {
        let trace = NSTemporaryDirectory() + "tako-trace-" + UUID().uuidString
        setenv("GIT_TRACE", trace, 1)
        defer {
            unsetenv("GIT_TRACE")
            try? FileManager.default.removeItem(atPath: trace)
        }
        try body()
        let text = (try? String(contentsOfFile: trace, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            line.range(of: "built-in: git ").map { String(line[$0.upperBound...].prefix { $0 != " " }) }
        }
    }

    func testABoundaryStartsFewProcesses() throws {
        let snapshot = ["for-each-ref", "rev-parse", "ls-files", "add", "write-tree"]
        let record = ["commit-tree", "update-ref"]
        func ran(_ phase: Checkpoints.Phase) throws -> [String] {
            try commands { XCTAssertNil(Checkpoints.record(phase, at: repo, session: session, prompt: "x")?.problem) }
        }
        XCTAssertEqual(try ran(.start), snapshot + record)
        XCTAssertEqual(try ran(.end), snapshot + record)
        XCTAssertEqual(try ran(.start), snapshot + record)
        XCTAssertEqual(try ran(.start), snapshot + record + record, "an interrupted turn's end and the next start are one moment")
        try generate()
        XCTAssertEqual(try ran(.end).filter { $0 != "config" }, snapshot + record)
        XCTAssertEqual(try ran(.start).count, 8, "with many untracked files, the config too")
    }

    func testRecordingATurnGivesWhatIsStored() throws {
        XCTAssertNil(Checkpoints.record(.end, at: repo, session: session, prompt: "nothing is open"))
        XCTAssertEqual(Checkpoints.record(.start, at: repo, session: session, prompt: "one")?.turns.map(\.prompt), ["one"])
        try write("a.txt", "a\n")
        // Interrupted: no end came.
        let second = try XCTUnwrap(Checkpoints.record(.start, at: repo, session: session, prompt: "two"))
        XCTAssertEqual(second.turns, Checkpoints.turns(at: repo, session: session))
        XCTAssertEqual(second.turns.map(\.index), [1, 2])
        XCTAssertEqual(tree(of: second.turns[0].end), tree(of: second.turns[1].start))
        XCTAssertNil(second.turns[1].end)
        XCTAssertEqual(Checkpoints.changedFiles(at: repo, from: second.turns[0].start, to: second.turns[0].end), ["a.txt"])
        let ended = try XCTUnwrap(Checkpoints.record(.end, at: repo, session: session, prompt: "ignored"))
        XCTAssertEqual(ended.turns, Checkpoints.turns(at: repo, session: session))
        XCTAssertNotNil(ended.turns.last?.end)
    }

    func testATurnBeforeTheFirstCommitIsRecorded() throws {
        XCTAssertNotNil(git("checkout", "-q", "--orphan", "fresh"))
        let start = try XCTUnwrap(Checkpoints.record(.start, at: repo, session: session, prompt: "x")?.turns.first?.start)
        XCTAssertEqual(git("rev-list", "--count", start), "1", "no parent")
        XCTAssertEqual(tree(of: start), treeFromScratch())
    }

    func testTooMuchToSaveIsSaidNotTried() throws {
        for index in 0..<5 { try write("f\(index).txt", "x\n") }
        let recorded = try XCTUnwrap(Checkpoints.record(.start, at: repo, session: session, prompt: "x", limited: (files: 4, bytes: .max)))
        let problem = try XCTUnwrap(recorded.problem)
        XCTAssertEqual(problem, .tooMuch(files: 5, bytes: 10))
        XCTAssertTrue(recorded.turns.isEmpty)
        XCTAssertTrue(Checkpoints.describe(problem)?.contains("5 new files") == true)
        XCTAssertNil(Checkpoints.describe(Checkpoints.SnapshotProblem.git))
    }

    /// After a slow snapshot, one of an unchanged workspace reads no file.
    func testASlowSnapshotIsNotRepeatedWhenNothingChanged() throws {
        let place = try XCTUnwrap(Checkpoints.Place(at: repo))
        try write("new.txt", "new\n")
        func slowly() throws -> String {
            try Checkpoints.writeTree(at: repo, place: place, slowAfter: 0).get().id
        }
        let first = try slowly()
        XCTAssertEqual(try slowly(), first)
        var again = ""
        let ran = try commands { again = try slowly() }
        XCTAssertFalse(ran.contains("add"), "\(ran)")
        XCTAssertEqual(again, first)
        for file in ["README.md", "new.txt", "newer.txt", ".gitignore"] {
            try write(file, "edited\n")
            XCTAssertEqual(try slowly(), treeFromScratch(), file)
        }
        XCTAssertNotNil(git("add", "-A"))
        XCTAssertEqual(try slowly(), treeFromScratch())
        // Quick again on a changed workspace: nothing left to look at first.
        try write("new.txt", "last\n")
        _ = try Checkpoints.writeTree(at: repo, place: place, slowAfter: 60).get()
        XCTAssertFalse(exists(".git/" + SlowSnapshot.fileName))
    }

    func testAnIndexCutShortIsNotRead() throws {
        XCTAssertNotNil(git("add", "-A"))
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")))
        let index = try XCTUnwrap(GitIndex(bytes))
        XCTAssertNotNil(GitIndex(index.encoded))
        // An extension that says it is longer than what is there.
        var cut = index.encoded
        cut.insert(contentsOf: Array("TREE".utf8) + [0, 0, 0, 9, 1], at: cut.count - 20)
        XCTAssertNil(GitIndex(cut))
    }

    func testARememberedTreeGitCleanedUpIsForgotten() throws {
        let place = try XCTUnwrap(Checkpoints.Place(at: repo))
        try write("new.txt", "new\n")
        for _ in 0..<2 { _ = try Checkpoints.writeTree(at: repo, place: place, slowAfter: 0).get() }
        XCTAssertTrue(exists(".git/" + SlowSnapshot.fileName))
        XCTAssertNotNil(git("prune", "--expire=now"))
        _ = Checkpoints.snapshot(at: repo, message: "x")
        XCTAssertNotNil(Checkpoints.snapshot(at: repo, message: "x"))
    }

    func testAnOpenSessionKeepsItsLatestTurns() throws {
        let commit = try XCTUnwrap(Checkpoints.snapshot(at: repo, message: "x"))
        let last = Checkpoints.mostTurns + Checkpoints.trimStep - 1
        var refs = (1...last).flatMap { turn in
            [Checkpoints.Phase.start, .end].map { Checkpoints.ref(session: session, turn: turn, phase: $0) }
        }
        refs.append(Checkpoints.prefix(session: session) + "undo")
        refs.append(Checkpoints.ref(session: "other", turn: 1, phase: .start))
        let input = Data(refs.map { "create \($0) \(commit)\n" }.joined().utf8)
        XCTAssertNotNil(Git.run(["update-ref", "--stdin"], at: repo, input: input))

        let turns = try XCTUnwrap(Checkpoints.record(.start, at: repo, session: session, prompt: "newest")).turns
        XCTAssertEqual(turns, Checkpoints.turns(at: repo, session: session))
        XCTAssertEqual(turns.map(\.index), Array((last + 2 - Checkpoints.mostTurns)...(last + 1)))
        XCTAssertEqual(turns.last?.prompt, "newest")
        XCTAssertNil(turns.last?.end)
        XCTAssertEqual(Checkpoints.undoPoint(at: repo, session: session), commit)
        XCTAssertEqual(Checkpoints.turns(at: repo, session: "other").count, 1)
    }

    func testPruningForgetsWhatSnapshotsLearned() throws {
        try generate()
        Checkpoints.capture(at: repo, session: session, turn: 1, phase: .start, prompt: "x")
        XCTAssertTrue(exists(".git/" + UntrackedCache.fileName))
        Checkpoints.prune(at: repo, session: session)
        XCTAssertFalse(exists(".git/" + UntrackedCache.fileName))
        let left = try FileManager.default.contentsOfDirectory(atPath: repo + "/.git").filter { $0.hasPrefix("kuronami") }
        XCTAssertEqual(left, [])
    }

    func testOutsideARepositoryNothingHappens() throws {
        let plain = NSTemporaryDirectory() + "kuronami-plain-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: plain) }
        XCTAssertNil(Checkpoints.capture(at: plain, session: session, turn: 1, phase: .start, prompt: "x"))
        XCTAssertEqual(Checkpoints.restore(at: plain, to: "HEAD", session: session).failureValue, .notARepository)
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
