import XCTest
@testable import Sandtrout

/// The files agents start with are only written when they change.
final class AgentIntegrationTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-integration-\(UUID().uuidString)")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testUnchangedIntegrationFilesAreNotWrittenAgain() throws {
        let url = folder.appendingPathComponent("mcp.json")
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
        func changed() throws -> Date { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) }
        let before = try changed()
        AgentIntegration.write("{}", to: url)
        XCTAssertEqual(try changed(), before)
        AgentIntegration.write("{ }", to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ }")
    }

    func testLinksFollowTheAppWhenItMoves() throws {
        let link = folder.appendingPathComponent("ht").path, files = FileManager.default
        for target in ["/a/ht", "/a/ht", "/b/ht"] {
            AgentIntegration.link(link, to: target)
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link), target)
        }
    }
}
