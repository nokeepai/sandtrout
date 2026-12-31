import XCTest
@testable import Sandtrout

/// Turning the server service on and off, its token, and its connection. Nothing here leaves the Mac.
@MainActor
final class BrainServiceTests: XCTestCase {
    private final class FakeConnection: BrainConnection {
        var written: [String] = []
        var isClosed = false
        let tell: @MainActor (BrainLinkEvent) -> Void
        init(_ tell: @escaping @MainActor (BrainLinkEvent) -> Void) { self.tell = tell }
        func write(_ line: Data) { written.append(String(decoding: line, as: UTF8.self)) }
        func close() { isClosed = true }
        func say(_ lines: String...) { tell(.lines(lines.map { BrainLine(Data($0.utf8))! })) }
    }

    /// What was asked of the world, by whom doesn't matter.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _ran: [String] = [], _looks = 0, _naps: [Double] = []
        var reply = BoxCommandResult(exitCode: 0, stdout: "Token for mac. It is shown once:\n\(World.token)\n", stderr: "", timedOut: false)
        static let token = "test-window-token-0123456789"
        var ran: [String] { lock.withLock { _ran } }
        var looks: Int { lock.withLock { _looks } }
        var naps: [Double] { lock.withLock { _naps } }
        func look() { lock.withLock { _looks += 1 } }
        func run(_ command: String) -> BoxCommandResult { lock.withLock { _ran.append(command); return reply } }
        func nap(_ seconds: Double) { lock.withLock { _naps.append(seconds) } }
    }

    private var world = World()
    private var connections: [FakeConnection] = []
    private var defaults = UserDefaults.standard
    private let suite = "BrainServiceTests"

    override func setUp() async throws {
        world = World()
        connections = []
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Vault.use(MemorySecretStore())
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        Vault.use(MemorySecretStore())
    }

    private func service(_ outbox: BrainOutbox = BrainOutbox()) -> BrainService {
        let world = world
        return BrainService(doors: BrainService.Doors(
            hostID: { world.look(); return "vm-1" },
            run: { world.run($0) },
            dial: { [unowned self] tell in
                let connection = FakeConnection(tell)
                self.connections.append(connection)
                return connection
            },
            // Until cancelled: no test waits for a clock.
            sleep: { seconds in world.nap(seconds); try? await Task.sleep(for: .seconds(3600)) }), defaults: defaults, outbox: outbox)
    }

    private func hello(_ capabilities: String = #""agents""#) -> String {
        #"{"id":1,"result":{"protocol":1,"server_version":"0.1.0","capabilities":[\#(capabilities)],"epoch":"e1","head":0}}"#
    }

    private let request = #"{"id":"a1","kind":"permission","agent_label":"api","tool":"Bash","summary":"Bash: ls","detail":{"command":"ls"},"is_cut":false,"state":"pending","created_at":5}"#

    private func goLive(_ service: BrainService, capabilities: String = #""agents""#, approvals: String = "") async throws {
        let count = connections.count
        try await eventually("it dials") { self.connections.count > count || self.connections.last?.isClosed == false }
        connections.last?.say(hello(capabilities), #"{"id":2,"result":{"epoch":"e1","seq":1,"agents":[],"groups":[],"messages":[],"approvals":[\#(approvals)]}}"#,
                              #"{"id":3,"result":{"head":1}}"#)
        XCTAssertEqual(service.status, .connected(version: "0.1.0"))
    }

    func testWithTheSettingOffNothingIsStarted() async throws {
        XCTAssertTrue(service().isOn, "on until the owner turns it off")
        defaults.set(false, forKey: BrainService.settingKey)
        let service = service()
        XCTAssertFalse(service.isOn)
        service.startIfOn(notifier: AttentionNotifier())
        service.tryAgain()
        service.signInAgain()
        service.stop()
        XCTAssertFalse(service.send("hi", to: "@api"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.status, .off)
        XCTAssertEqual(world.looks, 0)
        XCTAssertEqual(world.ran, [])
        XCTAssertEqual(world.naps, [])
        XCTAssertTrue(connections.isEmpty)
    }

    func testAMessageWithoutAnAnswerOutlivesSandtrout() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let before = service(BrainOutbox(file: file))
        before.setOn(true)
        try await goLive(before)
        XCTAssertTrue(before.send("Look at this", to: "@api"))
        let sent = try XCTUnwrap(connections.last?.written.last)
        before.stop()
        // Sandtrout is opened again. The service gets the same request, and only once more.
        connections = []
        let after = service(BrainOutbox(file: file))
        var lost: [String] = []
        after.onLostMessage = { text, _, _ in lost.append(text) }
        after.startIfOn(notifier: AttentionNotifier())
        try await goLive(after)
        let again = try XCTUnwrap(connections.last?.written.last)
        func request(_ line: String) throws -> String {
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return try XCTUnwrap((json?["params"] as? [String: Any])?["request_id"] as? String)
        }
        XCTAssertEqual(try request(again), try request(sent))
        XCTAssertTrue(again.contains("Look at this"))
        connections.last?.say(#"{"id":4,"result":{"message":{"id":"m1"}}}"#)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing waits any more")
        XCTAssertEqual(lost, [])
        after.stop()
    }

    /// This window is known to the service, as after the first launch.
    private func signIn() async throws {
        let first = service()
        first.startIfOn(notifier: AttentionNotifier())
        try await goLive(first)
        first.stop()
        connections = []
    }

    private func requestIDs(_ words: String) throws -> [String] {
        try connections.flatMap(\.written).filter { $0.contains(words) }.map { line in
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return try XCTUnwrap((json?["params"] as? [String: Any])?["request_id"] as? String)
        }
    }

    func testTryAgainRepeatsWhatHasNoAnswerAndTheAskerGetsTheRealOne() async throws {
        let service = service()
        service.setOn(true)
        try await goLive(service)
        let message = Task { await service.ask(.messageAgent("a1", text: "look at this", now: false, writer: nil)) }
        let start = Task { await service.ask(.start(BrainStart(kind: "claude", label: "web", cwd: "/srv", task: nil))) }
        while connections[0].written.count < 5 { await Task.yield() }
        connections[0].tell(.ended(code: 255, errors: "Connection reset by peer"))
        service.tryAgain()
        XCTAssertEqual(service.status, .connecting)
        try await eventually("it dials again") { self.connections.count == 2 }
        // The same memory: it goes on from the number it had.
        connections[1].say(hello(), #"{"id":2,"result":{"head":1}}"#)
        for words in ["look at this", "agent.start"] {
            let ids = try requestIDs(words)
            XCTAssertEqual(ids.count, 2, words)
            XCTAssertEqual(Set(ids).count, 1, "the service must know it as the same")
        }
        for line in connections[1].written.dropFirst(2) {
            let id = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["id"] as? Int)
            connections[1].say(line.contains("agent.start") ? #"{"id":\#(id),"result":{"agent":{"id":"a2"}}}"# : #"{"id":\#(id),"result":{"message":{"id":"m1"}}}"#)
        }
        let answers = (await message.value, await start.value)
        XCTAssertEqual(answers.0, .sent("m1"))
        XCTAssertEqual(answers.1, .started("a2"))
        service.stop()
    }

    func testAfterTheSettingWentOffAMessageOfUnknownFateIsNotSentAgain() async throws {
        let service = service()
        service.setOn(true)
        try await goLive(service)
        let message = Task { await service.ask(.messageAgent("a1", text: "look at this", now: false, writer: nil)) }
        while connections[0].written.count < 4 { await Task.yield() }
        service.setOn(false)
        let answer = await message.value
        XCTAssertEqual(answer, .unknown)
        service.setOn(true)
        try await goLive(service)
        XCTAssertEqual(try requestIDs("look at this").count, 1, "the owner was told and may write it again")
        service.stop()
    }

    func testANewWindowSaysWhatMayNotHaveArrivedAndSendsNothingAgain() async throws {
        var outbox = BrainOutbox()
        outbox.add(try XCTUnwrap(BrainOutbox.Entry(BrainCommand(.message(to: "@api", text: "old words")), epoch: "e1")))
        let service = service(outbox)
        var lost: [String] = []
        service.onLostMessage = { text, _, mayHaveArrived in if mayHaveArrived { lost.append(text) } }
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service)
        XCTAssertEqual(lost, ["old words"])
        XCTAssertEqual(try requestIDs("old words"), [])
        service.stop()
    }

    func testAnAnswerThatComesAfterSandtroutWasOpenedAgainIsSaidWithItsText() async throws {
        try await signIn()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var outbox = BrainOutbox(file: file)
        outbox.add(try XCTUnwrap(BrainOutbox.Entry(BrainCommand(.message(to: "@api", text: "is it done?")), epoch: "e1")))
        outbox.add(try XCTUnwrap(BrainOutbox.Entry(BrainCommand(.messageAgent("a1", text: "look at this", now: false, writer: nil)), epoch: "e1")))
        let service = service(BrainOutbox(file: file))
        var lost: [String] = []
        service.onLostMessage = { text, _, _ in lost.append(text) }
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service)
        connections.last?.say(#"{"id":4,"error":{"code":"not_found","message":"no such agent"}}"#, #"{"id":5,"error":{"code":"not_found","message":"no such agent"}}"#)
        XCTAssertEqual(lost.sorted(), ["is it done?", "look at this"])
        service.stop()
    }

    func testTheServersLoadIsAskedAsTheOwnersClick() async throws {
        let service = service()
        service.setOn(true)
        try await goLive(service, capabilities: #""agents","actions""#)
        let asked = Task { try await service.serverLoad() }
        while connections.last?.written.count == 3 { await Task.yield() }
        let line = try XCTUnwrap(connections.last?.written.last)
        XCTAssertTrue(line.contains("action.run") && line.contains("server.load"), line)
        connections.last?.say(#"{"id":4,"result":{"text":"fine","load":{"cores":8}}}"#)
        let load = try await asked.value
        XCTAssertEqual(load["cores"], .int(8))
        service.stop()
    }

    private func action(_ name: String, state: String, fields: String, more: String = "") -> String {
        #"{"id":"a7","kind":"action","agent":"x1","agent_label":"api","tool":"\#(name)","action":"\#(name)","summary":"Really?","detail":\#(fields),"fields":\#(fields),"is_cut":false,"state":"\#(state)","created_at":5\#(more)}"#
    }

    func testTheMacDoesARequestOnceAndSaysHowItWent() async throws {
        let service = service()
        var done: [String] = []
        let mac = MacActions(service) { _, action in done.append(action.fields["value"]?.text ?? ""); return .init(worked: true, text: "was off, is on") }
        service.onChange = { mac.serviceChanged() }
        service.setOn(true)
        try await goLive(service, capabilities: #""agents","actions""#,
                         approvals: action("settings.change", state: "allowed", fields: #"{"key":"a","value":"on"}"#, more: #","runs_on":"mac","outcome":null"#))
        try await eventually("it is taken") { self.connections[0].written.contains { $0.contains("mac.take") } }
        XCTAssertEqual(done, [], "not before the service gave it to this window")
        // The owner said yes to other terms, and that news came after the yes.
        let agreed = action("settings.change", state: "allowed", fields: #"{"key":"a","value":"off"}"#, more: #","runs_on":"mac","outcome":"running""#)
        connections[0].say(#"{"id":4,"result":{"approval":\#(agreed)}}"#)
        try await eventually("it is finished") { self.connections[0].written.contains { $0.contains("mac.finish") && $0.contains("is on") } }
        mac.serviceChanged()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(done, ["off"])
        service.stop()
    }

    func testARequestAnotherWindowTookIsLeftAlone() async throws {
        let service = service()
        var done = 0
        let mac = MacActions(service) { _, _ in done += 1; return .init(worked: true, text: "") }
        service.onChange = { mac.serviceChanged() }
        service.setOn(true)
        try await goLive(service, capabilities: #""agents","actions""#,
                         approvals: action("notify_user", state: "allowed", fields: #"{"text":"hi"}"#, more: #","runs_on":"mac","outcome":null"#))
        try await eventually("it asks") { self.connections[0].written.contains { $0.contains("mac.take") } }
        connections[0].say(#"{"id":4,"error":{"code":"too_late","message":"that request isn't waiting for a window"}}"#)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(done, 0)
        service.stop()
    }

    private func event(_ seq: Int, _ approval: String) -> String {
        #"{"event":{"seq":\#(seq),"at":5,"type":"approval.changed","data":\#(approval)}}"#
    }

    func testTheOwnerLearnsThatAYesDidntWork() async throws {
        let fields = #"{"name":"nightly"}"#
        for (state, more, words) in [("allowed", #","outcome":"failed","outcome_text":"the scheduler is away""#, "it didn't work: Really? the scheduler is away"),
                                     ("allowed", #","outcome":"uncertain""#, "Not sure this worked"), ("withdrawn", "", "it had changed meanwhile")] {
            connections = []
            // As after a restart of Sandtrout. Only the owner's own press adds one, and no test can make that.
            defaults.set(["e1/a7", "e0/a7"], forKey: BrainService.yesesKey)
            let service = service()
            service.setOn(true)
            try await goLive(service, capabilities: #""agents","actions""#, approvals: action("schedule.resume", state: "pending", fields: fields))
            XCTAssertEqual(service.yeses, ["e1/a7"], "another memory's request may have the same id")
            connections[0].say(event(2, action("schedule.resume", state: "allowed", fields: fields, more: #","outcome":"running""#)))
            XCTAssertEqual(service.troubles(of: "x1").count, 0, "it still runs")
            connections[0].say(event(3, action("schedule.resume", state: state, fields: fields, more: more)))
            let trouble = try XCTUnwrap(service.troubles(of: "x1").first, state + more)
            XCTAssertTrue(BrainWords.trouble(trouble)?.contains(words) == true, BrainWords.trouble(trouble) ?? "")
            XCTAssertTrue(service.troubles(of: "x2").isEmpty)
            service.dismiss(trouble)
            XCTAssertTrue(service.troubles().isEmpty)
            service.stop()
        }
    }

    func testAYesThatWorkedLeavesNothingBehind() async throws {
        defaults.set(["e1/a7"], forKey: BrainService.yesesKey)
        let service = service()
        service.setOn(true)
        try await goLive(service, capabilities: #""agents","actions""#, approvals: action("page.pin", state: "pending", fields: #"{"page":"p"}"#))
        XCTAssertEqual(service.yeses, ["e1/a7"])
        connections[0].say(event(2, action("page.pin", state: "allowed", fields: #"{"page":"p"}"#, more: #","outcome":"done""#)))
        XCTAssertEqual(service.yeses, [])
        service.stop()
    }

    func testNoticesThatWaitedBecomeOneBanner() async {
        let notices = JoinedNotices()
        var shown: [String] = []
        let post: @MainActor (String) -> MacActions.Result = { shown.append($0); return .init(worked: true, text: "shown") }
        // One after the other, as the service's lines come: calls that begin together have no order.
        let asked = [("one", "x1"), ("two", "x1"), ("three", "x2")].map { text, agent in
            Task { @MainActor in await notices.add(text, of: agent, wait: 0, post: post) }
        }
        var results: [MacActions.Result] = []
        for task in asked { results.append(await task.value) }
        XCTAssertEqual(results.map(\.worked), [true, true, true])
        XCTAssertEqual(shown.sorted(), ["one · two", "three"])
    }

    func testOnlyAPermissionHoldsTheAgent() throws {
        for (kind, holds) in [("permission", true), ("group", false), ("action", false)] {
            let json = #"{"id":"a","kind":"\#(kind)","agent":"x1","state":"pending","created_at":5}"#
            XCTAssertEqual(try XCTUnwrap(BrainApproval(JSONDecoder().decode(BrainJSON.self, from: Data(json.utf8)))).holdsAgent, holds, kind)
        }
    }

    func testARequestWithoutItsActionCanOnlyBeRefused() throws {
        let nameless = #"{"id":"a7","kind":"action","agent":"x1","agent_label":"api","tool":"settings.change","summary":"Really?","detail":{"key":"a"},"fields":{"key":"a"},"is_cut":false,"state":"pending","created_at":5}"#
        let approval = try XCTUnwrap(BrainApproval(JSONDecoder().decode(BrainJSON.self, from: Data(nameless.utf8))))
        XCTAssertEqual(approval.choices, [.deny])
    }

    func testTheVersionIsKeptButNotShown() throws {
        let fields = #"{"name":"Check","version":"b250e2378615","stop_after":7}"#
        let approval = try XCTUnwrap(BrainApproval(JSONDecoder().decode(BrainJSON.self, from: Data(action("schedule.change", state: "pending", fields: fields).utf8))))
        let asked = try XCTUnwrap(approval.action)
        XCTAssertEqual(asked.terms.keys.sorted(), ["name", "stop_after"])
        XCTAssertEqual(asked.changed([["stop_after"]: "9"])?["version"], .string("b250e2378615"), "the service checks it")
    }

    func testTermsOfTheOwnersOwnGoWithTheYes() throws {
        let fields = #"{"name":"Check","brief":"look","when":{"at":"09:00","days":["mon"],"zone":"Europe/Berlin"},"stop_after":10,"reason":"to be sure"}"#
        let approval = try XCTUnwrap(BrainApproval(JSONDecoder().decode(BrainJSON.self, from: Data(action("schedule.ask", state: "pending", fields: fields).utf8))))
        XCTAssertEqual(approval.choices, [.allow, .deny])
        let asked = try XCTUnwrap(approval.action)
        XCTAssertEqual(asked.reason, "to be sure")
        XCTAssertNil(asked.terms["reason"])
        XCTAssertEqual(asked.changeable, [["name"], ["brief"], ["when", "at"], ["stop_after"]])
        let changed = try XCTUnwrap(asked.changed([["when", "at"]: "10:30", ["stop_after"]: "5"]))
        XCTAssertEqual(changed["when"]?["at"], .string("10:30"))
        XCTAssertEqual(changed["when"]?["days"], .array([.string("mon")]))
        XCTAssertEqual(changed["stop_after"], .int(5))
        XCTAssertNil(asked.changed([["stop_after"]: "soon"]))
        let command = BrainCommand(.answer(approval: approval.id, .allow, terms: BrainTerms(changed: changed)))
        XCTAssertEqual(command.params["fields"], .object(changed))
    }

    func testActionsThatAreOffAreSaidWithHowToTurnThemOn() async throws {
        let service = service()
        service.setOn(true)
        try await goLive(service)
        do {
            _ = try await service.serverLoad()
            XCTFail("nothing should be asked")
        } catch { XCTAssertTrue(error.localizedDescription.contains("\"actions\": true"), error.localizedDescription) }
        XCTAssertEqual(connections.last?.written.count, 3)
        service.stop()
    }

    func testTheSettingsAreToldOnceAndAgainWhenTheyChange() async throws {
        let service = service()
        var settings: [BrainJSON] = [.object(["key": .string("a"), "value": .string("on")])]
        let reporter = SettingsReporter(service, settings: { settings })
        service.setOn(true)
        try await goLive(service, capabilities: #""agents","actions""#)
        func reports() -> Int { connections.last?.written.filter { $0.contains("settings.report") }.count ?? 0 }
        reporter.serviceChanged()
        while reports() < 1 { await Task.yield() }
        reporter.serviceChanged()
        connections.last?.say(#"{"id":4,"result":{"settings":1}}"#)
        for _ in 0..<50 { await Task.yield() }
        reporter.serviceChanged()
        reporter.settingsChanged()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(reports(), 1, "the same is not told twice")
        settings = []
        reporter.settingsChanged()
        while reports() < 2 { await Task.yield() }
        service.stop()
    }

    func testAMessageForAMemoryThatIsGoneIsSaidAndNotSent() async throws {
        try await signIn()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var outbox = BrainOutbox(file: file)
        outbox.add(try XCTUnwrap(BrainOutbox.Entry(BrainCommand(.message(to: "@api", text: "old words")), epoch: "another")))
        let service = service(BrainOutbox(file: file))
        var lost: [String] = []
        service.onLostMessage = { text, _, _ in lost.append(text) }
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service)
        XCTAssertEqual(lost, ["old words"])
        XCTAssertEqual(connections.last?.written.filter { $0.contains("old words") }, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        service.stop()
    }

    func testTheTokenIsAddedOnceAndTravelsOnlyInTheFirstLine() async throws {
        let service = service()
        service.setOn(true)
        try await goLive(service)
        XCTAssertEqual(world.ran, [BrainInstall.addWindow])
        XCTAssertEqual(Vault.read(BrainInstall.keychainService(host: "vm-1")), World.token)
        XCTAssertEqual(connections[0].written.map { $0.contains(World.token) }, [true, false, false])
        service.setOn(false)
        XCTAssertTrue(connections[0].isClosed)
        XCTAssertEqual(service.status, .off)
        XCTAssertNil(service.session.state.epoch)
        service.setOn(true)
        try await goLive(service)
        XCTAssertEqual(world.ran.count, 1, "the one in the Keychain is used")
        service.stop()
    }

    func testAnErrorTextNeverHoldsTheToken() async throws {
        let service = service()
        service.setOn(true)
        try await eventually("it dials") { !self.connections.isEmpty }
        connections[0].say(#"{"id":null,"error":{"code":"internal","message":"bad token \#(World.token)"}}"#)
        guard case .lost(let why, _) = service.status else { return XCTFail("\(service.status)") }
        XCTAssertFalse(why.contains(World.token))
        service.stop()
    }

    func testAServerWithoutTheServiceIsSaidInPlainWords() async throws {
        world.reply = BoxCommandResult(exitCode: BrainInstall.missingCode, stdout: "", stderr: "", timedOut: false)
        let service = service()
        service.setOn(true)
        try await eventually("it says so") { service.status == .notInstalled }
        XCTAssertTrue(connections.isEmpty)
        XCTAssertFalse(Vault.has(BrainInstall.keychainService(host: "vm-1")))
        service.stop()
    }

    func testATokenTheKeychainWontKeepIsTakenBack() async throws {
        let store = MemorySecretStore()
        store.failNext(SecretStoreError("The Keychain is locked"))
        Vault.use(store)
        let service = service()
        service.setOn(true)
        try await eventually("it says so") { service.status == .refused(why: "The Keychain is locked", needsNewToken: false) }
        XCTAssertEqual(world.ran, [BrainInstall.addWindow, BrainInstall.removeWindow])
        service.stop()
    }

    func testALostLinkSaysWhyAndEachRequestIsToldOnce() async throws {
        let service = service()
        var told: [String] = [], settled: [String] = []
        service.onRequests = { told += $0.map(\.id) }
        service.onSettled = { ids, _ in settled += ids }
        service.setOn(true)
        try await goLive(service, approvals: request)
        connections[0].tell(.ended(code: 255, errors: "Connection reset by peer"))
        guard case .lost("the connection was cut", _?) = service.status else { return XCTFail("\(service.status)") }
        XCTAssertEqual(service.session.openApprovals.count, 1, "what was known stays on screen")
        XCTAssertFalse(service.send("hi", to: "@api"))
        try await eventually("it waits a second before it dials again") { self.world.naps.contains(1) }
        service.tryAgain()
        try await goLive(service, approvals: request)
        XCTAssertEqual(told, ["a1"])
        connections.last?.say(#"{"event":{"seq":2,"at":1,"type":"approval.changed","data":\#(request.replacingOccurrences(of: "pending", with: "denied"))}}"#)
        XCTAssertEqual(settled, ["a1"])
        service.stop()
    }

    func testARemovedWindowIsNotDialedAgainByItself() async throws {
        let service = service()
        service.setOn(true)
        try await eventually("it dials") { !self.connections.isEmpty }
        connections[0].say(#"{"id":null,"error":{"code":"unauthorized","message":"this window's token isn't valid"}}"#)
        guard case .refused(_, needsNewToken: true) = service.status else { return XCTFail("\(service.status)") }
        XCTAssertEqual(world.naps, [45], "only the wait for the greeting, no redial")
        service.signInAgain()
        try await goLive(service)
        XCTAssertEqual(world.ran.count, 2)
        service.stop()
    }

    func testTurningTheServiceOnNeverMovesNaib() async throws {
        let service = service()
        service.setOn(true)
        try await goLive(service)
        XCTAssertFalse(service.canMoveNaib)
        service.setOn(false)
        service.setOn(true)
        try await goLive(service, capabilities: #""agents","organizer""#)
        XCTAssertTrue(service.canMoveNaib)
        XCTAssertEqual(service.naibPlace, .mac, "that is a step of its own")
        service.stop()
    }

    // MARK: - Asked once

    func testAQuestionIsAnsweredOnceAndOneCutOffIsNotRepeated() async throws {
        let service = service()
        let early = await service.read(.work)
        XCTAssertEqual(early, .unreachable, "nothing to ask yet")
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service)
        async let work = service.read(.work)
        try await eventually("it asks") { self.connections.last?.written.last?.contains("agent.work") == true }
        XCTAssertEqual(connections.last?.written.last?.contains("request_id"), false)
        connections.last?.say(#"{"id":4,"result":{"work":{}}}"#)
        let answer = await work
        XCTAssertEqual(answer, .gave(.object(["work": .object([:])])))

        async let refused = service.read(.changes(agent: "a9", uncommittedOnly: true, patch: false, paths: []))
        try await eventually("it asks") { self.connections.last?.written.last?.contains("agent.changes") == true }
        connections.last?.say(#"{"id":5,"error":{"code":"not_found","message":"no maker a9"}}"#)
        let no = await refused
        XCTAssertEqual(no, .refused("no maker a9"))

        async let cut = service.read(.groupHistory("g1", limit: 5_000))
        try await eventually("it asks") { self.connections.last?.written.last?.contains("group.history") == true }
        XCTAssertEqual(connections.last?.written.last?.contains("1000"), true, "the most it gives")
        connections.last?.tell(.ended(code: 255, errors: "Connection reset"))
        let gone = await cut
        XCTAssertEqual(gone, .unreachable)
        service.stop()
    }

    func testAnInterruptIsNeverSentOnASecondConnection() async throws {
        let service = service()
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service)
        async let interrupted = service.ask(.interrupt(agent: "a1", hard: false))
        try await eventually("it goes out") { self.connections.last?.written.last?.contains("agent.interrupt") == true }
        async let renamed = service.ask(.rename(agent: "a1", to: "b"))
        try await eventually("so does the other") { self.connections.last?.written.last?.contains("agent.rename") == true }
        connections.last?.tell(.ended(code: 255, errors: "Connection reset"))
        let first = await interrupted
        XCTAssertEqual(first, .unknown, "whoever asked hears that nobody knows")
        service.tryAgain()
        try await eventually("it dials again") { self.connections.count == 2 }
        try await goLive(service)
        let line = try XCTUnwrap(connections.last)
        try await eventually("the rename goes again") { line.written.contains { $0.contains("agent.rename") } }
        XCTAssertFalse(line.written.contains { $0.contains("agent.interrupt") }, "it would stop a later turn")
        line.say(#"{"id":4,"result":{}}"#)
        let second = await renamed
        XCTAssertEqual(second, .done)
        service.stop()
    }

    func testAnAgentsRecordTellsUnknownFromNothing() throws {
        func agent(_ more: String) throws -> BrainAgent {
            let text = #"{"id":"a1","label":"api","kind":"claude",\#(more.contains(#""state""#) ? "" : #""state":"working","#)"cwd":"/w","created_at":5,"last_reply":"old words"\#(more)}"#
            return try XCTUnwrap(BrainAgent(try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8))))
        }
        let silent = try agent(#","todos":null,"tests":null,"waits_for":null,"usage":{"limits":null}"#)
        XCTAssertNil(silent.todos)
        XCTAssertNil(silent.tests)
        XCTAssertNil(silent.usage?.limits)
        XCTAssertFalse(silent.isReplyOld, "nobody said when")
        let busy = try agent(#","todos":[],"last_reply_at":10,"turn_began_at":20,"tests":{"passed":null,"summary":"ended","at":9},"usage":{"limits":[{"window":"5h","used_percent":91.5,"resets_at":99}]}"#)
        XCTAssertEqual(busy.todos, [])
        XCTAssertEqual(busy.tests?.summary, "ended")
        XCTAssertNil(busy.tests?.passed)
        XCTAssertEqual(busy.usage?.limits?.first?.usedPercent, 91.5)
        XCTAssertTrue(busy.isReplyOld)
        for state in ["idle", "failed", "working"] {
            let stopped = try agent(#","state":"\#(state)","last_reply_at":10,"turn_began_at":20,"result":{"status":"done","summary":"Did it","at":10}"#)
            XCTAssertTrue(stopped.isReplyOld, "it was stopped or failed before it said anything")
            XCTAssertTrue(stopped.isResultOld)
        }
        let over = try agent(#","last_reply_at":30,"turn_began_at":20,"waits_for":["npm run build"],"result":{"status":"done","summary":"Did it","at":25}"#)
        XCTAssertFalse(over.isReplyOld)
        XCTAssertFalse(over.isResultOld)
    }

    func testBoardsComeWithTheSnapshotAndItsEvents() throws {
        func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }
        func note(_ id: String, _ number: Int) -> String { #"{"id":"\#(id)","board":"group:g1","number":\#(number),"kind":"decision","author":"api","author_id":"a1","text":"Use Postgres","at":5}"# }
        var state = try XCTUnwrap(BrainState(snapshot: try json(#"{"epoch":"e","seq":1,"notes":[\#(note("n2", 2))],"claims":[{"id":"c1","project":"/w","path":"src/**","agent":"a1","label":"api","at":5,"until":50}]}"#)))
        _ = state.apply(BrainEvent(seq: 2, type: "note.changed", data: try json(note("n1", 1))))
        XCTAssertEqual(state.notes(on: .group("g1")).map(\.id), ["n1", "n2"])
        XCTAssertEqual(state.notes(on: .project("/w")), [])
        XCTAssertEqual(state.claims(of: ["a1"]).map(\.path), ["src/**"])
        _ = state.apply(BrainEvent(seq: 3, type: "claim.removed", data: try json(#"{"id":"c1"}"#)))
        XCTAssertEqual(state.claims(of: ["a1"]), [])
    }

    // MARK: - The agents' browser

    private func event(_ seq: Int, _ id: UUID, _ state: String) -> String {
        #"{"event":{"seq":\#(seq),"at":1.5,"type":"agent.changed","data":{"id":"\#(id.uuidString.lowercased())","label":"api","kind":"claude","state":"\#(state)","state_since":5,"cwd":"/w","tmux":"brain-1","created_at":5}}}"#
    }

    private func offers() throws -> [[String: Any]] {
        try connections.last.map(\.written)?.filter { $0.contains("browser.offer") }.map { line in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return try XCTUnwrap(json["params"] as? [String: Any])
        } ?? []
    }

    func testTheServiceHearsWhoMayUseTheBrowserOnEveryConnectionAndWhenAnAgentComesOrGoes() async throws {
        let service = service()
        var isOn = true, admitted: Set<UUID> = []
        let offer = BrowserOffer(service, doors: .init(isOn: { isOn }, admit: { admitted = $0 }, token: { "pass-" + $0.uuidString },
                                                       about: { ["tools": .array([]), "instructions": .string("how")] }))
        service.onChange = { offer.serviceChanged() }
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service, capabilities: #""agents","browser""#)
        XCTAssertEqual(try offers().count, 0, "no way here yet")
        connections.last?.tell(.tunnel(39_179))
        XCTAssertEqual(try offers().count, 1)
        XCTAssertEqual(try offers().last?["port"] as? Int, 39_179)
        XCTAssertEqual(try offers().last?["instructions"] as? String, "how")
        XCTAssertNil(try offers().last?["request_id"], "it is no command: nothing keeps it")

        let api = UUID()
        connections.last?.say(event(2, api, "working"))
        let pass = try XCTUnwrap((try offers().last?["agents"] as? [[String: Any]])?.first as? [String: String])
        XCTAssertEqual(pass, ["agent": api.uuidString.lowercased(), "session": api.uuidString, "token": "pass-" + api.uuidString])
        XCTAssertEqual(admitted, [api])
        connections.last?.say(event(3, api, "idle"))
        XCTAssertEqual(try offers().count, 2, "nothing about it changed")

        isOn = false
        offer.serviceChanged()
        XCTAssertEqual(try offers().last?["state"] as? String, "off")
        XCTAssertEqual(admitted, [])
        isOn = true
        offer.serviceChanged()
        XCTAssertEqual(admitted, [api])
        connections.last?.say(event(4, api, "exited"))
        XCTAssertEqual(admitted, [])
        XCTAssertEqual((try offers().last?["agents"] as? [Any])?.count, 0)

        // Another connection has another tunnel, and the service has forgotten the last one.
        service.tryAgain()
        XCTAssertNil(service.tunnelPort)
        service.stop()
    }

    func testAServiceWithoutTheBrowserHearsNothingOfIt() async throws {
        let service = service()
        let offer = BrowserOffer(service, doors: .init(isOn: { true }, admit: { _ in XCTFail("nobody") }, token: { _ in "" }, about: { [:] }))
        service.onChange = { offer.serviceChanged() }
        service.startIfOn(notifier: AttentionNotifier())
        try await goLive(service)
        connections.last?.tell(.tunnel(39_179))
        XCTAssertEqual(try offers().count, 0)
        service.stop()
    }

    func testWhatSSHSaysOfTheTunnelIsReadAndIsNoError() {
        let said = "Allocated port 39179 for remote forward to 127.0.0.1:4000\r\n"
        XCTAssertEqual(BrainInstall.tunnelPort(in: said), 39_179)
        XCTAssertEqual(BrainInstall.withoutTunnel(said), "")
        XCTAssertNil(BrainInstall.tunnelPort(in: "Allocated port 0 for remote forward"))
        let refused = "Warning: remote port forwarding failed for listen port 0\nConnection closed by remote host"
        XCTAssertNil(BrainInstall.tunnelPort(in: refused))
        XCTAssertEqual(BrainInstall.withoutTunnel(refused), "Connection closed by remote host")
    }

    func testABannerAboutARequestHasNoAnswerButtons() throws {
        let notifier = AttentionNotifier()
        let approval = try XCTUnwrap(BrainApproval(JSONDecoder().decode(BrainJSON.self, from: Data(request.utf8))))
        notifier.postServerRequests([approval])
        let posted = try XCTUnwrap((notifier.sink as? RecordingNotificationSink)?.requests)
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted.first?.content.categoryIdentifier, "")
        XCTAssertNil(posted.first?.content.userInfo["session"])
    }
}
