import XCTest
@testable import Sandtrout

/// Agents of the server service in the store: they show what the service says, and what the owner
/// does goes there and nowhere else. The service here is a stand-in that writes the protocol's lines.
@MainActor
final class BrainStoreTests: XCTestCase {
    private final class Line: BrainConnection {
        var written: [[String: Any]] = []
        let tell: @MainActor (BrainLinkEvent) -> Void
        init(_ tell: @escaping @MainActor (BrainLinkEvent) -> Void) { self.tell = tell }
        func write(_ line: Data) { written.append((try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]) }
        func close() {}
        func say(_ line: String) { tell(.lines([BrainLine(Data(line.utf8))!])) }
        func asked(_ method: String) -> [[String: Any]] { written.filter { $0["method"] as? String == method } }
        /// Answers the last request of this method.
        func answer(_ method: String, _ body: String) throws {
            let id = try XCTUnwrap(asked(method).last?["id"] as? Int, "\(method) was never asked")
            say(#"{"id":\#(id),\#(body)}"#)
        }
    }

    private static let api = "11111111-1111-4111-8111-111111111111", web = "22222222-2222-4222-8222-222222222222"
    private static let group = "33333333-3333-4333-8333-333333333333"
    private let suite = "BrainStoreTests"
    private var line: Line?
    private var dials = 0
    private var seq = 1
    private var folder = BoxCommandResult(exitCode: 0, stdout: "/home/user/work/atlas\n", stderr: "", timedOut: false)

    override func setUp() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        UserDefaults.standard.removeObject(forKey: MacAgents.key)
        MacAgents.hasServer = { true }
        Vault.use(MemorySecretStore())
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        (line, dials, seq) = (nil, 0, 1)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: MacAgents.key)
        MacAgents.hasServer = { DedicatedHost.isSaved() }
        TerminalSessionFactory.surfaceOverride = nil
        Vault.use(MemorySecretStore())
    }

    private func agent(_ id: String, _ label: String, _ state: String = "idle", more: String = "") -> String {
        #"{"id":"\#(id)","label":"\#(label)","kind":"claude","cwd":"/home/user/work/atlas","project":"/home/user/work/atlas","tmux":"tako-\#(label)","state":"\#(state)","created_at":5,"depth":0\#(more)}"#
    }

    /// A store that follows a connected service with these agents.
    private func scene(_ agents: String = "", groups: String = "", approvals: String = "", own: [(String, AgentState)] = [], sessions: [TerminalSession] = [], capabilities: String = #""agents""#) async throws -> (SessionStore, BrainService) {
        let result = folder
        let service = BrainService(doors: BrainService.Doors(
            hostID: { "vm-1" },
            run: { _ in BoxCommandResult(exitCode: 0, stdout: "Token for mac. It is shown once:\ntest-window-token-0123456789\n", stderr: "", timedOut: false) },
            dial: { [unowned self] tell in
                let line = Line(tell)
                (self.line, self.dials) = (line, self.dials + 1)
                return line
            },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
            folder: { _ in result }), defaults: UserDefaults(suiteName: suite)!)
        let store = sessions.isEmpty ? MessagingFixture(own).store : SessionStore(previewSessions: sessions)
        for session in sessions { session.store = store }
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        store.followBrain(service)
        service.startIfOn(notifier: AttentionNotifier())
        try await eventually("it dials") { self.line != nil }
        try connect(agents, groups: groups, approvals: approvals, capabilities: capabilities)
        return (store, service)
    }

    private func connect(_ agents: String, groups: String = "", approvals: String = "", capabilities: String = #""agents""#) throws {
        let line = try XCTUnwrap(line)
        line.say(#"{"id":1,"result":{"protocol":1,"server_version":"0.1.0","capabilities":[\#(capabilities)],"epoch":"e1","head":0}}"#)
        line.say(#"{"id":2,"result":{"epoch":"e1","seq":1,"agents":[\#(agents)],"groups":[\#(groups)],"messages":[],"approvals":[\#(approvals)]}}"#)
        line.say(#"{"id":3,"result":{"head":1}}"#)
    }

    /// A record that changed.
    private func event(_ entity: String, _ record: String) {
        seq += 1
        line?.say(#"{"event":{"seq":\#(seq),"at":6,"type":"\#(entity).changed","data":\#(record)}}"#)
    }

    // MARK: - Showing

    func testAgentsShowAsTheServiceHasThem() async throws {
        let helper = agent(Self.web, "web", "working", more: #","started_by":"\#(Self.api)","model":"opus""#)
        let (store, _) = try await scene(agent(Self.api, "api") + "," + helper)
        XCTAssertEqual(store.sessions.map(\.label), ["api", "web"])
        let api = store.sessions[0], web = store.sessions[1]
        XCTAssertTrue(api.isOnBrain && api.spec.isCloud)
        XCTAssertEqual(api.state, .idle)
        XCTAssertEqual(web.state, .working)
        XCTAssertTrue(web.spec.isSubagent)
        XCTAssertEqual(web.spec.delegatedBy?.session, api.id)
        event("agent", agent(Self.api, "backend", "failed", more: #","last_error":"no quota""#))
        XCTAssertEqual(api.label, "backend")
        XCTAssertEqual(api.state, .failed("no quota"))
        XCTAssertEqual(store.sessions.count, 2)
    }

    func testAThousandAgentsEachHaveOneCardAndAChangeIsQuick() async throws {
        let ids = (0..<1_000).map { String(format: "00000000-0000-4000-8000-%012d", $0) }
        let all = ids.enumerated().map { agent($1, "a\($0)") }.joined(separator: ",")
        let members = ids.prefix(900).map { "\"\($0)\"" }.joined(separator: ",")
        let (store, _) = try await scene(all, groups: #"{"id":"\#(Self.group)","name":"big","members":[\#(members)],"created_at":5}"#)
        XCTAssertEqual(store.sessions.compactMap(\.spec.brain?.agent), ids)
        XCTAssertEqual(store.groups.first?.members, store.sessions.prefix(900).map(\.id))
        let last = store.sessions[999], began = Date()
        for turn in 0..<20 { event("agent", agent(ids[999], "a999", turn.isMultiple(of: 2) ? "working" : "idle")) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5, "it was a search through all makers for each of them")
        XCTAssertEqual(last.state, .idle)
        event("agent", agent(Self.api, "new", "working"))
        XCTAssertEqual(store.sessions.count, 1_001)
        XCTAssertEqual(store.sessions.last?.state, .working)
    }

    func testOnlyTheServiceChangesItsState() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"))
        let api = store.sessions[0]
        api.apply(.processStarted, source: "hook", force: .working)
        api.surfaceChildExited(code: 1)
        api.surfaceProcessClosed(processAlive: false)
        XCTAssertEqual(api.state, .idle)
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testALostConnectionIsSaidAndLosesNothing() async throws {
        let (store, service) = try await scene(agent(Self.api, "api", "working"))
        let api = store.sessions[0]
        XCTAssertNil(api.silence)
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        XCTAssertNotNil(api.silence)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertFalse(service.session.isLive)
        service.tryAgain()
        try await eventually("it dials again") { self.dials == 2 }
        // The same run of the service: it is asked only for what was missed, and tells it as events.
        line?.say(#"{"id":1,"result":{"protocol":1,"server_version":"0.1.0","capabilities":["agents"],"epoch":"e1","head":2}}"#)
        XCTAssertEqual(line?.asked("snapshot").count, 0)
        XCTAssertEqual((line?.asked("subscribe").first?["params"] as? [String: Any])?["after"] as? Int, 1)
        line?.say(#"{"id":2,"result":{"head":2}}"#)
        XCTAssertNil(api.silence)
        XCTAssertEqual(api.state, .working, "as last heard, until the news arrives")
        event("agent", agent(Self.api, "api"))
        XCTAssertEqual(api.state, .idle)
        XCTAssertTrue(store.sessions[0] === api)
    }

    func testTheServicesAgentsAreNeverSavedHere() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"), own: [("old", .idle)])
        XCTAssertEqual(store.sessions.map(\.label), ["old", "api"])
        XCTAssertEqual(store.savedSpecs.map(\.label), ["old"])
    }

    func testTurnedOffItsAgentsLeaveAndTheOthersStay() async throws {
        let (store, service) = try await scene(agent(Self.api, "api", "working"), own: [("old", .idle)])
        let line = line
        service.setOn(false)
        XCTAssertEqual(store.sessions.map(\.label), ["old"])
        XCTAssertEqual(line?.asked("agent.stop").count, 0, "they go on there")
    }

    // MARK: - Starting

    /// A server that keeps what it is sent. `asked` counts how often.
    private func server(_ asked: @escaping @Sendable () -> Void) -> ServerFiles {
        ServerFiles { _, _, _ in
            asked()
            return BoxCommandResult(exitCode: 0, stdout: #"{"path":"/home/user/.sandtrout/attachments/a/shot.png"}"#, stderr: "", timedOut: false)
        }
    }

    func testFilesForANewAgentGoWhereItStarts() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shot-\(UUID().uuidString).png")
        try Data("made up".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (store, service) = try await scene()
        let sent = expectation(description: "sent once")
        let there = await ServerUploads.paths([file.path], forNewAgentOf: store, through: server { sent.fulfill() })
        XCTAssertEqual(there, ["/home/user/.sandtrout/attachments/a/shot.png"])
        await fulfillment(of: [sent], timeout: 1)

        let never = server { XCTFail("nothing may be sent") }
        MacAgents.isSwitchedOn = true
        let onMac = await ServerUploads.paths([file.path], forNewAgentOf: store, through: never)
        XCTAssertEqual(onMac, [file.path], "it starts on this Mac")
        MacAgents.isSwitchedOn = false
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        let lost = await ServerUploads.paths([file.path], forNewAgentOf: store, through: never)
        XCTAssertEqual(lost, [], "a path of the Mac would mean nothing there")
        XCTAssertEqual(store.lastError?.headline, "Nothing was sent.")
        service.setOn(false)
        let off = await ServerUploads.paths([file.path], forNewAgentOf: store, through: never)
        XCTAssertEqual(off, [file.path])
        let noStore = await ServerUploads.paths([file.path], forNewAgentOf: nil, through: never)
        XCTAssertEqual(noStore, [file.path])
    }

    func testANewAgentStartsOnTheServer() async throws {
        let (store, _) = try await scene()
        let launch = Task { await store.launch(LaunchSpec(label: "api", kind: .claude, cwd: "/home/user/work/atlas"), select: true, task: "Fix it") }
        try await eventually("it asks") { self.line?.asked("agent.start").isEmpty == false }
        XCTAssertEqual(store.savedSpecs.map(\.pendingTask), ["Fix it"], "Sandtrout may quit before the answer")
        let params = try XCTUnwrap(line?.asked("agent.start").last?["params"] as? [String: Any])
        XCTAssertEqual(params["cwd"] as? String, "/home/user/work/atlas")
        XCTAssertEqual(params["task"] as? String, "Fix it")
        XCTAssertNotNil(params["request_id"])
        // The answer comes before the agent does.
        try line?.answer("agent.start", #""result":{"agent":\#(agent(Self.api, "api", "starting"))}"#)
        event("agent", agent(Self.api, "api", "starting"))
        let session = await launch.value
        XCTAssertEqual(session.spec.brain?.agent, Self.api)
        XCTAssertEqual(store.selectedID, session.id)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual((session.surface as? FakeSurface)?.typed, [], "nothing is typed here")
    }

    func testARefusedStartKeepsTheTaskAndStartsNothingHere() async throws {
        let (store, _) = try await scene()
        let launch = Task { await store.launch(LaunchSpec(label: "api", kind: .claude, cwd: "/home/user/work/atlas"), select: true, task: "Fix it") }
        try await eventually("it asks") { self.line?.asked("agent.start").isEmpty == false }
        try line?.answer("agent.start", #""error":{"code":"limit","message":"too many makers run"}"#)
        let session = await launch.value
        guard case .failed(let why) = session.state else { return XCTFail("\(session.state)") }
        XCTAssertTrue(why.contains("too many makers run"), why)
        XCTAssertEqual(session.spec.pendingTask, "Fix it")
        XCTAssertNil(session.spec.brain?.agent)
        XCTAssertEqual(store.savedSpecs.map(\.pendingTask), ["Fix it"], "quitting now must not lose the task")
        XCTAssertEqual(store.savedSpecs.first?.neverStarted, true)
        // Restart asks again, with the task.
        session.restart()
        try await eventually("it asks again") { self.line?.asked("agent.start").count == 2 }
        XCTAssertEqual((line?.asked("agent.start").last?["params"] as? [String: Any])?["task"] as? String, "Fix it")
    }

    func testWhileTheServerIsAwayNothingStartsOnThisMac() async throws {
        let (store, _) = try await scene()
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        let session = await store.launch(LaunchSpec(label: "api", kind: .claude, cwd: "/home/user/work/atlas"), select: true, task: "Fix it")
        guard case .failed(let why) = session.state else { return XCTFail("\(session.state)") }
        XCTAssertTrue(why.contains("can't be reached"), why)
        XCTAssertEqual(session.spec.pendingTask, "Fix it")
    }

    func testWhatStillStartsTheOldWay() async throws {
        let (store, service) = try await scene()
        let plain = LaunchSpec(label: "api", kind: .claude, cwd: "/tmp")
        XCTAssertTrue(store.startsOnBrain(plain))
        XCTAssertFalse(store.startsOnBrain(plain, resume: true), "one that is restored")
        XCTAssertFalse(store.startsOnBrain(LaunchSpec(label: "sh", kind: .shell, cwd: "/tmp")))
        var other = plain
        other.naib = true
        XCTAssertFalse(store.startsOnBrain(other))
        other = plain
        other.delegatedBy = Delegator(session: UUID(), label: "old")
        XCTAssertFalse(store.startsOnBrain(other), "a helper of one that runs the old way")
        // The owner allows this Mac: the place is theirs to choose.
        MacAgents.isSwitchedOn = true
        XCTAssertFalse(store.startsOnBrain(plain))
        other = plain
        other.cloud = true
        XCTAssertTrue(store.startsOnBrain(other))
        MacAgents.isSwitchedOn = false
        service.setOn(false)
        XCTAssertFalse(store.startsOnBrain(plain))
        XCTAssertEqual(store.keptOffMac(plain, resume: false).cloud, true)
        XCTAssertNil(MessagingFixture([]).store.keptOffMac(plain, resume: false).cloud)
    }

    // MARK: - With and without a server

    private let plain = LaunchSpec(label: "api", kind: .claude, cwd: "/tmp")

    func testWithoutAServerANewAgentStartsOnThisMac() async throws {
        let (store, _) = try await scene()
        MacAgents.hasServer = { false }
        XCTAssertTrue(MacAgents.areOn)
        XCTAssertFalse(MacAgents.isSwitchedOn, "nobody touched the switch")
        XCTAssertFalse(store.startsOnBrain(plain))
        XCTAssertFalse(store.startsNewAgentsOnServer)
        XCTAssertNil(store.keptOffMac(plain, resume: false).cloud)
        let placed = await store.placed(plain, resume: false)
        XCTAssertNotEqual(placed.cloud, true)
        XCTAssertFalse(store.startsOnBrain(placed))
    }

    func testWithASavedServerItStartsThere() async throws {
        let (store, _) = try await scene()
        XCTAssertFalse(MacAgents.areOn)
        XCTAssertTrue(store.startsOnBrain(plain))
        XCTAssertTrue(store.startsNewAgentsOnServer)
        XCTAssertEqual(store.keptOffMac(plain, resume: false).cloud, true)
    }

    func testASavedServerThatCantBeReachedMovesNothingToThisMac() async throws {
        let (store, _) = try await scene()
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        XCTAssertFalse(MacAgents.areOn)
        XCTAssertTrue(store.startsOnBrain(plain))
        let session = await store.launch(plain, select: false, task: "Fix it")
        guard case .failed = session.state else { return XCTFail("\(session.state)") }
    }

    func testTheOwnersSwitchStaysAsItWasWhenAServerIsSaved() {
        MacAgents.hasServer = { false }
        for isOn in [true, false] {
            MacAgents.isSwitchedOn = isOn
            XCTAssertTrue(MacAgents.areOn)
            MacAgents.hasServer = { true }
            XCTAssertEqual(MacAgents.areOn, isOn)
            XCTAssertEqual(MacAgents.isSwitchedOn, isOn)
            MacAgents.hasServer = { false }
        }
    }

    func testAServerCountsAsSavedAlsoWhenItsFileCantBeRead() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(DedicatedHost.isSaved(in: folder))
        try Data("not a server".utf8).write(to: folder.appendingPathComponent("host.pub"))
        XCTAssertNil(DedicatedHost.configured(in: folder))
        XCTAssertTrue(DedicatedHost.isSaved(in: folder))
    }

    // MARK: - What the owner does

    func testMessagesGoToTheServiceAndNotIntoTheTerminal() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"))
        let api = store.sessions[0]
        XCTAssertNil(api.post("Look at this", from: nil).outcome.failure)
        try await eventually("it is handed over") { self.line?.asked("message.send").count == 1 }
        let params = try XCTUnwrap(line?.asked("message.send").last?["params"] as? [String: Any])
        XCTAssertEqual(params["to"] as? String, Self.api)
        XCTAssertEqual(params["text"] as? String, "Look at this")
        XCTAssertEqual((api.surface as? FakeSurface)?.typed, [])
        XCTAssertFalse(api.typeAsUser("x", submit: true))
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        XCTAssertNotNil(api.post("And this", from: nil).outcome.failure, "so the caller keeps the text")
    }

    func testCloseStopsItFirstAndTheCardGoesWithTheRecord() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", "working"))
        store.close(store.sessions[0])
        try await eventually("it is stopped") { self.line?.asked("agent.stop").count == 1 }
        XCTAssertEqual(store.sessions.count, 1, "until the service says so")
        try line?.answer("agent.stop", #""result":{"ok":true}"#)
        event("agent", agent(Self.api, "api", "exited"))
        try await eventually("it is closed") { self.line?.asked("agent.close").count == 1 }
        seq += 1
        line?.say(#"{"event":{"seq":\#(seq),"at":6,"type":"agent.removed","data":{"id":"\#(Self.api)"}}}"#)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(line?.asked("agent.stop").count, 1)
    }

    func testRestartGoesOnWithTheConversation() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", "exited"))
        store.sessions[0].restart()
        try await eventually("it is resumed") { self.line?.asked("agent.resume").count == 1 }
        XCTAssertEqual(line?.asked("agent.start").count, 0)
    }

    func testARequestIsAnsweredOnlyByTheOwnersClick() async throws {
        let request = #"{"id":"a1","kind":"permission","agent":"\#(Self.api)","agent_label":"api","tool":"Bash","summary":"Bash: ls","detail":{"command":"ls"},"is_cut":false,"state":"pending","created_at":5}"#
        let (store, service) = try await scene(agent(Self.api, "api", "needs_you"), approvals: request)
        let api = store.sessions[0]
        XCTAssertEqual(api.state, .needsInput("Bash: ls"))
        XCTAssertEqual(service.session.openApprovals.first?.agentID, Self.api)
        guard case .failure(.ownersOnly) = store.answer(api, .approve) else { return XCTFail("something else than the owner's click answered") }
        XCTAssertFalse(store.naibTakesWait(api, reason: "Bash: ls"))
        XCTAssertEqual(line?.asked("approval.answer").count, 0)
        XCTAssertTrue(store.brainSessionWaiting === api)
    }

    func testARestartedAgentGetsItsNewTerminal() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"))
        let api = store.sessions[0], before = api.surface
        event("agent", agent(Self.api, "api").replacingOccurrences(of: "tako-api", with: "tako-api-2"))
        XCTAssertFalse(api.surface === before)
        XCTAssertEqual(api.spec.brain?.tmux, "tako-api-2")
        XCTAssertTrue(store.sessions[0] === api)
    }

    func testAStopThatWasRefusedClosesNothingLater() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", "working"))
        store.close(store.sessions[0])
        try await eventually("it is asked") { self.line?.asked("agent.stop").count == 1 }
        try line?.answer("agent.stop", #""error":{"code":"internal","message":"no"}"#)
        try await eventually("the plan is dropped") { store.brainDesk.closing.isEmpty }
        event("agent", agent(Self.api, "api", "exited"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(line?.asked("agent.close").count, 0)
    }

    func testChoosingAnAgentLeavesThePageAndAlsoTheOneThatWasChosenBefore() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"))
        store.select(store.sessions[0])
        SidebarPlace.servers.open(in: store)
        XCTAssertEqual(store.place, .servers)
        store.select(store.sessions[0])
        XCTAssertNil(store.place)
        SidebarPlace.servers.open(in: store)
        SidebarPlace.servers.open(in: store)
        XCTAssertNil(store.place, "a second click closes it")
    }

    func testCloseAfterRestartOnlyCloses() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", "working"))
        store.sessions[0].restart()
        store.close(store.sessions[0])
        XCTAssertEqual(store.brainDesk.closing, [Self.api])
        XCTAssertTrue(store.brainDesk.resuming.isEmpty)
    }

    func testAnAgentWithoutAConversationIsRestartedToo() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", more: #","can_resume":false"#))
        store.sessions[0].restart()
        try await eventually("it is stopped") { self.line?.asked("agent.stop").count == 1 }
        event("agent", agent(Self.api, "api", "exited", more: #","can_resume":false"#))
        try await eventually("it starts again") { self.line?.asked("agent.resume").count == 1 }
    }

    func testAnAgentsMessageDoesNotPassAPausedGroupAndSaysItsSenderOnce() async throws {
        let record = #"{"id":"\#(Self.group)","name":"atlas","lead":null,"members":["\#(Self.api)"],"paused":PAUSED,"created_at":5}"#
        let (store, _) = try await scene(agent(Self.api, "api"), groups: record.replacingOccurrences(of: "PAUSED", with: "true"), own: [("old", .idle)])
        let api = try XCTUnwrap(store.sessions.first { $0.label == "api" }), old = try XCTUnwrap(store.sessions.first { $0.label == "old" })
        let framed = "Message from @old (Claude Code, via Sandtrout): go on"
        XCTAssertNotNil(api.post(framed, from: MessageSender(old)).outcome.failure)
        event("group", record.replacingOccurrences(of: "PAUSED", with: "false"))
        XCTAssertNil(api.post(framed, from: MessageSender(old)).outcome.failure)
        try await eventually("it goes") { self.line?.asked("message.send").count == 1 }
        XCTAssertEqual((line?.asked("message.send").last?["params"] as? [String: Any])?["text"] as? String, framed)
        XCTAssertNotNil(api.post(String(repeating: "x", count: 8_001), from: MessageSender(old)).outcome.failure, "refused at once, not later")
    }

    func testAGroupPostNamesWhoWroteItAlsoAnAgentOfTheOldWay() async throws {
        let record = #"{"id":"\#(Self.group)","name":"atlas","lead":null,"members":["\#(Self.api)"],"paused":false,"created_at":5}"#
        let (store, _) = try await scene(agent(Self.api, "api"), groups: record)
        func post(_ id: String, _ number: Int, _ sender: String) {
            event("message", #"{"id":"m\#(number)","post_id":"\#(id)","group":"\#(Self.group)","target":"\#(Self.api)","target_label":"api","text":"hello","state":"read","created_at":\#(number),"sender":\#(sender)}"#)
        }
        post("66666666-6666-4666-8666-666666666661", 10, #"{"kind":"client","id":"w","label":"mac"}"#)
        post("66666666-6666-4666-8666-666666666662", 11, #"{"kind":"agent","id":null,"label":"old"}"#)
        XCTAssertEqual(store.groups.first?.messages.map(\.from), [nil, "old"])
    }

    func testAServiceThatTakesTheWritersNameGetsItOnce() async throws {
        let (store, service) = try await scene(agent(Self.api, "api"), own: [("old", .idle)])
        line?.tell(.ended(code: 255, errors: ""))
        service.tryAgain()
        try await eventually("it dials again") { self.dials == 2 }
        try connect(agent(Self.api, "api"), capabilities: #""agents","message_writer""#)
        let api = try XCTUnwrap(store.sessions.first { $0.label == "api" }), old = try XCTUnwrap(store.sessions.first { $0.label == "old" })
        _ = api.post("Message from @old (Claude Code, via Sandtrout): go on", from: MessageSender(old))
        try await eventually("it goes") { self.line?.asked("message.send").count == 1 }
        let params = try XCTUnwrap(line?.asked("message.send").last?["params"] as? [String: Any])
        XCTAssertEqual(params["written_by"] as? String, "old")
        XCTAssertEqual(params["text"] as? String, "go on")
    }

    // MARK: - Naib

    private static let naib = "44444444-4444-4444-8444-444444444444", canRunNaib = #""agents","organizer""#
    private static let moved = #""result":{"facts":1,"tasks":1,"has_notes":false,"notes":[],"folders":[],"checkouts":[]}"#

    private func naibThere(_ state: String = "idle") -> String { agent(Self.naib, "naib", state, more: #","organizer":true"#) }

    private func withPlan(_ store: SessionStore) {
        store.naibBrain.plan = NaibPlan(goal: "open the shop", tasks: [PlanTask(id: "api", title: "Endpoint")])
    }

    /// Up to the point where the service was asked to start Naib.
    private func moveUntilTheStart(_ store: SessionStore) async throws -> Task<Void, Never> {
        withPlan(store)
        let look = Task { await store.lookAtNaibMove() }
        try await eventually("it looks") { self.line?.asked("organizer.import").count == 1 }
        XCTAssertEqual((line?.asked("organizer.import").last?["params"] as? [String: Any])?["check"] as? Bool, true)
        try line?.answer("organizer.import", Self.moved)
        await look.value
        XCTAssertEqual(store.naibMove.list?.tasks, 1)
        XCTAssertFalse(store.naibIsAway, "looking changes nothing")
        let move = Task { await store.moveNaibToServer() }
        try await eventually("it moves") { self.line?.asked("organizer.import").count == 2 }
        XCTAssertTrue(store.naibIsAway, "from now on none starts here")
        try line?.answer("organizer.import", Self.moved)
        try await eventually("it starts there") { self.line?.asked("agent.start").count == 1 }
        return move
    }

    func testNaibMovesAndOnlyTheServersOneIsLeft() async throws {
        let (store, service) = try await scene(capabilities: Self.canRunNaib)
        let move = try await moveUntilTheStart(store)
        let params = try XCTUnwrap(line?.asked("agent.start").last?["params"] as? [String: Any])
        XCTAssertEqual(params["organizer"] as? Bool, true)
        XCTAssertTrue((params["task"] as? String)?.contains("you moved from the user's Mac") == true)
        try line?.answer("agent.start", #""result":{"agent":\#(naibThere("starting"))}"#)
        await move.value
        XCTAssertEqual(service.naibPlace, .server)
        XCTAssertEqual(store.naibBrain.plan.tasks, [], "a plan here would move on beside the one there")
        XCTAssertEqual(store.naibBrain.beforeMove?.plan.tasks.map(\.id), ["api"])
        event("agent", naibThere())
        XCTAssertEqual(store.naib?.spec.brain?.agent, Self.naib)
        XCTAssertEqual(store.naib?.isNaib, true)
        XCTAssertEqual(store.naib?.spec.isCloud, true, "its terminal is the one there, so no CLI starts on this Mac under its id")
        XCTAssertFalse(store.phoneModeAvailable)
        store.startNaib()
        XCTAssertEqual(store.sessions.filter(\.isNaib).count, 1)
    }

    // rebrand:keep-start: it is about the former name beside the new one
    /// The server's word for who is the organizer is its flag. A name an agent has there counts for nothing.
    func testAServersAgentWithTheOrganizersNameGetsAnotherHere() async throws {
        let (store, service) = try await scene(agent(Self.api, "naib") + "," + agent(Self.web, "sumi"))
        defer { service.stop() }
        XCTAssertNil(store.naib)
        XCTAssertEqual(Set(store.sessions.map(\.label)), ["naib-2", "sumi-2"])
        XCTAssertNil(store.find("@naib"))
        event("agent", agent(Self.api, "naib", "working"))
        XCTAssertEqual(Set(store.sessions.map(\.label)), ["naib-2", "sumi-2"], "and keeps it")
        event("agent", agent(Self.naib, "sumi", more: #","organizer":true"#))
        store.useNaibOnServer()
        XCTAssertEqual(store.naib?.label, "naib", "the old name of a running one is shown as the new")
        XCTAssertEqual(store.find("@sumi")?.spec.brain?.agent, Self.naib)
        XCTAssertEqual(store.find("@naib")?.spec.brain?.agent, Self.naib)
    }
    // rebrand:keep-end

    func testAMoveThatFailsLeavesNaibHereWithItsPlan() async throws {
        let (store, service) = try await scene(capabilities: Self.canRunNaib)
        let move = try await moveUntilTheStart(store)
        try line?.answer("agent.start", #""error":{"code":"forbidden","message":"no room"}"#)
        await move.value
        XCTAssertEqual(service.naibPlace, .mac)
        XCTAssertTrue(store.naibMove.trouble?.contains("Naib stays on this Mac") == true)
        XCTAssertTrue(service.naibPlanRests, "the same plan is there")
        try await settleWhatIsOwed(#"{"id":"api","title":"Endpoint","deps":[],"status":"todo","ownerWorked":false,"announced":false}"#)
        try await eventually("it goes on here") { !service.naibPlanRests }
        XCTAssertFalse(service.owesNaibEnd)
        XCTAssertEqual(store.naibBrain.plan.tasks.map(\.id), ["api"])
    }

    /// The plan there is fetched once more, and then it goes.
    private func settleWhatIsOwed(_ tasks: String) async throws {
        try await eventually("its plan there is fetched") { self.line?.asked("organizer.export").count == 1 }
        XCTAssertEqual(line?.asked("organizer.tool").count, 0, "nothing goes before it is here")
        try line?.answer("organizer.export", #""result":{"format":"tako.organizer","version":1,"memory":{"projects":{},"preferences":[],"lessons":[]},"plan":{"tasks":[\#(tasks)]}}"#)
        try await eventually("its plan there goes") { self.line?.asked("organizer.tool").count == 1 }
        try line?.answer("organizer.tool", #""result":{"text":"plan cleared"}"#)
    }

    func testTheNaibThatRanHereEndsWithTheMove() async throws {
        var spec = LaunchSpec(label: "naib", kind: .claude, cwd: NSTemporaryDirectory())
        spec.naib = true
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        let mine = TerminalSession(spec: spec, resume: false)
        let (store, _) = try await scene(sessions: [mine], capabilities: Self.canRunNaib)
        XCTAssertTrue(store.naib === mine)
        let move = try await moveUntilTheStart(store)
        XCTAssertFalse(store.sessions.contains { $0 === mine }, "it ends before the one there starts")
        try line?.answer("agent.start", #""result":{"agent":\#(naibThere("starting"))}"#)
        await move.value
        XCTAssertFalse(store.sessions.contains { $0.isNaib && !$0.isOnBrain })
    }

    func testAMoveWithoutAnAnswerWaitsForTheServerToTell() async throws {
        let (store, service) = try await scene(capabilities: Self.canRunNaib)
        let move = try await moveUntilTheStart(store)
        service.setOn(false)
        await move.value
        XCTAssertEqual(service.naibPlace, .moving, "it may run there")
        XCTAssertEqual(store.naibMove.trouble, SessionStore.moveIsUnclear)
        XCTAssertEqual(store.naibBrain.plan.tasks.map(\.id), ["api"], "the plan here isn't given up yet")
        XCTAssertEqual(store.advancePlan(), [])
        service.setOn(true)
        try await eventually("it dials again") { self.dials == 2 }
        try connect(naibThere(), capabilities: Self.canRunNaib)
        try await eventually("it did arrive") { service.naibPlace == .server }
        XCTAssertEqual(store.naibBrain.plan.tasks, [])
        XCTAssertNil(store.naibMove.trouble)
        service.stop()
    }

    func testKeepingNaibHereInTheMiddleOfAMoveKeepsTodaysPlan() async throws {
        let (store, service) = try await scene(capabilities: Self.canRunNaib)
        store.naibBrain.keepBeforeMove(NaibLuggage(memory: NaibMemory(), plan: NaibPlan(tasks: [PlanTask(id: "old", title: "From an earlier move")]), notes: nil))
        let move = try await moveUntilTheStart(store)
        service.setOn(false)
        await move.value
        await store.bringNaibBack(withoutServer: true)
        XCTAssertEqual(service.naibPlace, .mac)
        XCTAssertEqual(store.naibBrain.plan.tasks.map(\.id), ["api"])
        XCTAssertEqual(store.advancePlan().count, 1, "it says why nothing starts")
        XCTAssertEqual(store.naibBrain.plan.tasks.map(\.status), [.todo])
    }

    /// Its terminal was lost, so it reads as ended, and the service would start it again.
    func testAlsoOneThatEndedIsStopped() async throws {
        let (store, _) = try await scene(naibThere("exited"), capabilities: Self.canRunNaib)
        store.brain?.setNaibPlace(.server)
        let back = Task { await store.bringNaibBack() }
        try await eventually("it is stopped") { self.line?.asked("agent.stop").count == 1 }
        try line?.answer("agent.stop", #""result":{}"#)
        try await eventually("what it knows is fetched") { self.line?.asked("organizer.export").count == 1 }
        try line?.answer("organizer.export", #""error":{"code":"forbidden","message":"no"}"#)
        try await eventually("it goes on there") { self.line?.asked("agent.resume").count == 1 }
        try line?.answer("agent.resume", #""result":{}"#)
        await back.value
        XCTAssertTrue(store.naibIsAway)
    }

    func testWhileTheServerIsAwayNoSecondNaibStartsHere() async throws {
        let (store, service) = try await scene(naibThere(), capabilities: Self.canRunNaib)
        XCTAssertNil(store.naib, "it runs there, and this Mac hasn't chosen it yet")
        XCTAssertEqual(store.sessions.count, 0, "and it is no ordinary card")
        store.useNaibOnServer()
        XCTAssertEqual(store.naib?.spec.brain?.agent, Self.naib)
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        store.startNaib()
        service.setOn(false)
        store.startNaib()
        XCTAssertTrue(store.naibIsAway)
        XCTAssertFalse(store.sessions.contains { $0.isNaib && !$0.isOnBrain })
    }

    func testNaibComesBackWithWhatItLearned() async throws {
        let (store, service) = try await scene(naibThere(), capabilities: Self.canRunNaib)
        store.useNaibOnServer()
        let back = Task { await store.bringNaibBack() }
        try await eventually("it stops there") { self.line?.asked("agent.stop").count == 1 }
        try line?.answer("agent.stop", #""result":{}"#)
        event("agent", naibThere("exited"))
        try await eventually("what it knows is fetched") { self.line?.asked("organizer.export").count == 1 }
        try line?.answer("organizer.export", #""result":{"format":"tako.organizer","version":1,"memory":{"projects":{},"preferences":[{"text":"likes tea","at":"2026-12-30T10:00:00Z"}],"lessons":[]},"plan":{"tasks":[{"id":"web","title":"Page","deps":[],"status":"todo","ownerWorked":false,"announced":false}]}}"#)
        try await eventually("its plan there goes") { self.line?.asked("organizer.tool").count == 1 }
        try line?.answer("organizer.tool", #""result":{"text":"plan cleared"}"#)
        await back.value
        XCTAssertEqual(service.naibPlace, .mac)
        XCTAssertEqual(store.naibBrain.memory.preferences.map(\.text), ["likes tea"])
        XCTAssertEqual(store.naibBrain.plan.tasks.map(\.id), ["web"])
    }

    func testAStopThatIsOwedIsDoneOnceTheServerIsBack() async throws {
        let (store, service) = try await scene(naibThere(), capabilities: Self.canRunNaib)
        store.useNaibOnServer()
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        await store.bringNaibBack(withoutServer: true)
        XCTAssertFalse(store.naibIsAway)
        service.tryAgain()
        try await eventually("it dials again") { self.dials == 2 }
        try connect(naibThere(), capabilities: Self.canRunNaib)
        try await eventually("the one there is stopped") { self.line?.asked("agent.stop").count == 1 }
        XCTAssertTrue(service.owesNaibEnd)
        try line?.answer("agent.stop", #""result":{}"#)
        event("agent", naibThere("exited"))
        try await settleWhatIsOwed(#"{"id":"web","title":"Page","deps":[],"status":"done","ownerWorked":true,"announced":false}"#)
        try await eventually("it is settled") { !service.owesNaibEnd && !service.naibPlanRests }
        XCTAssertEqual(store.naibBrain.plan.tasks.map(\.id), ["web"], "what was done there since comes along")
        service.stop()
    }

    // MARK: - Closed agents, stopping a turn

    private func closed(_ id: String, _ label: String) throws -> ClosedAgent {
        let json = #"{"id":"\#(id)","label":"\#(label)","kind":"claude","state":"exited","created_at":5,"closed_at":6,"closed_because":"closed"}"#
        return try XCTUnwrap(ClosedAgent(JSONDecoder().decode(BrainJSON.self, from: Data(json.utf8))))
    }

    private func params(_ method: String) -> [String: Any]? { line?.asked(method).last?["params"] as? [String: Any] }

    func testReopeningShowsTheAgentOnceItIsBack() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"))
        let web = try closed(Self.web, "web")
        let reopening = Task { await store.reopenOnBrain(web) }
        try await eventually("the service is asked") { self.line?.asked("agent.reopen").count == 1 }
        XCTAssertEqual(params("agent.reopen")?["agent"] as? String, Self.web)
        try line?.answer("agent.reopen", #""result":{"agent":{"id":"\#(Self.web)"}}"#)
        event("agent", agent(Self.web, "web", "starting"))
        await reopening.value
        XCTAssertEqual(store.selected?.label, "web")
        XCTAssertNil(store.lastError)
    }

    func testAnAgentThatCannotComeBackSaysWhy() async throws {
        let (store, _) = try await scene(agent(Self.api, "api"))
        let web = try closed(Self.web, "web")
        let reopening = Task { await store.reopenOnBrain(web) }
        try await eventually("the service is asked") { self.line?.asked("agent.reopen").count == 1 }
        try line?.answer("agent.reopen", #""error":{"code":"not_found","message":"its folder is gone"}"#)
        await reopening.value
        XCTAssertEqual(store.lastError?.headline, "@web wasn't reopened.")
        XCTAssertEqual(store.lastError?.detail.contains("its folder is gone"), true)
    }

    func testOneStillOnTheListIsOnlyShown() async throws {
        let (store, _) = try await scene(agent(Self.api, "api") + "," + agent(Self.web, "web", "exited"))
        await store.reopenOnBrain(try closed(Self.web, "web"))
        XCTAssertEqual(store.selected?.label, "web")
        XCTAssertEqual(line?.asked("agent.reopen").count, 0)
    }

    func testATurnIsStoppedWithEscAndOnlyThenWithCtrlC() async throws {
        let working = agent(Self.api, "api", "working", more: #","turn_began_at":100"#)
        let (store, _) = try await scene(working)
        let api = store.sessions[0]
        XCTAssertNil(store.turnStopRefusal(api))
        XCTAssertFalse(store.mayForceTurnStop(api))
        store.stopTurn(api, hard: true)
        XCTAssertNotNil(store.lastError, "Ctrl-C is never the first step")
        store.stopTurn(api)
        try await eventually("Esc is asked for") { self.line?.asked("agent.interrupt").count == 1 }
        XCTAssertEqual(params("agent.interrupt")?["hard"] as? Bool, false)
        XCTAssertEqual(store.turnStopRefusal(api), "It was just asked to stop.")
        let later = Date().addingTimeInterval(TurnStop.patience + 5)
        XCTAssertFalse(store.mayForceTurnStop(api, now: later), "nobody knows yet that Esc was pressed")
        try line?.answer("agent.interrupt", #""result":{}"#)
        try await eventually("it is known") { store.mayForceTurnStop(api, now: later) }
        XCTAssertFalse(store.mayForceTurnStop(api), "it had no time to stop")
        // As if the time had passed: Ctrl-C goes once, and nothing more to this turn after it.
        func wait() { store.brainDesk.stops[Self.api]?.at = Date().addingTimeInterval(-TurnStop.patience - 1) }
        wait()
        store.stopTurn(api, hard: true)
        try await eventually("Ctrl-C is asked for") { self.line?.asked("agent.interrupt").count == 2 }
        XCTAssertEqual(params("agent.interrupt")?["hard"] as? Bool, true)
        try line?.answer("agent.interrupt", #""result":{}"#)
        try await eventually("it is known") { store.brainDesk.stops[Self.api]?.isDone == true }
        wait()
        XCTAssertEqual(store.turnStopRefusal(api)?.contains("already"), true)
        store.stopTurn(api)
        store.stopTurn(api, hard: true)
        XCTAssertFalse(store.mayForceTurnStop(api))
        XCTAssertEqual(store.brainDesk.stops[Self.api]?.wasForced, true)
        XCTAssertEqual(line?.asked("agent.interrupt").count, 2)
        event("agent", agent(Self.api, "api", "working", more: #","turn_began_at":200"#))
        XCTAssertFalse(store.mayForceTurnStop(api, now: later), "this is another turn")
        XCTAssertNil(store.turnStopRefusal(api))
    }

    func testAStopThatWasRefusedCanBeAskedForAgain() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", "working", more: #","turn_began_at":100"#))
        let api = store.sessions[0]
        store.stopTurn(api)
        try await eventually("Esc is asked for") { self.line?.asked("agent.interrupt").count == 1 }
        try line?.answer("agent.interrupt", #""error":{"code":"not_running","message":"no turn"}"#)
        try await eventually("it is said") { store.lastError?.headline == "@api wasn't stopped." }
        XCTAssertNil(store.turnStopRefusal(api))
    }

    func testNothingIsStoppedWithoutTheConnectionOrATurn() async throws {
        let (store, _) = try await scene(agent(Self.api, "api") + "," + agent(Self.web, "web", "working", more: #","waits_for":["npm test"]"#))
        XCTAssertEqual(store.turnStopRefusal(store.sessions[0]), "No turn is running.")
        XCTAssertFalse(store.sessions[1].stopSubagent().ok, "its turn is over")
        event("agent", agent(Self.web, "web", "working"))
        XCTAssertNil(store.turnStopRefusal(store.sessions[1]))
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        XCTAssertNotNil(store.turnStopRefusal(store.sessions[1]))
        store.stopTurn(store.sessions[1])
        XCTAssertEqual(line?.asked("agent.interrupt").count, 0)
    }

    // MARK: - What it works on

    private func change(_ record: String) throws {
        seq += 1
        try XCTUnwrap(line).say(#"{"event":{"seq":\#(seq),"at":1,"type":"agent.changed","data":\#(record)}}"#)
    }

    private static let changes = #""result":{"changes":{"folder":"/home/user/work/atlas","branch":"main","head":"abc","files":[{"path":"a.ts","added":4,"removed":1,"is_new":false}],"file_count":1,"added":4,"removed":1,"uncommitted":1,"unpushed":2,"patch":null}}"#

    func testItsChangedFilesComeFromTheService() async throws {
        let (store, _) = try await scene(agent(Self.api, "api", "working") + "," + agent(Self.web, "web"))
        let api = try XCTUnwrap(store.brainSession(Self.api)), web = try XCTUnwrap(store.brainSession(Self.web))
        XCTAssertEqual(api.serverWorkText(), ServerWork.unread)
        try await eventually("it asks for one") { self.line?.asked("agent.changes").count == 1 }
        try line?.answer("agent.changes", Self.changes)
        XCTAssertEqual(line?.asked("agent.changes").count, 1, "one question at a time")
        try await eventually("then for the other") { self.line?.asked("agent.changes").count == 2 }
        try line?.answer("agent.changes", #""result":{"changes":null}"#)
        try await eventually("both are known") { api.serverWork != nil && web.serverWork != nil }
        XCTAssertEqual(api.serverWorkText(), "+4 −1 · 1 file · 1 uncommitted · 2 unpushed")
        XCTAssertEqual(web.serverWorkText(), "no Git repository")
        let row = try XCTUnwrap(store.standupRows().first { $0.label == "api" })
        XCTAssertEqual(row.diff, DiffStat(added: 4, removed: 1, files: 1))
        XCTAssertEqual(row.uncommitted, 1)
    }

    func testTwoThatChangedTheSameFileSayIt() async throws {
        func record(_ id: String, _ label: String) -> String {
            agent(id, label).replacingOccurrences(of: #""cwd":"/home/user/work/atlas""#, with: #""cwd":"/home/user/work/atlas/\#(label)""#)
        }
        let (store, _) = try await scene(record(Self.api, "api") + "," + record(Self.web, "web"))
        for label in ["one", "two"] {
            let count = line?.asked("agent.changes").count ?? 0
            if count == 0 || label == "two" { try await eventually("it asks") { (self.line?.asked("agent.changes").count ?? 0) > (label == "one" ? 0 : 1) } }
            try line?.answer("agent.changes", Self.changes.replacingOccurrences(of: #""folder":"/home/user/work/atlas""#, with: #""folder":"/home/user/work/atlas/\#(label)""#))
        }
        let api = try XCTUnwrap(store.brainSession(Self.api))
        try await eventually("both are marked") { api.overlapBadge?.title == "Conflicts with @web" }
        XCTAssertEqual(line?.asked("message.send").count, 0, "no words in the owner's name")
    }

    func testAnOldReportIsNotTheStateOfTheNewWork() async throws {
        let done = #","last_reply":"Fixed the login.","last_reply_at":10,"turn_began_at":6,"state_since":10"#
        let (store, _) = try await scene(agent(Self.api, "api", more: done))
        let api = try XCTUnwrap(store.brainSession(Self.api))
        XCTAssertEqual(api.summary, "Fixed the login.")
        XCTAssertEqual(api.statusWord, "Done")
        try change(agent(Self.api, "api", "working", more: #","last_reply":"Fixed the login.","last_reply_at":10,"turn_began_at":20,"state_since":20"#))
        XCTAssertNil(api.summary)
        XCTAssertEqual(api.brainFacts?.isReplyOld, true)
        try change(agent(Self.api, "api", "idle", more: #","last_reply":"Fixed the login.","last_reply_at":10,"turn_began_at":20,"state_since":25"#))
        XCTAssertNil(api.summary, "it was stopped before it said anything")
        try change(agent(Self.api, "api", "working", more: #","last_reply":"Built it.","last_reply_at":30,"turn_began_at":20,"waits_for":["npm run build"]"#))
        XCTAssertEqual(api.summary, "Built it.")
        XCTAssertEqual(api.statusWord, "Waiting")
        XCTAssertTrue(api.waitsForItsOwn)
    }

    func testToDosTestsAndLimitsAreShownAndUnknownStaysUnknown() async throws {
        let more = #","todos":[{"id":"1","text":"Read","done":true},{"id":"2","text":"Write","done":false}],"tests":{"passed":null,"summary":"ended","at":9},"model":"gpt-6","model_now":"gpt-6.3","usage":{"cost_usd":null,"tokens":12,"context_percent":40,"limits":[{"window":"5h","used_percent":93,"resets_at":99999999999}],"at":9}"#
        let (store, _) = try await scene(agent(Self.api, "api", more: more) + "," + agent(Self.web, "web"))
        let api = try XCTUnwrap(store.brainSession(Self.api)), web = try XCTUnwrap(store.brainSession(Self.web))
        XCTAssertEqual(api.tasks.done, 1)
        XCTAssertEqual(api.tasks.current, "Write")
        XCTAssertNotNil(api.testEvidence)
        XCTAssertNil(api.testEvidence?.passed)
        XCTAssertEqual(api.usage.modelID, "gpt-6.3")
        XCTAssertEqual(api.usage.contextPercent, 40)
        XCTAssertNil(api.usage.costUSD)
        XCTAssertEqual(api.brainFacts?.hidesCost, true)
        XCTAssertEqual(api.brainFacts?.tightLimit()?.window, "5h")
        XCTAssertEqual(web.tasks.total, 0)
        XCTAssertNil(web.testEvidence)
        XCTAssertNil(web.usage.contextPercent)
        XCTAssertEqual(web.brainFacts?.hidesCost, false, "nothing was said yet")
        try change(agent(Self.api, "api", "failed", more: #","last_error":"You've hit your limit","stop_kind":"limit","usage":{"limits":[{"window":"week","used_percent":100,"resets_at":99999999999}],"at":9}"#))
        guard case .failed(let why) = api.state else { return XCTFail("\(api.state)") }
        XCTAssertTrue(why.hasPrefix("Weekly limit reached · resets "), why)
    }

    // MARK: - Groups

    func testAGroupPausesAndSaysItsRealReason() async throws {
        func record(_ pause: String) -> String {
            #"{"id":"\#(Self.group)","name":"atlas","lead":null,"members":["\#(Self.api)"],\#(pause),"created_at":5}"#
        }
        let (store, _) = try await scene(agent(Self.api, "api"), groups: record(#""paused":false"#))
        var group: SessionGroup { store.groups[0] }
        XCTAssertNil(store.pauseTitle(group))
        store.setPaused(group, true)
        try await eventually("the service is asked") { self.line?.asked("group.pause").count == 1 }
        XCTAssertNil(store.pauseTitle(group), "until the service says so")
        event("group", record(#""paused":true,"paused_reason":"waiting for the review""#))
        XCTAssertEqual(store.pauseTitle(group), "Paused")
        XCTAssertEqual(store.pauseReason(group), "waiting for the review")
        XCTAssertEqual(store.pauseRefusal(group), "#atlas is paused: waiting for the review. Only the user lets it go on")
        event("group", record(#""paused":true,"paused_reason":null"#))
        XCTAssertNil(store.pauseReason(group))
        store.setPaused(group, false)
        try await eventually("it goes on") { self.line?.asked("group.unpause").count == 1 }
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        XCTAssertNotNil(store.pauseChangeRefusal(group))
    }

    func testAGroupCountsWhoWorksAndNotWhoHasAMessageWaiting() async throws {
        let record = #"{"id":"\#(Self.group)","name":"atlas","lead":null,"members":["\#(Self.api)","\#(Self.web)"],"paused":false,"created_at":5}"#
        let (store, _) = try await scene(agent(Self.api, "api", "working") + "," + agent(Self.web, "web"), groups: record)
        let group = try XCTUnwrap(store.groups.first)
        XCTAssertEqual(store.phase(of: group), .working(1))
        seq += 1
        line?.say(#"{"event":{"seq":\#(seq),"at":1,"type":"message.changed","data":{"id":"m1","number":1,"sender":{"kind":"client","label":"mac"},"target":"\#(Self.web)","target_label":"web","text":"hi","state":"queued","created_at":5}}}"#)
        XCTAssertEqual(store.phase(of: group), .working(1))
        try change(agent(Self.api, "api"))
        XCTAssertEqual(store.phase(of: group), .queued(1), "idle over an old message is no work")
        try change(agent(Self.api, "api", "working"))
        line?.tell(.ended(code: 255, errors: "Connection reset"))
        XCTAssertEqual(store.phase(of: group), .unheard(2), "what it last said may be over")
    }

    private func ring(_ members: [String], lead: String? = nil) -> String {
        let list = members.map { "\"\($0)\"" }.joined(separator: ","), leader = lead.map { "\"\($0)\"" } ?? "null"
        return #"{"id":"\#(Self.group)","name":"atlas","lead":\#(leader),"members":[\#(list)],"paused":false,"created_at":5}"#
    }

    private func labels(_ ids: [UUID], _ store: SessionStore) -> [String] { ids.compactMap { id in store.sessions.first { $0.id == id }?.label } }

    /// A click on it did nothing: everyone Naib starts was a helper without a tile.
    func testARingLedByNaibShowsItsMakersAndNotNaib() async throws {
        let byNaib = #","started_by":"\#(Self.naib)""#
        let (store, service) = try await scene([naibThere(), agent(Self.api, "api", "working", more: byNaib), agent(Self.web, "web", more: byNaib)].joined(separator: ","),
                                               groups: ring([Self.naib, Self.api, Self.web], lead: Self.naib), capabilities: Self.canRunNaib)
        defer { service.stop() }
        store.useNaibOnServer()
        XCTAssertNotNil(store.naib)
        let group = try XCTUnwrap(store.groups.first)
        XCTAssertEqual(store.members(of: group).map(\.label), ["api", "web"])
        XCTAssertEqual(store.everyone(in: group).map(\.label), ["api", "web"])
        XCTAssertEqual(store.sidebarGroups.decks.first?.members.map(\.label), ["api", "web"])
        XCTAssertTrue(store.isLedByNaib(group))
        let record = try XCTUnwrap(service.session.state.allGroups.first)
        XCTAssertTrue(BrainWords.group(record, agents: service.session.state.agents, news: nil).hasPrefix("2 makers"))
        XCTAssertFalse(store.sessions.contains { $0.spec.isSubagent })
        store.open(group)
        XCTAssertEqual(labels(store.visibleIDs, store), ["api", "web"])
        let api = try XCTUnwrap(store.find("@api"))
        XCTAssertFalse(store.canNest(api), "Naib has no row to nest it under")
        store.presentHelper(api, as: .subagent)
        XCTAssertFalse(api.spec.isSubagent)
        XCTAssertEqual(store.sayToGroup(group.id, "hi all"), [])
        // One post to the ring as the service has it, so Naib gets it too.
        try await eventually("the service posts it") {
            self.line?.asked("message.send").contains { ($0["params"] as? [String: Any])?["to"] as? String == "#atlas" } == true
        }
    }

    func testARingWithNobodyButNaibStaysAndSaysSo() async throws {
        let (store, service) = try await scene(naibThere(), groups: ring([Self.naib], lead: Self.naib), capabilities: Self.canRunNaib)
        defer { service.stop() }
        store.useNaibOnServer()
        let group = try XCTUnwrap(store.liveGroups.first, "the owner can still take it apart")
        store.lastError = nil
        store.open(group)
        XCTAssertTrue(store.lastError?.headline.contains("#atlas") == true)
        XCTAssertNil(store.openGroupID)
        store.lastError = nil
        store.toggleBeside(group.id)
        XCTAssertNotNil(store.lastError)
    }

    func testWhoJoinsAnOpenRingGetsATileAndTheSelectionStays() async throws {
        let helper = agent(Self.web, "web", "working", more: #","started_by":"\#(Self.api)""#)
        let (store, _) = try await scene(agent(Self.api, "api"), groups: ring([Self.api], lead: Self.api))
        store.open(try XCTUnwrap(store.groups.first))
        XCTAssertEqual(labels(store.visibleIDs, store), ["api"])
        var mounted: [String] = [], taken = 0
        store.onSurfaceChange = { mounted.append($0.label) }
        store.onArrangementChange = { taken += 1 }
        event("agent", helper)
        XCTAssertEqual(store.sessions.last?.spec.isSubagent, true, "outside a ring it stays under its lead")
        event("group", ring([Self.api, Self.web], lead: Self.api))
        XCTAssertEqual(labels(store.visibleIDs, store), ["api", "web"])
        XCTAssertEqual(mounted, ["web"])
        XCTAssertEqual(taken, 0, "the keyboard stays where it is")
        XCTAssertEqual(store.selected?.label, "api")
        XCTAssertEqual(store.sessions.last?.spec.delegatedBy?.label, "api")
        event("group", ring([Self.api], lead: Self.api))
        XCTAssertEqual(store.sessions.last?.spec.isSubagent, false, "out of the ring it keeps its terminal")
        XCTAssertEqual(labels(store.visibleIDs, store), ["api"])
    }

    func testAHelperTheOwnerNestedStaysNestedAndInItsRing() async throws {
        let helper = agent(Self.web, "web", more: #","started_by":"\#(Self.api)""#), both = ring([Self.api, Self.web], lead: Self.api)
        let (store, _) = try await scene(agent(Self.api, "api") + "," + helper, groups: both)
        let web = try XCTUnwrap(store.find("@web"))
        var group: SessionGroup { store.groups[0] }
        store.open(group)
        store.presentHelper(web, as: .subagent)
        event("agent", agent(Self.api, "api", "working"))
        store.open(group)
        XCTAssertTrue(web.spec.isSubagent)
        XCTAssertEqual(labels(store.visibleIDs, store), ["api"])
        XCTAssertEqual(store.everyone(in: group).map(\.label), ["api", "web"])
        XCTAssertEqual(line?.asked("group.remove").count, 0, "showing it another way takes nobody out")
        store.openTerminal(web)
        XCTAssertEqual(labels(store.visibleIDs, store), ["api", "web"])
        XCTAssertEqual(store.openGroupID, group.id)
    }

    func testGroupsAreTheServices() async throws {
        let record = #"{"id":"\#(Self.group)","name":"atlas","lead":null,"members":["\#(Self.api)","\#(Self.web)"],"paused":false,"created_at":5}"#
        let (store, _) = try await scene(agent(Self.api, "api") + "," + agent(Self.web, "web"), groups: record, own: [("old", .idle)])
        let group = try XCTUnwrap(store.groups.first)
        XCTAssertEqual(group.members, [Self.api, Self.web].compactMap(UUID.init(uuidString:)))
        XCTAssertEqual(store.sayToGroup(group.id, "hi all"), [])
        try await eventually("one message to all") { self.line?.asked("message.send").count == 1 }
        XCTAssertEqual((line?.asked("message.send").last?["params"] as? [String: Any])?["to"] as? String, "#atlas")
        // One that runs the old way can't hear them.
        let old = try XCTUnwrap(store.sessions.first { $0.label == "old" })
        store.add(old, to: group.id)
        XCTAssertEqual(store.groups.first?.members.count, 2)
        store.ungroup(group.id)
        try await eventually("the service takes it apart") { self.line?.asked("group.delete").count == 1 }
        XCTAssertEqual(store.groups.count, 1, "until the service says so")
    }
}
