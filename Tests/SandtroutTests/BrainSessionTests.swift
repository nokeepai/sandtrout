import XCTest
@testable import Sandtrout

/// The client for the service on the server, without a connection: the recorded session of the
/// service itself, and what a bad line, a gap or a replaced database does.
final class BrainSessionTests: XCTestCase {
    private struct Step {
        let isFromWindow: Bool
        let line: Data
        let json: BrainJSON
    }

    /// The recorded connections, one after the other.
    private func recording() throws -> [[Step]] {
        var connections: [[Step]] = []
        for text in BrainFixture.session.split(separator: "\n") {
            let json = try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8))
            guard let from = json["from"]?.text, let message = json["message"] else { continue }
            if message["method"]?.text == "hello" { connections.append([]) }
            connections[connections.count - 1].append(Step(isFromWindow: from == "window", line: try JSONEncoder().encode(message), json: message))
        }
        return connections
    }

    private func line(_ text: String) -> BrainLine { BrainLine(Data(text.utf8))! }

    private func sent(_ outputs: [BrainSession.Output]) -> [BrainJSON] {
        outputs.compactMap { output in
            if case .send(let data) = output { return try? JSONDecoder().decode(BrainJSON.self, from: data) } else { return nil }
        }
    }

    private func methods(_ outputs: [BrainSession.Output]) -> [String] { sent(outputs).compactMap { $0["method"]?.text } }

    private func hello(epoch: String = "e1", version: Int = 1, more: String = "") -> String {
        #"{"id":1,"result":{"protocol":\#(version),"server_version":"0.1.0","capabilities":["agents"],"epoch":"\#(epoch)","head":0,"client":"mac"\#(more)}}"#
    }

    private func snapshot(id: Int, epoch: String = "e1", seq: Int, approvals: String = "", agents: String = "") -> String {
        #"{"id":\#(id),"result":{"epoch":"\#(epoch)","seq":\#(seq),"agents":[\#(agents)],"groups":[],"messages":[],"approvals":[\#(approvals)]}}"#
    }

    private func event(_ seq: Int, _ type: String, _ data: String) -> String { #"{"event":{"seq":\#(seq),"at":1.5,"type":"\#(type)","data":\#(data)}}"# }

    private func approval(_ id: String = "a1", state: String = "pending", cut: String = "false", kind: String = "permission",
                          always: Bool = false, rule: String = "null") -> String {
        #"{"id":"\#(id)","kind":"\#(kind)","agent_label":"api","tool":"Bash","summary":"Bash: ls","detail":{"command":"ls"},"# +
            #""is_cut":\#(cut),"can_always":\#(always),"lasting_rule":\#(rule),"state":"\#(state)","answered_by":{"label":"phone"},"created_at":5}"#
    }

    private func live(seq: Int = 10, approvals: String = "") -> BrainSession {
        var session = BrainSession()
        _ = session.opened(token: "t")
        _ = session.received(line(hello()))
        _ = session.received(line(snapshot(id: 2, seq: seq, approvals: approvals)))
        _ = session.received(line(#"{"id":3,"result":{"head":\#(seq)}}"#))
        XCTAssertTrue(session.isLive)
        return session
    }

    // MARK: - The recording

    func testTheFirstRecordedConnectionReplaysToItsEnd() throws {
        var session = BrainSession()
        var asked = session.opened(token: "example-window-token")
        for step in try recording()[0] {
            if step.isFromWindow {
                // The rest are commands that only the recording gave: their answers mean nothing here.
                if ["hello", "snapshot", "subscribe"].contains(step.json["method"]?.text) { XCTAssertEqual(sent(asked), [step.json]) }
                continue
            }
            let outputs = session.received(try XCTUnwrap(BrainLine(step.line)))
            if !sent(outputs).isEmpty { asked = outputs }
            for case .stop(let stop) in outputs { XCTFail("\(stop)") }
        }
        XCTAssertTrue(session.isLive)
        XCTAssertEqual(session.serverVersion, "0.1.0")
        XCTAssertEqual(session.state.seq, 22)
        XCTAssertEqual(session.state.agents.values.first?.label, "api")
        XCTAssertEqual(session.state.agents.values.first?.costUSD, nil, "null is unknown, not zero")
        XCTAssertEqual(session.state.allGroups.map(\.name), ["release"])
        XCTAssertEqual(session.state.messages.mapValues(\.state), ["m1": .read, "m2": .read])
        XCTAssertEqual(session.state.approvals["a1"]?.state, .denied)
        XCTAssertEqual(session.state.approvals["a1"]?.answeredBy, "mac")
        XCTAssertTrue(session.openApprovals.isEmpty)
    }

    func testTheRecordedSecondAnswerIsToldWhoWasFirst() throws {
        let step = try XCTUnwrap(recording()[0].first { $0.json["error"]?["code"]?.text == "already_answered" })
        guard case .failure(6, let refusal)? = BrainLine(step.line) else { return XCTFail() }
        XCTAssertEqual(refusal.approval.map(BrainWords.settled), "Already denied by mac. Your answer changed nothing.")
    }

    func testTheRecordedEventsAloneGiveTheStateOfTheRecordedSnapshot() throws {
        let connections = try recording()
        let first = try XCTUnwrap(connections[0].first { $0.json["result"]?["seq"] != nil }?.json["result"])
        var state = try XCTUnwrap(BrainState(snapshot: first))
        for step in connections[0] + connections[1] {
            guard case .event(let event)? = BrainLine(step.line) else { continue }
            XCTAssertNotEqual(state.apply(event), .gap)
        }
        let last = try XCTUnwrap(connections[2].compactMap { $0.json["result"] }.last)
        let fresh = try XCTUnwrap(BrainState(snapshot: last))
        XCTAssertEqual(fresh.seq, 24)
        XCTAssertEqual(state.groups, fresh.groups)
        XCTAssertEqual(state.messages, fresh.messages)
        XCTAssertEqual(state.approvals, fresh.approvals)
    }

    func testTheRecordedResyncTakesANewSnapshot() throws {
        let third = try recording()[2]
        var session = BrainSession()
        // As if it had followed another database until 20.
        _ = session.opened(token: "x")
        _ = session.received(try XCTUnwrap(BrainLine(third[1].line)))
        _ = session.received(line(snapshot(id: 2, epoch: "00000001-0000-4000-8000-000000000001", seq: 20)))
        let refusal = try XCTUnwrap(third.first { $0.json["error"] != nil }?.json["error"])
        guard case .failure(_, let refused)? = BrainLine(try JSONEncoder().encode(BrainJSON.object(["id": .int(3), "error": refusal]))) else { return XCTFail() }
        XCTAssertEqual(methods(session.received(.failure(id: 3, refused))), ["snapshot"])
        let fresh = try XCTUnwrap(third.last?.json["result"])
        XCTAssertEqual(methods(session.received(.result(id: 4, fresh))), ["subscribe"])
        XCTAssertEqual(session.state.seq, 24)
    }

    // MARK: - Numbers

    func testASeenNumberIsIgnoredAndAGapTakesANewSnapshotWithoutLosingWhatFollows() {
        var session = live(approvals: approval())
        XCTAssertEqual(session.received(line(event(10, "approval.removed", #"{"id":"a1"}"#))), [])
        XCTAssertEqual(session.openApprovals.map(\.id), ["a1"], "an old change must not be applied again")
        XCTAssertEqual(methods(session.received(line(event(12, "approval.changed", approval("a2"))))), ["snapshot"])
        XCTAssertFalse(session.isLive)
        // Comes before the snapshot, and is newer than it.
        XCTAssertEqual(session.received(line(event(13, "approval.changed", approval("a3")))), [])
        XCTAssertEqual(session.received(line(snapshot(id: 4, seq: 12, approvals: approval("a2")))), [], "it follows the log already")
        XCTAssertEqual(session.openApprovals.map(\.id), ["a2", "a3"])
        XCTAssertEqual(session.state.seq, 13)
        XCTAssertTrue(session.isLive)
    }

    func testUnknownEventsFieldsAndStatesAreNoError() {
        var session = live()
        XCTAssertEqual(session.received(line(event(11, "weather.changed", #"{"id":"w"}"#))), [])
        XCTAssertEqual(session.received(line(event(12, "agent.keys", #"{"agent":"g","keys":["enter"]}"#))), [])
        XCTAssertEqual(session.received(line(event(13, "agent.changed", #"{"id":"g","label":"api","state":"dreaming","new":[{}],"state_since":1e300}"#))), [])
        XCTAssertEqual(session.received(line(event(14, "agent.changed", #""not a record""#))), [])
        XCTAssertEqual(session.received(line(#"{"hint":"later versions may say this"}"#)), [])
        XCTAssertEqual(session.received(line(event(15, "group.changed", #"{"id":"r","name":"release","lead":null,"members":["g"],"why":"lead_exited"}"#))), [])
        XCTAssertEqual(session.state.seq, 15)
        XCTAssertEqual(session.state.agents["g"]?.state, .unknown)
        XCTAssertNil(session.state.agents["g"]?.stateSince)
        XCTAssertNil(session.state.groups["r"]?.lead)
        XCTAssertEqual(session.state.groupNews["r"], "lead_exited")
        XCTAssertTrue(BrainWords.group(session.state.allGroups[0], agents: session.state.agents, news: "lead_exited").contains("Its lead ended"))
    }

    func testAHugeNumberIsAGapAndNoCrash() {
        var session = live()
        XCTAssertEqual(methods(session.received(line(event(.max, "agent.changed", "{}")))), ["snapshot"])
    }

    // MARK: - Connections

    func testAReconnectGoesOnFromTheLastNumberAndRepeatsTheCommandWithItsID() throws {
        var session = live()
        let command = BrainCommand(.message(to: "@api", text: "hi"))
        let first = try XCTUnwrap(session.submit(command).map(sent)?.first)
        session.closed()
        XCTAssertNil(session.submit(BrainCommand(.message(to: "@api", text: "later"))), "nothing is taken without a link")
        XCTAssertEqual(methods(session.opened(token: "t")), ["hello"])
        let subscribe = session.received(line(hello()))
        XCTAssertEqual(sent(subscribe).first?["params"]?["after"], .int(10))
        let again = sent(session.received(line(#"{"id":2,"result":{"head":10}}"#)))
        XCTAssertEqual(again.first?["params"], first["params"])
        XCTAssertEqual(session.received(line(#"{"id":3,"result":{"message":{}}}"#)), [.answered(command, .done)])
        XCTAssertTrue(session.commands.isEmpty)
    }

    func testANewDatabaseDropsEverythingAndNeverGetsAnOldAnswer() {
        var session = live(approvals: approval())
        let command = BrainCommand(.answer(approval: "a1", .allow))
        XCTAssertNotNil(session.submit(command))
        session.closed()
        _ = session.opened(token: "t")
        let outputs = session.received(line(hello(epoch: "e2")))
        XCTAssertEqual(outputs.first, .answered(command, .unknown))
        XCTAssertEqual(methods(outputs), ["snapshot"])
        XCTAssertNil(session.state.epoch)
        XCTAssertTrue(session.state.approvals.isEmpty)
        // Another request that has the same id now.
        _ = session.received(line(snapshot(id: 2, epoch: "e2", seq: 3, approvals: approval())))
        XCTAssertEqual(methods(session.received(line(#"{"id":3,"result":{"head":3}}"#))), [])
        XCTAssertEqual(session.openApprovals.map(\.id), ["a1"])
    }

    func testAnotherProtocolIsRefusedInPlainWords() {
        var session = BrainSession()
        _ = session.opened(token: "t")
        XCTAssertEqual(session.received(line(hello(version: 2))), [.stop(.wrongProtocol(server: 2))])
        _ = session.opened(token: "t")
        let refusal = #"{"id":null,"error":{"code":"unsupported_protocol","message":"this brain speaks protocol 3","protocol":3}}"#
        XCTAssertEqual(session.received(line(refusal)), [.stop(.wrongProtocol(server: 3))])
        XCTAssertTrue(BrainWords.wrongProtocol(server: 3).contains("version 3"))
    }

    func testAServiceThatOnlyAsksForSnapshotsIsLeftAlone() {
        var session = BrainSession()
        _ = session.opened(token: "t")
        var outputs = session.received(line(hello()))
        var id = 2, rounds = 0
        while case .send? = outputs.first, rounds < 50 {
            rounds += 1
            _ = session.received(line(snapshot(id: id, seq: 1)))
            outputs = session.received(line(#"{"id":\#(id + 1),"error":{"code":"resync","message":"again"}}"#))
            id += 2
        }
        XCTAssertEqual(rounds, BrainSession.mostSnapshots)
        guard case .stop(.retry)? = outputs.first else { return XCTFail("\(outputs)") }
    }

    // MARK: - Requests

    func testALateAnswerNeverBringsBackAnOldRecord() throws {
        var session = live(approvals: approval())
        let command = BrainCommand(.answer(approval: "a1", .deny))
        XCTAssertNotNil(session.submit(command))
        XCTAssertNil(session.submit(BrainCommand(.answer(approval: "a1", .allow))), "one answer at a time")
        _ = session.received(line(event(11, "approval.changed", approval(state: "denied"))))
        XCTAssertEqual(session.received(line(#"{"id":4,"result":{"approval":\#(approval())}}"#)), [.answered(command, .done)])
        XCTAssertEqual(session.state.approvals["a1"]?.state, .denied)
        XCTAssertTrue(session.openApprovals.isEmpty)
    }

    func testAnotherWindowsAnswerIsNamedAndTheRequestGoes() throws {
        var session = live(approvals: approval())
        XCTAssertNotNil(session.submit(BrainCommand(.answer(approval: "a1", .allow))))
        let refusal = #"{"id":4,"error":{"code":"already_answered","message":"a1 is already denied","approval":\#(approval(state: "denied"))}}"#
        guard case .answered(_, .alreadyAnswered(let settled))? = session.received(line(refusal)).first else { return XCTFail() }
        XCTAssertEqual(BrainWords.settled(settled), "Already denied by phone. Your answer changed nothing.")
        XCTAssertTrue(session.openApprovals.isEmpty, "before the event about it, too")

        var other = live(approvals: approval())
        _ = other.received(line(event(11, "approval.changed", approval(state: "allowed"))))
        XCTAssertTrue(other.openApprovals.isEmpty)
        XCTAssertNil(other.submit(BrainCommand(.answer(approval: "a1", .deny))))
    }

    func testOnlyAWholeRequestCanBeAllowed() {
        func choices(_ json: String) -> [BrainApproval.Decision] {
            (try? JSONDecoder().decode(BrainJSON.self, from: Data(json.utf8))).flatMap(BrainApproval.init)?.choices ?? []
        }
        XCTAssertEqual(choices(approval()), [.allow, .deny])
        XCTAssertEqual(choices(approval(always: true, rule: #"[{"rule":"Bash(ls)"}]"#)), [.allow, .always, .deny])
        XCTAssertEqual(choices(approval(always: true)), [.allow, .deny], "no lasting yes without its rule on screen")
        XCTAssertEqual(choices(approval(cut: "true", always: true, rule: "[1]")), [.deny])
        XCTAssertEqual(choices(approval(cut: "null")), [.deny])
        XCTAssertEqual(choices(approval(kind: "something new")), [.deny])
        XCTAssertEqual(choices(approval(state: "expired")), [])
        var session = live(approvals: approval(cut: "true"))
        XCTAssertNil(session.submit(BrainCommand(.answer(approval: "a1", .allow))))
        XCTAssertNotNil(session.submit(BrainCommand(.answer(approval: "a1", .deny))))
    }

    func testTheWholeDetailIsShownLineByLineWithoutControlCharacters() {
        let shown = BrainWords.detail(.object(["command": .string("ls\nrm -rf /\u{1B}[2K\u{202E}"), "timeout": .int(5)]))
        XCTAssertEqual(shown.lines, ["command:", "  ls", "  rm -rf /[2K", "timeout: 5"])
        XCTAssertEqual(shown.hidden, 2)
    }

    // MARK: - Limits

    func testLinesAreCutOutOfPiecesAndAnOverLongOneIsNotKept() {
        var reader = BrainLineReader(longest: 5)
        XCTAssertEqual(reader.lines(adding: Data("ab".utf8)), [])
        XCTAssertEqual(reader.lines(adding: Data("c\nde\nf".utf8)).map { String(decoding: $0, as: UTF8.self) }, ["abc", "de"])
        XCTAssertEqual(reader.lines(adding: Data("ghijkl".utf8)), [])
        XCTAssertTrue(reader.isOverLong)
        XCTAssertEqual(reader.lines(adding: Data("\nab\n".utf8)), [])
        XCTAssertNil(BrainLine(Data("not json".utf8)))
    }

    func testAfterALostLineTheNextConnectionTakesASnapshot() {
        var session = live()
        session.lostTrack()
        session.closed()
        _ = session.opened(token: "t")
        XCTAssertEqual(methods(session.received(line(hello()))), ["snapshot"])
    }

    func testOnlySoManyRecordsAreKeptOpenOnesFirst() {
        var state = BrainState(snapshot: .object(["epoch": .string("e"), "seq": .int(0)]))!
        let most = BrainState.mostKept
        for number in 1...(most + 50) {
            let isOpen = number == 1
            let data: [String: BrainJSON] = ["id": .string("m\(number)"), "state": .string(isOpen ? "queued" : "read"), "created_at": .int(number)]
            XCTAssertEqual(state.apply(BrainEvent(seq: number, type: "message.changed", data: .object(data))), .applied)
        }
        XCTAssertEqual(state.messages.count, most)
        XCTAssertNotNil(state.messages["m1"], "one that waits stays")
        XCTAssertNil(state.messages["m2"])
    }

    func testAThousandAgentsAreAllKeptAndThereIsStillALimit() {
        func agent(_ number: Int) -> BrainJSON { .object(["id": .string("a\(number)"), "state": .string(number == 0 ? "working" : "exited"), "created_at": .int(number)]) }
        let ids = (0..<1_000).map { BrainJSON.string("a\($0)") }
        let group = BrainJSON.object(["id": .string("g"), "members": .array(ids)])
        var state = BrainState(snapshot: .object(["epoch": .string("e"), "seq": .int(0), "agents": .array((0..<1_000).map(agent)), "groups": .array([group])]))!
        XCTAssertEqual(state.agents.count, 1_000)
        XCTAssertEqual(state.groups["g"]?.members.count, 1_000)
        for number in 1_000...BrainState.mostAgents { _ = state.apply(BrainEvent(seq: number - 999, type: "agent.changed", data: agent(number))) }
        XCTAssertEqual(state.agents.count, BrainState.mostAgents)
        XCTAssertNotNil(state.agents["a0"], "the one that works stays")
        XCTAssertNil(state.agents["a1"])
    }

    func testTheTokenIsReadFromTheLastLineOnly() {
        let token = String(repeating: "aB3_-", count: 8)
        XCTAssertEqual(BrainInstall.token(in: "Token for mac. It is shown once:\n\(token)\n"), token)
        XCTAssertNil(BrainInstall.token(in: "trout-server: something else entirely\n"))
        XCTAssertNil(BrainInstall.token(in: "Token for mac:\nnot a token at all, no"))
        XCTAssertEqual(BrainInstall.trouble(code: 44, errors: ""), .missing)
        XCTAssertEqual(BrainInstall.trouble(code: 1, errors: "trout-server: there already is a client named mac (name_taken)"), .nameTaken)
    }
}
