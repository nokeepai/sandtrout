import XCTest
@testable import Sandtrout

/// The files in Tests/Fixtures/saved-0.2.0 were written by 0.2.0's own types, with made-up values.
/// After an update each still opens and nothing in it is lost.
final class UpgradeFrom020Tests: XCTestCase {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/saved-0.2.0")

    private func file(_ name: String) throws -> Data { try Data(contentsOf: Self.folder.appendingPathComponent(name + ".json")) }

    /// What of `old` is missing or different in `new`. New fields are fine.
    private func lost(_ old: Any, _ new: Any?, at place: String) -> [String] {
        if let old = old as? [String: Any] {
            let new = new as? [String: Any]
            return old.flatMap { lost($0.value, new?[$0.key], at: place + "." + $0.key) }
        }
        if let old = old as? [Any] {
            guard let new = new as? [Any], new.count == old.count else { return [place + " has another length"] }
            return zip(old, new).enumerated().flatMap { lost($1.0, $1.1, at: place + "[\($0)]") }
        }
        return (old as? NSObject) == (new as? NSObject) ? [] : ["\(place): \(old) became \(new ?? "nothing")"]
    }

    private func assertKept(_ name: String, _ rewritten: Data) throws {
        XCTAssertEqual(lost(try JSONSerialization.jsonObject(with: file(name)), try JSONSerialization.jsonObject(with: rewritten), at: name), [])
    }

    private func assertListKept<T: Codable>(_ name: String, _ type: T.Type) throws {
        let list = SavedListFile.read(try file(name), as: type)
        XCTAssertEqual(list.unreadable, [], name)
        XCTAssertEqual(list.damaged, 0, name)
        try assertKept(name, SavedListFile.encode(list.entries, unreadable: [], pretty: true))
    }

    private func assertFileKept<T: Codable>(_ name: String, _ type: T.Type, isoDates: Bool = true) throws {
        let (decoder, encoder) = (JSONDecoder(), JSONEncoder())
        if isoDates { (decoder.dateDecodingStrategy, encoder.dateEncodingStrategy) = (.iso8601, .iso8601) }
        try assertKept(name, encoder.encode(decoder.decode(type, from: file(name))))
    }

    func testAgentsAndGroups() throws {
        try assertListKept("sessions", LaunchSpec.self)
        try assertListKept("groups", SessionGroup.self)
    }

    func testMessagesThatWait() throws {
        try assertFileKept("messages", SavedMessages.self, isoDates: false)
    }

    func testPlanMemoryAndDesk() throws {
        try assertFileKept("organizer-plan", NaibPlan.self)
        try assertFileKept("organizer-memory", NaibMemory.self)
        try assertFileKept("organizer-approvals", ApprovalMemory.self)
        try assertFileKept("organizer-desk", NaibDesk.self)
        try assertFileKept("restart-state", RestartState.self)
    }

    /// By these an agent that runs on the server is found again: its terminal, folder and command.
    func testAgentsOnTheServer() throws {
        try assertFileKept("cloud-session", CloudSessionPlan.self, isoDates: false)
        try assertFileKept("swarms", [Swarm].self, isoDates: false)
    }

    // MARK: - What programs outside read

    // The owner's own tools read these too, so they stay the same through every new name of the app.
    // These three files are written by hand after the types of the last Sandtrout.

    func testClosedAgents() throws {
        try assertListKept("closed", LaunchSpec.self)
        XCTAssertEqual(SavedListFile.read(try file("closed"), as: LaunchSpec.self).entries.map { $0.naib == true }, [false, true, false])
    }

    func testTheListForPrograms() throws {
        try assertFileKept("ht-ls", [SessionInfo].self)
        XCTAssertEqual([AgentState.starting, .working, .needsInput(""), .idle, .failed(""), .exited(0), .running].map(\.key),
                       ["starting", "working", "needs-input", "idle", "failed", "exited", "running"])
        XCTAssertEqual(SessionKind.allCases.map(\.rawValue), ["claude", "codex", "agy", "shell", "server", "browser"])
    }

    func testTheEventLog() throws {
        let line = try String(contentsOf: Self.folder.appendingPathComponent("events.jsonl"), encoding: .utf8).split(separator: "\n")[0]
        let event = try XCTUnwrap(EventLog.parse(line))
        XCTAssertEqual(EventLog.line(date: event.date, kind: event.kind, session: event.session, text: event.text, fields: event.fields), String(line))
    }
}
