import XCTest
@testable import Sandtrout

/// The service's closed agents: what a row says, and a search whose answers come late or not at all.
@MainActor
final class ClosedAgentsTests: XCTestCase {
    private static func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }

    private static func record(_ label: String, more: String = "") -> String {
        #"{"id":"id-\#(label)","label":"\#(label)","kind":"claude","state":"exited","created_at":5,"project":"/home/u/work/atlas"\#(more)}"#
    }

    private func closed(_ more: String) throws -> ClosedAgent { try XCTUnwrap(ClosedAgent(Self.json(Self.record("api", more: more)))) }

    private func answer(_ labels: [String], more: Int = 0) throws -> BrainReading {
        .gave(try Self.json(#"{"agents":[\#(labels.map { Self.record($0) }.joined(separator: ","))],"more":\#(more)}"#))
    }

    func testARowSaysWhenAndWhyItClosed() throws {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(try closed(#","closed_at":92800,"closed_because":"closed""#).ending(now: now), "Closed 2 h ago")
        XCTAssertEqual(try closed(#","closed_at":92800,"closed_because":"no quota""#).ending(now: now), "Ended 2 h ago: no quota")
        XCTAssertEqual(try closed("").ending(now: now), "Closed", "an unknown time isn't made up")
        XCTAssertNil(try closed("").firstTask)
        XCTAssertEqual(try closed("").project, "atlas")
    }

    func testASearchKeepsTheListForLater() async throws {
        let model = ClosedAgentsModel()
        XCTAssertNil(model.found)
        let all = try answer(["api", "web"], more: 12), some = try answer(["web"])
        await model.load("", read: { _ in all }, unreachable: { "" })
        XCTAssertEqual(model.found?.map(\.label), ["api", "web"])
        XCTAssertTrue(model.hasMore)
        model.query = " the page "
        XCTAssertNil(model.found, "the old list doesn't answer these words")
        var question: BrainRead?
        await model.load(model.words, pause: .zero, read: { question = $0; return some }, unreachable: { "" })
        XCTAssertEqual(question, .closedAgents(query: "the page", project: nil))
        XCTAssertEqual(model.found?.map(\.label), ["web"])
        XCTAssertFalse(model.hasMore)
        model.query = "the pages"
        XCTAssertNil(model.found, "what was found answers other words")
        model.query = ""
        XCTAssertEqual(model.found?.count, 2)
    }

    func testALateAnswerNeverShowsUnderOtherWords() async throws {
        let model = ClosedAgentsModel()
        let first = try answer(["old"]), second = try answer(["new"])
        model.query = "a"
        await model.load("a", pause: .zero, read: { _ in
            model.query = "ab"
            await model.load("ab", pause: .zero, read: { _ in second }, unreachable: { "" })
            return first
        }, unreachable: { "" })
        XCTAssertEqual(model.found?.map(\.label), ["new"])
        XCTAssertFalse(model.isLoading)
    }

    func testWithoutAnAnswerTheLastListStaysAndTheReasonIsSaid() async throws {
        let model = ClosedAgentsModel()
        let all = try answer(["api"])
        await model.load("", read: { _ in all }, unreachable: { "" })
        await model.load("", read: { _ in .unreachable }, unreachable: { "Your server can't be reached." })
        XCTAssertEqual(model.problem, "Your server can't be reached.")
        XCTAssertEqual(model.found?.count, 1)
        await model.load("", read: { _ in .refused("too slow") }, unreachable: { "" })
        XCTAssertEqual(model.problem, "too slow")
        await model.load("", read: { _ in all }, unreachable: { "" })
        XCTAssertNil(model.problem)
    }

    func testTheMacsOwnAreFoundByEveryWord() {
        let spec = LaunchSpec(label: "checkout-fix", kind: .codex, cwd: "/Users/me/shop")
        XCTAssertTrue(ClosedAgentsModel.matches(spec, ""))
        XCTAssertTrue(ClosedAgentsModel.matches(spec, "Shop checkout"))
        XCTAssertFalse(ClosedAgentsModel.matches(spec, "shop login"))
    }

    // MARK: - When a turn can be stopped

    private func agent(_ state: String, _ more: String = "") throws -> BrainAgent {
        try XCTUnwrap(BrainAgent(Self.json(#"{"id":"a","label":"api","kind":"claude","state":"\#(state)","created_at":5\#(more)}"#)))
    }

    func testOnlyARunningTurnCanBeStopped() throws {
        XCTAssertNil(TurnStop.refusal(try agent("working")))
        XCTAssertNil(TurnStop.refusal(try agent("needs_you")))
        for state in ["starting", "idle", "failed", "exited", "a later one"] { XCTAssertNotNil(TurnStop.refusal(try agent(state)), state) }
        XCTAssertNotNil(TurnStop.refusal(try agent("working", #","compacting":true"#)))
        XCTAssertNotNil(TurnStop.refusal(try agent("needs_you", #","reason_kind":"trust""#)), "Esc there quits the program")
        XCTAssertEqual(TurnStop.refusal(try agent("working", #","waits_for":["npm test"]"#)),
                       "Its turn is over. It waits for a command or helper of its own.")
    }

    func testCtrlCComesOnceAndOnlyAfterEsc() throws {
        let turn = Date(timeIntervalSince1970: 100), sent = Date(timeIntervalSince1970: 110), later = sent.addingTimeInterval(TurnStop.patience)
        let working = try agent("working", #","turn_began_at":100"#)
        XCTAssertFalse(TurnStop.mayForce(working, after: nil, now: later))
        XCTAssertTrue(TurnStop.mayForce(working, after: .init(turn: turn, at: sent, isDone: true), now: later))
        XCTAssertFalse(TurnStop.mayForce(working, after: .init(turn: turn, at: sent, isDone: true), now: sent.addingTimeInterval(12)), "the service may not have seen the end yet")
        XCTAssertFalse(TurnStop.mayForce(working, after: .init(turn: turn, at: sent), now: later))
        XCTAssertFalse(TurnStop.mayForce(working, after: .init(turn: turn, at: sent, isDone: true, wasForced: true), now: later))
        XCTAssertFalse(TurnStop.mayForce(try agent("idle"), after: .init(turn: turn, at: sent, isDone: true), now: later))
    }
}
