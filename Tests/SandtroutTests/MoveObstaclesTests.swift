import XCTest
@testable import Sandtrout

/// What stands in the way of the move, and Claude Code's names for its folders. In a made-up home.
final class MoveObstaclesTests: XCTestCase {
    private var home: URL!
    private let fm = FileManager.default
    private var old: URL { home.appendingPathComponent(".old") }
    private var new: URL { home.appendingPathComponent(".new") }

    override func setUpWithError() throws {
        let place = fm.temporaryDirectory.appendingPathComponent("obstacles-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: place, withIntermediateDirectories: true)
        home = URL(fileURLWithPath: try XCTUnwrap(realpath(place.path, nil).map { String(cString: $0) }), isDirectory: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: home) }

    private func write(_ text: String, to path: String) throws {
        let file = home.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    /// Saves one maker that works in `folder` of the data folder, and returns its two names in Claude Code.
    private func maker(in folder: String) throws -> (old: String, new: String) {
        let place = old.appendingPathComponent(folder)
        try fm.createDirectory(at: place, withIntermediateDirectories: true)
        let saved = [["id": "A", "label": "alpha", "kind": "claude", "cwd": place.path, "agentSessionId": "talk-a"]]
        try write(String(decoding: try JSONSerialization.data(withJSONObject: saved), as: UTF8.self), to: ".old/sessions.json")
        return (try XCTUnwrap(ClaudeFolders.claudeFolder(for: place.path)),
                try XCTUnwrap(ClaudeFolders.claudeFolder(for: new.appendingPathComponent(folder).path)))
    }

    /// As Claude Code 2.1.358 itself named them.
    func testNamesAreClaudeCodes() {
        XCTAssertEqual(ClaudeFolders.claudeFolder(for: "/Users/me/.sandtrout/worktrees/a_b"), "-Users-me--sandtrout-worktrees-a-b")
        XCTAssertEqual(ClaudeFolders.claudeFolder(for: "/caf\u{E9}-\u{1F41F}x"), "-caf----x", "a fish is two units")
        XCTAssertNil(ClaudeFolders.claudeFolder(for: "/cafe\u{301}"), "not certain")
        let ten = String(repeating: "abcdefghi-", count: 10), six = String(ten.prefix(60))
        let start = "/tmp/claude-1001/s/202007804592/scratchpad/long/\(six)"
        let short = "\(start)/\((ten + ten).prefix(91))", long = "\(start)/\((ten + ten).prefix(92))"
        XCTAssertEqual(short.count, 200)
        XCTAssertEqual(ClaudeFolders.claudeFolder(for: short)?.count, 200)
        XCTAssertEqual(ClaudeFolders.claudeFolder(for: long)?.suffix(7), "-ilchg4")
    }

    func testNothingInTheWay() throws {
        let names = try maker(in: "worktrees/shop/alpha")
        XCTAssertEqual(try MoveObstacles.find(old, new), [], "no conversation yet")
        try write("talk", to: ".claude/projects/\(names.old)/talk-a.jsonl")
        XCTAssertEqual(try MoveObstacles.find(old, new), [])
        try write("other", to: ".claude/projects/\(names.new)/talk-b.jsonl")
        try write("talk", to: ".claude/projects/\(names.new)/talk-a.jsonl")
        XCTAssertEqual(try MoveObstacles.find(old, new), [], "another conversation, and the same one twice")
    }

    func testTwoDifferentFilesAreInTheWay() throws {
        let names = try maker(in: "worktrees/shop/alpha")
        try write("talk", to: ".claude/projects/\(names.old)/talk-a.jsonl")
        try write("mine", to: ".claude/projects/\(names.old)/memory/MEMORY.md")
        try write("yours", to: ".claude/projects/\(names.new)/memory/MEMORY.md")
        let found = try MoveObstacles.find(old, new)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found[0].hasPrefix("@alpha: ") && found[0].contains("“memory/MEMORY.md”"), found[0])
    }

    func testALongNameIsFoundAndAnUnknownSumIsInTheWay() throws {
        let names = try maker(in: "worktrees/\(String(repeating: "shop-", count: 20))/\(String(repeating: "alpha-", count: 20))")
        XCTAssertGreaterThan(names.old.count, 200)
        try write("talk", to: ".claude/projects/\(names.old)/talk-a.jsonl")
        XCTAssertEqual(try MoveObstacles.find(old, new), [])
        XCTAssertEqual(try MoveInventory.read(old).conversations.keys.sorted(), ["A cwd"])
        let projects = home.appendingPathComponent(".claude/projects")
        try fm.moveItem(at: projects.appendingPathComponent(names.old), to: projects.appendingPathComponent(names.old.prefix(200) + "-other1"))
        XCTAssertEqual(try MoveObstacles.find(old, new).count, 1)
    }

    func testAFolderThatIsALinkStaysWhereItIs() throws {
        let names = try maker(in: "worktrees/shop/alpha")
        try write("talk", to: ".claude/projects/\(names.old)/talk-a.jsonl")
        try write("other", to: ".claude/projects/\(names.new)/talk-a.jsonl")
        XCTAssertEqual(try MoveObstacles.find(old, new).count, 1)
        try fm.moveItem(at: old, to: home.appendingPathComponent("disk"))
        try fm.createSymbolicLink(atPath: old.path, withDestinationPath: home.appendingPathComponent("disk").path)
        XCTAssertEqual(try MoveObstacles.find(old, new), [])
    }

    func testReadsOnly() throws {
        let names = try maker(in: "worktrees/shop/alpha")
        try write("talk", to: ".claude/projects/\(names.old)/talk-a.jsonl")
        let before = try fm.subpathsOfDirectory(atPath: home.path).sorted()
        _ = try MoveObstacles.find(old, new)
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: home.path).sorted(), before)
    }
}
