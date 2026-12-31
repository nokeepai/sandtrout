import XCTest
@testable import Sandtrout

/// Old files in ~/.sandtrout go only when nothing open or reopenable can still name them.
final class SupportJanitorTests: XCTestCase {
    private let now = Date()
    private let day: TimeInterval = 24 * 3600
    private var support = FileManager.default.temporaryDirectory.appendingPathComponent("support-janitor-unset")

    override func setUpWithError() throws {
        support = FileManager.default.temporaryDirectory.appendingPathComponent("support-janitor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    @discardableResult
    private func file(_ path: String, days: Double = 0, _ text: String = "x") throws -> URL {
        let url = support.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * day)], ofItemAtPath: url.path)
        return url
    }

    private func isThere(_ path: String) -> Bool { FileManager.default.fileExists(atPath: support.appendingPathComponent(path).path) }

    private func collect(_ conversations: [SupportJanitor.Conversation] = [], running: String? = "") {
        SupportJanitor.collect(in: support, conversations: conversations, now: now, running: { running }, log: { _ in })
    }

    func testAttachmentsStayWhileAConversationOrSandtroutsNotesNameThem() throws {
        try file("attachments/image-AAAAAAAA.png", days: 100)
        try file("attachments/image-BBBBBBBB.png", days: 100)
        try file("attachments/image-CCCCCCCC.png", days: 100)
        try file("attachments/image-DDDDDDDD.png", days: 80)
        try file("attachments/mine.png", days: 500)
        try file("messages.json", #"{"text":"see \/x\/attachments\/image-BBBBBBBB.png"}"#)
        let transcript = try file("elsewhere/talk.jsonl", "look at /x/attachments/image-AAAAAAAA.png\n")
        collect([.init(since: now.addingTimeInterval(-200 * day)) { transcript }])
        XCTAssertTrue(isThere("attachments/image-AAAAAAAA.png"), "its conversation names it")
        XCTAssertTrue(isThere("attachments/image-BBBBBBBB.png"), "a queued message names it")
        XCTAssertFalse(isThere("attachments/image-CCCCCCCC.png"))
        XCTAssertTrue(isThere("attachments/image-DDDDDDDD.png"), "too recent")
        XCTAssertTrue(isThere("attachments/mine.png"), "not one Sandtrout made")
    }

    func testAnUnreadableConversationProtectsWhatWasSavedInItsTime() throws {
        try file("attachments/image-AAAAAAAA.png", days: 100)
        try file("attachments/image-BBBBBBBB.png", days: 200)
        collect([.init(since: now.addingTimeInterval(-150 * day)) { nil }])
        XCTAssertTrue(isThere("attachments/image-AAAAAAAA.png"))
        XCTAssertFalse(isThere("attachments/image-BBBBBBBB.png"))

        try file("attachments/image-BBBBBBBB.png", days: 200)
        let missing = support.appendingPathComponent("gone.jsonl")
        collect([.init(since: now) { missing }])
        XCTAssertTrue(isThere("attachments/image-BBBBBBBB.png"), "grep couldn't read it, so nothing is known")
    }

    func testMCPFilesGoOnceUnusedForLong() throws {
        let used = "mcp-lazy/claude-0123456789abcdef.json", old = "mcp-lazy/claude-fedcba9876543210.json"
        let cached = "mcp-cache/" + String(repeating: "a", count: 64) + ".json", fresh = "mcp-cache/" + String(repeating: "b", count: 64) + ".json"
        try file(used, days: 40)
        try file(old, days: 40)
        try file(cached, days: 100)
        try file(fresh, days: 40)
        collect(running: nil)
        XCTAssertTrue(isThere(old), "the processes couldn't be listed")
        XCTAssertFalse(isThere(cached))
        XCTAssertTrue(isThere(fresh))
        collect(running: "claude --mcp-config /x/\(used) --resume 1")
        XCTAssertTrue(isThere(used), "a running maker was started with it")
        XCTAssertFalse(isThere(old))
    }
}
