import XCTest
@testable import Sandtrout

/// What is said in a group of the service, and its board: the older part that was read, joined with
/// what comes live.
@MainActor
final class BrainTalkTests: XCTestCase {
    private func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }

    private func state(messages: [String] = [], notes: [String] = [], claims: [String] = []) throws -> BrainState {
        let group = #"{"id":"g1","name":"atlas","members":["a","b"],"created_at":1}"#
        return try XCTUnwrap(BrainState(snapshot: json(#"{"epoch":"e","seq":1,"groups":[\#(group)],"messages":[\#(messages.joined(separator: ","))],"notes":[\#(notes.joined(separator: ","))],"claims":[\#(claims.joined(separator: ","))]}"#)))
    }

    private func message(_ id: String, at: Int, from sender: String, to target: String, _ text: String, post: String? = nil, group: String? = nil, state: String = "read") -> String {
        let post = post.map { #""\#($0)""# } ?? "null", group = group.map { #""\#($0)""# } ?? "null"
        return #"{"id":"\#(id)","target":"\#(target)","target_label":"\#(target)","text":"\#(text)","post_id":\#(post),"group":\#(group),"state":"\#(state)","created_at":\#(at),"sender":\#(sender)}"#
    }

    private let owner = #"{"kind":"client","id":"w1","label":"mac"}"#
    private func agent(_ id: String) -> String { #"{"kind":"agent","id":"\#(id)","label":"\#(id)"}"# }

    private func talk(_ state: BrainState) throws -> [BrainPost] { BrainPost.live(in: try XCTUnwrap(state.groups["g1"]), state) }

    // MARK: - What was said

    func testPostsAndWhatAgentsWroteToEachOtherAreInOnePlace() throws {
        let state = try state(messages: [
            message("m1", at: 10, from: owner, to: "a", "all of you", post: "p1", group: "g1"),
            message("m2", at: 10, from: owner, to: "b", "all of you", post: "p1", group: "g1", state: "queued"),
            message("m3", at: 11, from: agent("a"), to: "b", "only you"),
            message("m4", at: 12, from: agent("a"), to: "stranger", "not of this ring"),
            message("m5", at: 13, from: owner, to: "a", "the owner, to one"),
        ])
        let posts = BrainPost.merged([], try talk(state))
        XCTAssertEqual(posts.map(\.text), ["all of you", "only you"])
        XCTAssertEqual(posts.map(\.writerName), ["You", "@a"])
        XCTAssertEqual(posts.map(\.readers), [nil, "@b"])
        XCTAssertEqual(posts.map(\.outcome), ["1 waiting · 1 read", "read"])
    }

    func testAnAgentOfTheOldWayIsNotTakenForTheOwner() throws {
        let state = try state(messages: [message("m1", at: 1, from: #"{"kind":"agent","id":null,"label":"old"}"#, to: "a", "hi", post: "p1", group: "g1"),
                                         message("m2", at: 2, from: #"{"kind":"tako","id":null,"label":"Sandtrout"}"#, to: "a", "hi", post: "p2", group: "g1")])
        XCTAssertEqual(BrainPost.merged([], try talk(state)).map(\.writerName), ["@old", "Sandtrout"])
    }

    func testOlderAndLiveAreJoinedWithoutDoubles() throws {
        let history = try XCTUnwrap(BrainPost.history(json(#"""
        {"history":[
        {"id":"p0","at":5,"sender":{"kind":"client","label":"mac"},"text":"long ago","to_group":true,"targets":[{"agent":"a","label":"a","message":"m0","state":"read"}]},
        {"id":"p1","at":10,"sender":{"kind":"client","label":"mac"},"text":"now","to_group":true,
         "targets":[{"agent":"a","label":"a","message":"m1","state":"queued"},{"agent":"b","label":"b","message":"m2","state":"read"}]},
        {"id":"m3","at":11,"sender":{"kind":"agent","label":"a","id":"a"},"text":"psst","to_group":false,"targets":[{"agent":"b","label":"b","message":"m3","state":"read"}]}]}
        """#)))
        let live = try talk(try state(messages: [message("m1", at: 10, from: owner, to: "a", "now", post: "p1", group: "g1", state: "delivered"),
                                                 message("m3", at: 11, from: agent("a"), to: "b", "psst"),
                                                 message("m4", at: 12, from: agent("b"), to: "a", "new")]))
        let posts = BrainPost.merged(history, live)
        XCTAssertEqual(posts.map(\.id), ["p0", "p1", "m3", "m4"])
        XCTAssertEqual(posts[1].outcome, "1 delivered · 1 read", "the live state counts, and a copy only the server has stays")
        XCTAssertEqual(posts[2].readers, "@b")
        XCTAssertEqual(BrainPost.merged(history, live), BrainPost.merged(history, live.reversed()))
    }

    func testAHistoryThatMakesNoSenseIsNoEmptyOne() throws {
        XCTAssertNil(BrainPost.history(try json(#"{"messages":[]}"#)))
        XCTAssertEqual(BrainPost.history(try json(#"{"history":[]}"#)), [])
        XCTAssertEqual(BrainPost.history(try json(#"{"history":[{"text":"no id"}]}"#)), [])
        let odd = try XCTUnwrap(BrainPost.history(json(#"{"history":[{"id":"x","sender":{"kind":"agent","label":"a"},"targets":[{"message":"m1","label":"b","state":"of a later version"}]}]}"#))?.first)
        XCTAssertEqual(odd.outcome, "unknown")
        XCTAssertFalse(odd.didNotArrive)
    }

    func testWhatDidNotArriveIsNamed() throws {
        let state = try state(messages: [message("m1", at: 1, from: owner, to: "a", "x", post: "p", group: "g1", state: "refused"),
                                         message("m2", at: 1, from: owner, to: "b", "x", post: "p", group: "g1")])
        let post = try XCTUnwrap(try talk(state).first)
        XCTAssertTrue(post.didNotArrive)
        XCTAssertEqual(post.outcome, "1 not sent · 1 read")
        XCTAssertEqual(post.outcomeByName, "@a: not sent\n@b: read")
    }

    // MARK: - The board

    private func note(_ number: Int, at: Int, board: String = "group:g1", kind: String = "note", author: String = "a", authorID: String? = "a") -> String {
        #"{"id":"n\#(number)","board":"\#(board)","number":\#(number),"kind":"\#(kind)","author":"\#(author)","author_id":\#(authorID.map { #""\#($0)""# } ?? "null"),"text":"note \#(number)","at":\#(at)}"#
    }

    private func claim(_ id: String, _ path: String, by agent: String, until: Int, project: String = "/srv/atlas", at: Int = 10) -> String {
        #"{"id":"\#(id)","project":"\#(project)","path":"\#(path)","agent":"\#(agent)","label":"\#(agent)","at":\#(at),"until":\#(until)}"#
    }

    /// What was read while this window held `state`.
    private func reading(notes: [String] = [], claims: [String] = [], while state: BrainState) throws -> BrainBoardContent {
        try XCTUnwrap(BrainBoardContent(json(#"{"board":"group:g1","notes":[\#(notes.joined(separator: ","))],"claims":[\#(claims.joined(separator: ","))]}"#), while: state))
    }

    private let now = Date(timeIntervalSince1970: 100)

    func testAGroupsBoardHasItsNotesAndTheFilesItsAgentsReserved() throws {
        let state = try state(notes: [note(1, at: 10), note(2, at: 20, kind: "decision"), note(3, at: 30, board: "project:/srv/atlas")],
                              claims: [claim("c1", "src/b", by: "b", until: 500), claim("c2", "src/a", by: "a", until: 500),
                                       claim("c3", "docs", by: "stranger", until: 500), claim("c4", "old", by: "a", until: 99)])
        let group = BrainBoardContent(.group("g1"), in: state, whole: nil, now: now)
        XCTAssertEqual(group.notes.map(\.id), ["n2", "n1"], "newest first")
        XCTAssertEqual(group.notes.map(\.isDecision), [true, false])
        XCTAssertEqual(group.claims.map(\.path), ["src/a", "src/b"], "what ran out is free")
        let project = BrainBoardContent(.project("/srv/atlas"), in: state, whole: nil, now: now)
        XCTAssertEqual(project.notes.map(\.id), ["n3"])
        XCTAssertEqual(project.claims.map(\.path), ["docs", "src/a", "src/b"], "a file is reserved for the whole project")
        XCTAssertEqual(BrainBoardContent(.project("/srv/other"), in: state, whole: nil, now: now), BrainBoardContent())
    }

    func testOlderNotesComeFromTheReadingAndRemovedOnesDoNotComeBack() throws {
        // This window keeps the newest: 1 was too old for it already when the board was read.
        let whole = try reading(notes: [note(1, at: 1), note(2, at: 20), note(3, at: 30)], while: state(notes: [note(2, at: 20), note(3, at: 30)]))
        let now = try state(notes: [note(2, at: 20), note(4, at: 40)])
        XCTAssertEqual(BrainBoardContent(.group("g1"), in: now, whole: whole, now: self.now).notes.map(\.id), ["n4", "n2", "n1"], "3 was removed since")
        XCTAssertEqual(BrainBoardContent(.group("g1"), in: try state(), whole: whole, now: self.now).notes.map(\.id), ["n1"])
    }

    func testImportedNotesStandWhereTheirDatesPutThem() throws {
        let state = try state(notes: [note(1, at: 50, kind: "decision"), note(2, at: 60), note(3, at: 5), note(4, at: 6), note(5, at: 6)])
        XCTAssertEqual(BrainBoardContent(.group("g1"), in: state, whole: nil, now: now).notes.map(\.id), ["n2", "n1", "n5", "n4", "n3"])
    }

    func testAnOldNoteThatIsHeldDoesNotHideWhatOnlyTheReadingHas() throws {
        // Held: an imported note older than all, and the newest. 1 and 2 are only on the server.
        let held = try state(notes: [note(9, at: 1), note(3, at: 30)])
        let whole = try reading(notes: [note(1, at: 10), note(2, at: 20), note(3, at: 30), note(9, at: 1)], while: held)
        XCTAssertEqual(BrainBoardContent(.group("g1"), in: held, whole: whole, now: now).notes.map(\.id), ["n3", "n2", "n1", "n9"])
    }

    func testAnAnswerThatMakesNoSenseIsNoEmptyBoard() throws {
        XCTAssertNil(BrainBoardContent(try json(#"{"board":"group:g1"}"#), while: BrainState()))
        XCTAssertEqual(BrainBoardContent(try json(#"{"notes":[],"claims":[]}"#), while: BrainState()), BrainBoardContent())
    }

    func testTheOwnersOwnNotesSaySo() throws {
        let state = try state(notes: [note(1, at: 1, author: "mac", authorID: nil), note(2, at: 2), note(3, at: 3, author: "old", authorID: nil)])
        XCTAssertEqual(state.notes(on: .group("g1")).map(BrainWords.author), ["You", "@a", "@old"])
    }

    func testWhatWasNotDoneIsSaid() {
        XCTAssertNil(BrainWords.notDone(.done, .connected(version: nil)))
        XCTAssertEqual(BrainWords.notDone(.refused("no such note"), .connected(version: nil)), "Your server said no: no such note")
        XCTAssertNotNil(BrainWords.notDone(.unknown, .connected(version: nil)))
        XCTAssertEqual(BrainWords.notDone(nil, .notRunning), BrainWords.unreachable(.notRunning))
        XCTAssertEqual(BrainWords.heardEarlier(.notRunning, lastHeard: nil, now: now), BrainWords.unreachable(.notRunning))
        XCTAssertTrue(BrainWords.heardEarlier(.notRunning, lastHeard: Date(timeIntervalSince1970: -200), now: now).hasSuffix("last heard, 5 min ago."))
    }

    func testANotesLengthIsCountedAsTheServiceDoes() {
        XCTAssertEqual(BrainNoteLimit.over(String(repeating: "x", count: 1_000)), 0)
        XCTAssertEqual(BrainNoteLimit.over(String(repeating: "é", count: 1_003)), 3)
        XCTAssertEqual(BrainNoteLimit.over(String(repeating: "👩‍💻", count: 334)), 2, "one sign, three characters there")
    }
}
