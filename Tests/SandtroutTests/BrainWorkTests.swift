import XCTest
@testable import Sandtrout

/// Whose changed files are asked for, and what the answers say.
final class BrainWorkTests: XCTestCase {
    private func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }

    private func agent(_ id: String, _ state: String, _ more: String = "") throws -> BrainAgent {
        try XCTUnwrap(BrainAgent(try json(#"{"id":"\#(id)","label":"\#(id)","kind":"claude","cwd":"/w","state":"\#(state)","created_at":5\#(more)}"#)))
    }

    private func all(_ plan: inout BrainWorkPlan) -> [BrainWorkPlan.Due] {
        var due: [BrainWorkPlan.Due] = []
        while let next = plan.next() { due.append(next) }
        return due
    }

    func testEachIsReadOnceAndAgainWhenItsTurnEnds() throws {
        var plan = BrainWorkPlan()
        plan.follow([try agent("a", "working"), try agent("b", "idle"), try agent("old", "exited")])
        XCTAssertEqual(all(&plan), [.init(agent: "a", turnEnded: false), .init(agent: "b", turnEnded: false)])
        plan.follow([try agent("a", "working"), try agent("b", "idle")])
        XCTAssertEqual(all(&plan), [], "nothing new")
        plan.follow([try agent("a", "needs_you"), try agent("b", "idle")])
        XCTAssertEqual(all(&plan), [], "a question is still that turn")
        plan.follow([try agent("a", "working", #","waits_for":["npm run build"]"#), try agent("b", "idle")])
        XCTAssertEqual(all(&plan), [.init(agent: "a", turnEnded: true)], "over, though a command of its own runs on")
        plan.follow([try agent("a", "idle"), try agent("b", "idle")])
        XCTAssertEqual(all(&plan), [], "that is no second end")
    }

    func testAServerThatWentSilentEndedNoTurn() throws {
        var plan = BrainWorkPlan()
        plan.follow([try agent("a", "working")])
        _ = all(&plan)
        plan.follow([try agent("a", "unknown")])
        XCTAssertEqual(all(&plan), [])
        plan.follow([try agent("a", "idle")])
        XCTAssertEqual(all(&plan), [.init(agent: "a", turnEnded: true)], "it ended meanwhile")
    }

    func testOnlyChangedNumbersAskForTheFiles() throws {
        var plan = BrainWorkPlan()
        plan.follow([try agent("a", "working"), try agent("b", "idle")])
        for next in all(&plan) { plan.wasRead(next.agent) }
        let first = try json(#"{"added":1,"removed":0,"files":1,"uncommitted":1}"#), more = try json(#"{"added":9,"removed":0,"files":2,"uncommitted":2}"#)
        XCTAssertEqual(plan.compare(["a": first, "b": first, "gone": first]), [], "nothing to compare with yet")
        XCTAssertEqual(Set(all(&plan).map(\.agent)), ["a", "b"], "they may have changed since they were read")
        XCTAssertEqual(plan.compare(["a": first, "b": first]), [], "the same numbers don't make an unread list current")
        for next in all(&plan) { plan.wasRead(next.agent) }
        XCTAssertEqual(plan.compare(["a": more, "b": first]), ["b"], "the same, so what is known of it is current")
        XCTAssertEqual(all(&plan).map(\.agent), ["a"])
        plan.wasRead("a")
        XCTAssertEqual(plan.compare(["a": .null, "b": first]), ["b"], "no answer says nothing")
        XCTAssertEqual(all(&plan), [])
    }

    func testAnAnswerThatNeverCameIsAskedForAgain() throws {
        var plan = BrainWorkPlan()
        plan.follow([try agent("a", "working")])
        _ = all(&plan)
        plan.follow([try agent("a", "idle")])
        let missed = try XCTUnwrap(plan.next())
        plan.again(missed)
        XCTAssertEqual(all(&plan), [missed], "and still as the end of its turn")
        plan.again(missed)
        plan.follow([])
        XCTAssertEqual(all(&plan), [], "nobody asks for a maker that is gone")
        plan.again(missed)
        XCTAssertEqual(all(&plan), [])
    }

    func testOneThatGitCouldNotReadIsTriedAFewTimesMoreAsTheEndOfItsTurn() throws {
        var plan = BrainWorkPlan()
        plan.follow([try agent("a", "working")])
        XCTAssertNotNil(plan.next())
        plan.wasRead("a")
        plan.follow([try agent("a", "idle")])
        let numbers = try json(#"{"added":1,"removed":0,"files":1,"uncommitted":1}"#)
        for _ in 1...BrainWorkPlan.mostRefusals {
            XCTAssertTrue(plan.wantsNumbers, "though nobody works")
            _ = plan.compare([:])
            let next = try XCTUnwrap(plan.next())
            XCTAssertTrue(next.turnEnded)
            plan.wasRefused(next)
        }
        XCTAssertFalse(plan.wantsNumbers)
        XCTAssertEqual(plan.compare([:]), [])
        XCTAssertNil(plan.next(), "not for ever")
        XCTAssertEqual(plan.compare(["a": numbers]), [])
        XCTAssertEqual(plan.next(), .init(agent: "a", turnEnded: true), "its numbers changed")
        plan.wasRead("a")
        XCTAssertEqual(plan.compare(["a": numbers]), ["a"])
        XCTAssertFalse(plan.wantsNumbers)
    }

    func testAskedForAgainDuringAReadingItStaysOwed() throws {
        var plan = BrainWorkPlan()
        plan.follow([try agent("a", "working")])
        _ = plan.next()
        plan.follow([try agent("a", "idle")])
        plan.wasRead("a")
        let second = try XCTUnwrap(plan.next())
        XCTAssertTrue(second.turnEnded)
        plan.wasRefused(second)
        XCTAssertTrue(plan.wantsNumbers)
    }

    func testChangesTellUnknownFromNothing() throws {
        let changes = try XCTUnwrap(BrainChanges(try json(#"""
        {"folder":"/w","branch":null,"head":"abc1234","base":null,"commits":["abc1234 Add login"],"more_commits":false,"file_count":140,"added":4,"removed":1,
         "files":[{"path":"src/a b.ts","added":4,"removed":1,"is_new":false},{"path":"new.ts","added":null,"removed":null,"is_new":true},{"added":1}],
         "uncommitted":null,"unpushed":0,"patch":null}
        """#)))
        XCTAssertEqual(changes.files.map(\.path), ["src/a b.ts", "new.ts"])
        XCTAssertNil(changes.files[1].added)
        XCTAssertEqual(changes.fileCount, 140)
        XCTAssertNil(changes.uncommitted)
        XCTAssertEqual(changes.unpushed, 0)
        XCTAssertNil(BrainChanges(.null))
        XCTAssertNil(BrainChanges(nil))
    }
}
