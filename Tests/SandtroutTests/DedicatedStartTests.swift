import XCTest
@testable import Sandtrout

/// Starts on the user's own server, as the app ships: nothing is billed, and still nobody but the
/// user puts a project there or lets a task have helpers there.
@MainActor
final class DedicatedStartTests: XCTestCase {
    nonisolated(unsafe) private var home: URL!
    nonisolated(unsafe) private var oldHome: String?
    nonisolated(unsafe) private var savedRoots: Any?
    nonisolated(unsafe) private var hadKey: (@Sendable () -> Bool)!
    nonisolated(unsafe) private var registered: [UUID] = []

    nonisolated private static func hostLine(_ byte: UInt8 = 7) -> String {
        let key = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Data(repeating: byte, count: 32)
        return "127.0.0.1:2201 ssh-ed25519 " + key.base64EncodedString()
    }

    override func setUp() {
        super.setUp()
        TestSecret.install()
        home = FileManager.default.temporaryDirectory.appendingPathComponent("dedicated-\(UUID().uuidString.prefix(8))")
        oldHome = ProcessInfo.processInfo.environment["HT_HOME"]
        setenv("HT_HOME", home.path, 1)
        try? FileManager.default.createDirectory(at: CloudSessions.directory, withIntermediateDirectories: true)
        try? Data((Self.hostLine() + "\n").utf8).write(to: CloudSessions.directory.appendingPathComponent("host.pub"))
        savedRoots = UserDefaults.standard.object(forKey: CloudSettings.projectsKey)
        UserDefaults.standard.set([home.path], forKey: CloudSettings.projectsKey)
        hadKey = CloudStart.hasKey
        // Which place on the server is ProjectBoxesTests' part.
        SessionStore.boxPlacing = OneBoxPlacing()
    }

    override func tearDown() {
        registered.forEach(CloudRegistry.remove)
        registered = []
        CloudStart.hasKey = hadKey
        SessionStore.boxPlacing = ProjectBoxPlacing()
        if let oldHome { setenv("HT_HOME", oldHome, 1) } else { unsetenv("HT_HOME") }
        try? FileManager.default.removeItem(at: home)
        UserDefaults.standard.set(savedRoots, forKey: CloudSettings.projectsKey)
        super.tearDown()
    }

    private var project: String { CloudProject(root: home.path, name: home.lastPathComponent).key }

    /// What `BoxManager` saves once a start with a yes has reached the server.
    private func putOnServer(host byte: UInt8 = 7) throws {
        let record = BoxRecord(boxID: try DedicatedHost(Self.hostLine(byte)).id, bootstrapVersion: nil)
        try JSONEncoder().encode([project: record]).write(to: CloudSessions.directory.appendingPathComponent(CloudFile.boxes))
    }

    private func agent(_ label: String, onServer: Bool = false, naib: Bool = false) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: home.path)
        spec.cloud = onServer ? true : nil
        if naib { spec.naib = true }
        let session = TerminalSession(spec: spec, resume: false)
        if onServer { CloudRegistry.add(session.id, project: project); registered.append(session.id) }
        session.apply(.processStarted, source: "test", force: .idle)
        return session
    }

    private func store(_ sessions: [TerminalSession]) -> SessionStore {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        sessions.forEach { $0.store = store }
        return store
    }

    private func helper(_ store: SessionStore, _ parent: TerminalSession, _ number: Int = 1, helpers: Int? = nil,
                        whereTo: HelperPlace? = nil) async -> Result<StartPermit, DelegationError> {
        await withCheckedContinuation { done in
            let start = HelperStart(parent: parent, title: "@\(parent.label) wants to start a Claude Code maker", place: "~/atlas", task: "part \(number)",
                                    folder: home.path, key: "agent|\(number)", call: nil, whereTo: whereTo, helpers: helpers)
            store.askToStartHelper(start, reply: { response in
                if let error = response.error { done.resume(returning: .failure(DelegationError(error))) }
            }, start: { permit, respond in
                done.resume(returning: .success(permit))
                respond(.success())
            })
        }
    }

    private func agentAsks(_ store: SessionStore) async -> Result<StartPermit, DelegationError> {
        await withCheckedContinuation { done in
            store.askToStartAgent("@api wants to start a maker", place: "~/atlas", task: "fix it", folder: home.path, key: "agent|api", call: nil,
                                  reply: { if let error = $0.error { done.resume(returning: .failure(DelegationError(error))) } },
                                  start: { permit, respond in
                done.resume(returning: .success(permit))
                respond(.success())
            })
        }
    }

    private func naibAsks(_ store: SessionStore, helpers: Int? = nil, approved: Bool = false) async -> Result<StartPermit, DelegationError> {
        var request = ControlRequest(cmd: .new)
        request.helpers = helpers
        request.userApproved = approved
        let sent = request
        return await withCheckedContinuation { done in
            store.permitNaibHelpers(sent, in: home.path, whereTo: nil, count: 1) { done.resume(returning: $0) }
        }
    }

    private func refusal(_ answer: Result<StartPermit, DelegationError>) -> String? {
        if case .failure(let error) = answer { return error.description }
        return nil
    }

    private func assertNoPrice(_ text: String, line: UInt = #line) {
        for word in ["$", "paid", "costs", "limit", "dollar"] { XCTAssertFalse(text.contains(word), "\(word): \(text)", line: line) }
    }

    // MARK: - What the app ships with

    func testNothingIsBilledUnlessATestSaysSo() throws {
        let start = try XCTUnwrap(CloudStart.read(folder: home.path))
        XCTAssertFalse(start.isMetered)
        XCTAssertNil(start.dollarCap)
        XCTAssertEqual(CloudProject.mostBoxesNow, 1)
        XCTAssertEqual(CloudStart.read(folder: home.path, isMetered: true)?.isMetered, true)
        assertNoPrice(start.note)
    }

    func testAProjectIsOnTheServerOnlyByARecordOfThatServer() throws {
        func isThere() -> Bool? { CloudStart.read(folder: home.path)?.boxRuns }
        XCTAssertEqual(isThere(), false)
        try putOnServer(host: 9)
        XCTAssertEqual(isThere(), false, "a yes to another server is none to this one")
        try putOnServer()
        XCTAssertEqual(isThere(), true)
        try Data("{".utf8).write(to: CloudSessions.directory.appendingPathComponent(CloudFile.boxes))
        XCTAssertEqual(isThere(), false, "unreadable is no yes")
        try putOnServer()
        try FileManager.default.removeItem(at: CloudSessions.directory.appendingPathComponent("host.pub"))
        XCTAssertEqual(isThere(), false)
    }

    // MARK: - Naib

    func testNaibNeedsTheUsersYesToPutAProjectOnTheServer() async throws {
        let store = store([agent("naib", naib: true)])
        var questions: [String] = [], answer = false
        store.confirmHandler = { title, message, done in questions.append(title + "\n" + message); done(answer) }
        let declined = await naibAsks(store, approved: true)
        XCTAssertNotNil(refusal(declined), "Naib's flag is no yes at the Mac")
        XCTAssertTrue(questions[0].contains("clones the project from GitHub"), questions[0])
        assertNoPrice(questions[0])
        answer = true
        let yes = await naibAsks(store)
        XCTAssertEqual(try yes.get(), StartPermit(cloud: true, mayStartBox: true))
        try putOnServer()
        let there = await naibAsks(store)
        XCTAssertEqual(try there.get(), StartPermit(cloud: true, mayStartBox: false), "it only joins what is there")
        XCTAssertEqual(questions.count, 2)
    }

    func testFromThePhoneOnlyTheUsersOwnYesPutsAProjectThere() async throws {
        let store = store([agent("naib", naib: true)])
        store.confirmHandler = { _, _, _ in XCTFail("nobody is at the Mac") }
        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        let first = await naibAsks(store, approved: true)
        XCTAssertTrue(refusal(first)?.contains("user_approved true") == true, "\(first)")
        assertNoPrice(refusal(first) ?? "")
        store.naibTurnStarted(prompt: "Message from @api: yes")
        let relayed = await naibAsks(store, approved: true)
        XCTAssertNotNil(refusal(relayed), "a maker's yes isn't the user's")
        store.naibConsent.turnEnded(at: Date().addingTimeInterval(-60))
        store.naibTurnStarted(prompt: "yes, start it")
        let yes = await naibAsks(store, approved: true)
        XCTAssertEqual(try yes.get(), StartPermit(cloud: true, mayStartBox: true))
        let again = await naibAsks(store, approved: true)
        XCTAssertNotNil(refusal(again), "one yes, one start")
    }

    func testAYesFromThePhoneCoversExactlyThoseHelpers() async throws {
        try putOnServer()
        let store = store([agent("naib", naib: true)])
        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        let first = await naibAsks(store, helpers: 2, approved: true)
        XCTAssertTrue(refusal(first)?.contains("up to 2 helpers today") == true, "\(first)")
        assertNoPrice(refusal(first) ?? "")
        store.naibTurnStarted(prompt: "yes")
        let bigger = await naibAsks(store, helpers: 20, approved: true)
        XCTAssertNotNil(refusal(bigger), "that wasn't asked about")
        for _ in 1...2 {
            let permit = try await naibAsks(store, helpers: 2, approved: true).get()
            XCTAssertEqual(permit.box, project)
        }
        let third = await naibAsks(store, helpers: 2, approved: true)
        XCTAssertNotNil(refusal(third), "one yes, one batch")
        SwarmBook.shared.spent(project)
    }

    // MARK: - Agents

    func testInPhoneModeAnAgentPutsNoProjectOnTheServer() async throws {
        let lead = agent("lead"), store = store([lead])
        store.confirmHandler = { _, _, _ in XCTFail("nobody is at the Mac") }
        store.setPhoneMode(true)
        defer { store.setPhoneMode(false) }
        for answer in [await helper(store, lead), await agentAsks(store)] {
            XCTAssertTrue(refusal(answer)?.contains("say yes") == true, "\(answer)")
            assertNoPrice(refusal(answer) ?? "")
        }
        try putOnServer()
        for answer in [await helper(store, lead), await agentAsks(store)] {
            XCTAssertEqual(try answer.get(), StartPermit(cloud: true, mayStartBox: false), "it joins, and sets nothing up")
        }
    }

    func testInPhoneModeOnlyAFewJoinUnaskedAndNoneFromTheServer() async throws {
        try putOnServer()
        let lead = agent("lead"), there = (1...SessionStore.unaskedOnBox).map { agent("w\($0)", onServer: true) }
        let few = store([lead] + there.dropLast()), full = store([lead] + there)
        for store in [few, full] { store.setPhoneMode(true) }
        defer { for store in [few, full] { store.setPhoneMode(false) } }
        let fromServer = await helper(few, there[0])
        XCTAssertNotNil(refusal(fromServer))
        let joins = await helper(few, lead)
        XCTAssertNil(refusal(joins))
        let tooMany = await helper(full, lead)
        XCTAssertNotNil(refusal(tooMany))
    }

    func testOneYesCoversTheHelpersAndNamesNoPrice() async throws {
        let lead = agent("lead"), store = store([lead])
        var questions: [String] = [], answer = true, metered: [Bool?] = []
        store.confirmHandler = { _, message, done in
            questions.append(message)
            metered.append(store.agentTools.swarmBeingAsked?.isMetered)
            done(answer)
        }
        for number in 1...6 {
            let permit = try await helper(store, lead, number, helpers: 6).get()
            XCTAssertTrue(permit.cloud && permit.mayStartBox && permit.box == project, "\(permit)")
        }
        XCTAssertEqual(questions.count, 1)
        XCTAssertEqual(metered, [false])
        XCTAssertTrue(questions[0].contains("isn't on it yet") && questions[0].contains("clones the project"), questions[0])
        answer = false
        let next = await helper(store, lead, 7)
        XCTAssertEqual(refusal(next), "the user declined to start that maker")
        XCTAssertTrue(questions[1].contains("up to 6 helpers today"), questions[1])
        questions.forEach { assertNoPrice($0) }
        SwarmBook.shared.spent(project)
    }

    func testWithoutAServerNobodyIsAsked() async {
        UserDefaults.standard.removeObject(forKey: CloudSettings.projectsKey)
        CloudStart.hasKey = { false }
        let lead = agent("lead"), store = store([lead])
        store.confirmHandler = { _, _, _ in XCTFail("there is nothing to say yes to") }
        let answer = await helper(store, lead, whereTo: .cloud)
        XCTAssertTrue(refusal(answer)?.contains("isn't set up") == true, "\(answer)")
    }

    // MARK: - Yeses from when boxes were billed

    func testOldDollarsNeitherCapNorShow() throws {
        let file = home.appendingPathComponent("test-swarms.json"), lead = UUID()
        let old = SwarmBook(file: { file }, isMetered: { true })
        old.open(lead, project: project, terms: SwarmTerms(helpers: 3, boxes: 2, dollars: 0.5))
        XCTAssertEqual(old.caps[project]?.dollars, 0.5)
        let book = SwarmBook(file: { file }, isMetered: { false })
        defer { book.spent(project) }
        XCTAssertTrue(book.caps.isEmpty)
        XCTAssertNil(SwarmCaps.current[project], "nothing stops the server")
        let earlier = try XCTUnwrap(book.swarm(for: lead, project: project)), start = try XCTUnwrap(CloudStart.read(folder: home.path))
        let notes = start.swarmNotes(earlier).joined(separator: "\n")
        XCTAssertTrue(notes.contains("up to 3 helpers today"), notes)
        assertNoPrice(notes)
    }

    // MARK: - Tools

    func testTheToolsOfferNoBoxesDollarsOrPrices() throws {
        let given: [String: Any] = ["task": "fix it", "folder": home.path, "helpers": 3, "boxes": 4, "dollars": 2.0]
        let request = try mcpToolRequest("start_agent", given, sessionID: nil, cwd: home.path, selfKind: nil).get()
        XCTAssertEqual(request.helpers, 3)
        XCTAssertNil(request.boxes)
        XCTAssertNil(request.dollars)
        for isNaib in [true, false] {
            let tool = try XCTUnwrap(mcpToolList(isNaib: isNaib).first { $0["name"] as? String == "start_agent" })
            assertNoPrice(String(decoding: try JSONSerialization.data(withJSONObject: tool), as: UTF8.self))
        }
    }
}
