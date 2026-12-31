import Foundation
import XCTest
@testable import Sandtrout

/// The poll's reading: no git while nothing changed, and never a stale answer when something did.
final class WorkspaceStatsTests: XCTestCase {
    private var fixture: GitFixture!
    private var now: TimeInterval = 0
    private var calls: [String] = []
    private var root: String { fixture.root }

    override func setUpWithError() throws {
        fixture = try GitFixture()
        now = 0
        calls = []
    }

    override func tearDown() { fixture = nil }

    private func stats(_ watcher: WorkspaceWatching = WorkspaceWatcher()) -> WorkspaceStats {
        WorkspaceStats(git: { [unowned self] in
            self.calls.append($0.count > 2 ? $0[2] : "")
            return runGit($0)
        }, clock: { [unowned self] in self.now }, watcher: watcher)
    }

    private func target(_ path: String) -> WorkspaceStats.Target { .init(path: path, base: "main", isWorktree: true) }

    /// Settles (making the fixture leaves events of its own), then forgets the calls so far.
    private func settle(_ stats: WorkspaceStats, _ target: WorkspaceStats.Target) {
        var quiet = 0
        for _ in 0..<100 where quiet < 3 {
            let before = calls.count
            _ = stats.reading(target)
            quiet = calls.count == before ? quiet + 1 : 0
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(quiet, 3, "never settled: \(calls.suffix(10))")
        calls = []
    }

    /// The reading once it differs from `old`: file events take a moment to arrive.
    private func next(_ stats: WorkspaceStats, _ target: WorkspaceStats.Target, after old: WorkspaceStats.Reading) -> WorkspaceStats.Reading {
        for _ in 0..<100 {
            let reading = stats.reading(target)
            if reading != old { return reading }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return old
    }

    func testAnIdleWorktreeRunsNoGit() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        fixture.commit(tree, "mine.txt")
        fixture.write(tree, "new.txt", "one\n")
        let first = stats.reading(target)
        print("Executed \(calls.count) git commands on the first reading (\(calls.joined(separator: ", ")))")
        XCTAssertLessThanOrEqual(calls.count, 8)
        settle(stats, target)
        for tick in 1...20 {
            now = TimeInterval(tick * 10)
            XCTAssertEqual(stats.reading(target), first)
        }
        XCTAssertEqual(calls, [])
        XCTAssertEqual(first, .init(diff: DiffStat(added: 2, removed: 0, files: 2), uncommitted: 1, risk: WorkAtRisk(uncommitted: 1, unmerged: 1)))
    }

    func testEverythingIsReadAgainNowAndThen() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        settle(stats, target)
        now = WorkspaceStats.fullInterval - 1
        _ = stats.reading(target)
        XCTAssertEqual(calls, [])
        now = WorkspaceStats.fullInterval + 1
        _ = stats.reading(target)
        XCTAssertTrue(calls.contains("status") && calls.contains("for-each-ref"), "\(calls)")
    }

    func testEditsAreNoticed() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        settle(stats, target)
        var last = stats.reading(target)
        fixture.write(tree, "a.txt", "one\ntwo\n")
        last = next(stats, target, after: last)
        XCTAssertEqual(last.diff, DiffStat(added: 2, removed: 1, files: 1))
        // The file already shows as changed: git status answers the same as before.
        fixture.write(tree, "a.txt", "one\ntwo\nthree\n")
        last = next(stats, target, after: last)
        XCTAssertEqual(last.diff, DiffStat(added: 3, removed: 1, files: 1))
        fixture.write(tree, "deep/er/new.txt", "x\n")
        last = next(stats, target, after: last)
        XCTAssertEqual(last.diff, DiffStat(added: 4, removed: 1, files: 2))
        XCTAssertEqual(last.risk, WorkAtRisk(uncommitted: 2, unmerged: 0))
        XCTAssertFalse(calls.contains("for-each-ref"), "an edit moves no branch: \(calls)")
        fixture.git(tree, "checkout", "-q", "--", "a.txt")
        XCTAssertNoThrow(try FileManager.default.removeItem(atPath: tree + "/deep"))
        for _ in 0..<100 where last.diff?.isEmpty == false { last = next(stats, target, after: last) }
        XCTAssertEqual(last.diff?.isEmpty, true)
    }

    /// These are seen without the file events at all.
    func testCommitsBranchesAndBaseUpdatesAreNoticedAtOnce() {
        fixture.addOrigin()
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 0)
        fixture.commit(tree, "mine.txt")
        XCTAssertEqual(stats.reading(target).risk, WorkAtRisk(uncommitted: 0, unmerged: 1))
        XCTAssertEqual(stats.reading(target).diff?.files, 1)

        // The base takes it in.
        fixture.git(root, "merge", "-q", "--no-ff", "-m", "merge", "sandtrout/agent")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 0)
        XCTAssertEqual(stats.reading(target).diff?.files, 0)

        // A new commit, pushed.
        fixture.commit(tree, "more.txt")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 1)
        fixture.git(tree, "push", "-q", "origin", "HEAD:refs/heads/deep/er/name")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 0)

        // Another branch.
        fixture.git(tree, "switch", "-q", "-c", "elsewhere", "main~1")
        XCTAssertEqual(stats.reading(target).diff?.files, 0)
        fixture.git(tree, "switch", "-q", "sandtrout/agent")
        XCTAssertEqual(stats.reading(target).diff?.files, 1)

        // Branches packed into one file, and moved from there.
        fixture.git(root, "pack-refs", "--all")
        XCTAssertEqual(stats.reading(target).diff?.files, 1)
        fixture.git(root, "merge", "-q", "--no-ff", "-m", "merge more", "sandtrout/agent")
        XCTAssertEqual(stats.reading(target).diff?.files, 0)
    }

    func testFreshLooksEvenWhenNothingSeemsToHaveChanged() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        _ = stats.reading(target)
        fixture.write(tree, "new.txt", "x\n")
        XCTAssertEqual(stats.reading(target).diff?.files, 0, "the watcher here is blind")
        XCTAssertEqual(stats.reading(target, fresh: true).diff?.files, 1)
    }

    func testEveryoneAskingAboutAFinishedTurnSharesOneReading() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        fixture.write(tree, "new.txt", "x\n")
        now = 10
        let first = stats.reading(target, fresh: true)
        calls = []
        now = 12
        XCTAssertEqual(stats.reading(target, since: 9), first)
        XCTAssertEqual(stats.changedPaths(target, since: 9), ["new.txt"])
        XCTAssertEqual(calls, [])
        _ = stats.reading(target, since: 11)
        XCTAssertEqual(calls, ["status"], "read before the turn it is asked about ended")
        calls = []
        // The watcher here is blind, but the file itself tells.
        fixture.write(tree, "new.txt", "x\ny\n")
        XCTAssertEqual(stats.reading(target, since: 11).diff?.added, 2)
        fixture.commit(tree, "mine.txt")
        XCTAssertEqual(stats.changedPaths(target, since: 11), ["mine.txt", "new.txt"])
    }

    func testChangedPathsAreTheFilesOfTheWholeDiff() throws {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats()
        fixture.commit(tree, "moved.txt")
        fixture.git(tree, "mv", "a.txt", "z.txt")
        fixture.write(tree, "moved.txt", "edited\n")
        fixture.write(tree, "deep/é.txt", "x\n")
        XCTAssertEqual(stats.changedPaths(target), ["a.txt", "moved.txt", "z.txt", "deep/é.txt"])
        XCTAssertEqual(stats.changedPaths(target), Review.fileDiffs(at: tree, base: "main").map(\.path))
        fixture.write(tree, "moved.txt\nx", "x\n")
        fixture.git(tree, "add", "-A")
        XCTAssertEqual(stats.changedPaths(target)?.contains("moved.txt\nx"), true, "a name is never quoted")
        fixture.write(tree, " first.txt", "x\n")
        fixture.git(tree, "add", "-A")
        XCTAssertEqual(stats.changedPaths(target)?.first, " first.txt", "a name keeps its spaces")
        XCTAssertNil(stats.changedPaths(self.target(tree + "-gone")))
    }

    func testNewFilesAreCountedAgainOnlyOnceTouched() throws {
        var counts = NewFileLines(), read = 0
        fixture.write(root, "new.txt", "one\n")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "new.txt")
        func total(_ files: [String], after: TimeInterval) -> Int {
            read = 0
            return counts.total(files, at: root, now: Date() + after) { read += 1; return Review.lineCount($0) }
        }
        XCTAssertEqual(total(["new.txt"], after: 0), 1)
        XCTAssertEqual(total(["new.txt"], after: 60), 1)
        XCTAssertEqual(read, 1, "written a moment before it was counted")
        XCTAssertEqual(total(["new.txt"], after: 60), 1)
        XCTAssertEqual(read, 0)
        fixture.write(root, "new.txt", "one\ntwo\n")
        XCTAssertEqual(total(["new.txt", "link"], after: 60), 4)
        XCTAssertEqual(total(["new.txt", "link"], after: 60), 4)
        XCTAssertEqual(read, 1, "a link is followed every time")
    }

    func testAnUnwatchableFolderIsReadEveryTime() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(BrokenWatcher())
        _ = stats.reading(target)
        calls = []
        fixture.write(tree, "new.txt", "x\n")
        XCTAssertEqual(stats.reading(target).diff?.files, 1)
        XCTAssertEqual(calls, ["status"], "a new file needs no diff from git")
    }

    func testFailuresAreNeitherShownNorRemembered() {
        let tree = fixture.worktree("agent")
        fixture.commit(tree, "mine.txt")
        var broken = true
        let stats = WorkspaceStats(git: { broken && $0.contains("diff") ? nil : runGit($0) }, clock: { 0 }, watcher: StillWatcher())
        XCTAssertNil(stats.reading(target(tree)).diff)
        broken = false
        XCTAssertEqual(stats.reading(target(tree)).diff?.files, 1)
    }

    func testAPlainFolderRunsNoGitAndAMissingOneSaysSo() throws {
        let plain = fixture.folder + "/plain", stats = stats()
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        XCTAssertEqual(stats.reading(.init(path: plain, base: nil, isWorktree: false)), .init())
        XCTAssertEqual(calls, [])
        XCTAssertFalse(stats.reading(target(plain + "-gone")).folderExists)
    }

    func testAWorktreeMadeAgainInTheSamePlace() {
        let tree = fixture.worktree("agent"), target = target(tree), stats = stats(StillWatcher())
        fixture.commit(tree, "mine.txt")
        XCTAssertEqual(stats.reading(target).risk?.unmerged, 1)
        fixture.git(root, "worktree", "remove", tree)
        XCTAssertFalse(stats.reading(target).folderExists)
        fixture.git(root, "worktree", "add", "-q", "-b", "second", tree)
        XCTAssertEqual(stats.reading(target).risk, WorkAtRisk(uncommitted: 0, unmerged: 0))
    }

    func testWhichFileEventsMatter() {
        for path in ["/r/src/", "/r/", "/r", "/", "/r/.github/", "/r/.git/modules/lib/", "/r/.claude/"] {
            XCTAssertTrue(WorkspaceWatcher.matters(path, root: "/r"), path)
        }
        for path in ["/r/.git/", "/r/.git/objects/ab/", "/r/.git/refs/kuronami/x/", "/r/.claude/worktrees/other/src/"] {
            XCTAssertFalse(WorkspaceWatcher.matters(path, root: "/r"), path)
        }
    }

    /// Never reports a change.
    private final class StillWatcher: WorkspaceWatching {
        func changes(under root: String) -> UInt64? { 0 }
        func stop(_ root: String) {}
    }

    private final class BrokenWatcher: WorkspaceWatching {
        func changes(under root: String) -> UInt64? { nil }
        func stop(_ root: String) {}
    }
}
