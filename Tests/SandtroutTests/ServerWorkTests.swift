import XCTest
@testable import Sandtrout

/// What the owner sees of the work of agents on their server, and who is told when two of them, or
/// one there and one here, change the same file.
@MainActor
final class ServerWorkTests: XCTestCase {
    nonisolated(unsafe) private var registered: [UUID] = []

    override func tearDown() {
        registered.forEach(CloudRegistry.remove)
        registered = []
        super.tearDown()
    }

    private func agent(_ label: String, onServer: Bool = true, project: String = "atlas", root: String = "/workspace/atlas",
                       state: AgentState = .working) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: root)
        if onServer { spec.cloud = true }
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "test", force: state)
        session.git = GitInfo(project: "atlas", branch: "main", root: root, isWorktree: false, mainRoot: root)
        if onServer { CloudRegistry.add(session.id, project: project); registered.append(session.id) }
        return session
    }

    private func store(_ sessions: [TerminalSession], remotes: [String: String] = ["/workspace/atlas": "https://github.com/acme/atlas.git"]) -> SessionStore {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        sessions.forEach { $0.store = store }
        store.overlapWatch.remotes = remotes
        return store
    }

    private func facts(_ files: [String], in checkout: String, uncommitted: Int = 0, unpushed: Int = 0) -> WorkFacts {
        var facts = WorkFacts(branch: "x", files: files, isOnBox: true, unpushed: unpushed, uncommitted: uncommitted, fileCount: files.count)
        (facts.added, facts.removed, facts.checkout) = (40, 2, checkout)
        return facts
    }

    // MARK: - What is shown

    func testNumbersCarryTheirAgeOnceTheyAreNotFromNow() {
        let now = Date()
        var work = ServerWork(facts: facts(["a", "b", "c"], in: "/w", uncommitted: 1, unpushed: 2), readAt: now.addingTimeInterval(-60))
        XCTAssertEqual(work.text(now: now), "+40 −2 · 3 files · 1 uncommitted · 2 unpushed")
        XCTAssertEqual(work.text(now: now.addingTimeInterval(660)), "+40 −2 · 3 files · 1 uncommitted · 2 unpushed (read 12 min ago)")
        work.isLinked = false
        XCTAssertEqual(work.age(now: now), "read 1 min ago, no link to the server now", "however fresh")
        work = ServerWork(facts: facts([], in: "/w"), readAt: now)
        work.facts.added = 0
        work.facts.removed = 0
        XCTAssertEqual(work.text(now: now), "no changes")
        work.facts.files = nil
        XCTAssertEqual(work.text(now: now), "changed files unknown", "not a zero")
    }

    func testStandupAndListShowAServerAgentsWork() throws {
        let api = agent("api"), store = store([api])
        XCTAssertEqual(store.standupRows()[0].changesNote, "changes not read yet")
        XCTAssertNil(store.standupRows()[0].uncommitted, "unknown isn't none")
        XCTAssertTrue(store.describeStandup([api], git: [:], now: Date()).contains("changes not read yet"))

        store.serverWorkRead(api, facts(["a"], in: "/w", uncommitted: 3, unpushed: 2), turnEnded: false)
        let row = store.standupRows()[0]
        XCTAssertEqual(row.diff, DiffStat(added: 40, removed: 2, files: 1))
        XCTAssertEqual(row.uncommitted, 3)
        XCTAssertEqual(row.unpushed, 2)
        XCTAssertNil(row.changesNote)
        let line = describeSessions([api.info()], selfID: nil)
        XCTAssertTrue(line.contains("changes: +40 −2 · 1 file · 3 uncommitted · 2 unpushed"), line)

        api.silence = Silence(lastHeard: Date(), reason: "the server doesn't answer")
        XCTAssertEqual(store.standupRows()[0].changesNote, "read just now, no link to the server now")
        XCTAssertEqual(store.standupRows()[0].diff?.added, 40, "the old numbers stay")
        XCTAssertNil(api.uncommittedNow)
        XCTAssertTrue(store.describeStandup([api], git: [:], now: Date()).contains("no link to the server now"))
    }

    func testTheListSaysWhereAnAgentRuns() throws {
        let far = agent("far"), near = agent("near", onServer: false)
        _ = store([far, near])
        let lines = describeSessions([far.info(), near.info()], selfID: nil)
        XCTAssertTrue(lines.contains("@far [claude] working on the server"), lines)
        XCTAssertTrue(lines.contains("@near [claude] working on the Mac"), lines)

        // A reply from a Sandtrout that doesn't say, and one from a later one read by today's `ht`.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(far.info())) as? [String: Any])
        XCTAssertEqual(old["place"] as? String, "server")
        old["place"] = nil
        old["changes"] = nil
        let read = try JSONDecoder().decode(SessionInfo.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertFalse(describeSessions([read], selfID: nil).contains("on the"), "nothing is made up")
        old["place"] = "moon"
        XCTAssertNil(try JSONDecoder().decode(SessionInfo.self, from: JSONSerialization.data(withJSONObject: old)).placeText)
    }

    // MARK: - Whose turn it is

    private func candidate(_ server: String = "s", working: Bool = true, known: Bool = true) -> ServerWorkWatch.Candidate {
        .init(id: UUID(), server: server, isWorking: working, isKnown: known)
    }

    func testOneAgentPerServerFinishedTurnsFirst() async {
        let watch = ServerWorkWatch()
        let working = candidate(), unread = candidate(working: false, known: false), done = candidate(working: false)
        let resting = candidate(working: false), other = candidate("t")
        watch.turnEnded(done.id)
        XCTAssertEqual(Set(watch.due([working, unread, done, resting, other]).map(\.id)), [done.id, other.id])
        XCTAssertEqual(watch.due([working, unread, resting]).map(\.id), [unread.id])
        XCTAssertEqual(watch.due([working, resting]).map(\.id), [working.id])
        XCTAssertTrue(watch.due([resting]).isEmpty, "nothing changes there")

        _ = await watch.read(working.id, on: "s", ask: { nil }, took: { _, _ in XCTFail("no answer") })
        XCTAssertTrue(watch.due([unread]).isEmpty, "a pause between two")
        let soon = Date().addingTimeInterval(5)
        XCTAssertEqual(watch.due([working, unread], now: soon).map(\.id), [unread.id])
        XCTAssertTrue(watch.due([working], now: soon).isEmpty, "a failure isn't tried again at once")
        XCTAssertEqual(watch.due([working], now: soon.addingTimeInterval(ServerWorkWatch.interval)).map(\.id), [working.id])
    }

    func testReadingsOfOneServerNeverOverlap() async {
        let watch = ServerWorkWatch(), ids = (0..<5).map { _ in UUID() }
        var running = 0, most = 0, asked = 0
        var firsts: [Bool] = []
        watch.turnEnded(ids[0])
        let ask: @MainActor () async -> WorkFacts? = {
            asked += 1
            running += 1
            most = max(most, running)
            try? await Task.sleep(for: .milliseconds(20))
            running -= 1
            return WorkFacts(isOnBox: true)
        }
        // The last one asks again for an agent still in line, and shares its answer.
        let reads = (ids + [ids[4]]).map { id in
            Task { @MainActor in await watch.read(id, on: "s", ask: ask, took: { _, first in firsts.append(first) }) }
        }
        for read in reads {
            let answer = await read.value
            XCTAssertNotNil(answer)
        }
        XCTAssertEqual(most, 1)
        XCTAssertEqual(asked, 5)
        XCTAssertEqual(firsts, [true, false, false, false, false], "only the reading after a turn's end counts as its result")
    }

    // MARK: - Overlaps

    func testServerAgentsWithTheSameFileAreMarkedAndToldOnce() {
        let api = agent("api"), web = agent("web"), rival = agent("rival", root: "/workspace/other")
        let store = store([api, web, rival], remotes: ["/workspace/atlas": "", "/workspace/other": ""])
        store.serverWorkRead(web, facts(["src/a.ts", "app.log"], in: "/w/web"), turnEnded: false)
        store.serverWorkRead(rival, facts(["src/a.ts"], in: "/w/rival"), turnEnded: false)
        store.serverWorkRead(api, facts(["src/a.ts", "app.log", "b"], in: "/w/api"), turnEnded: false)
        XCTAssertEqual(api.overlaps, [web.id: ["src/a.ts"]], "its own project, and no generated files")
        XCTAssertEqual(web.overlapBadge?.title, "Conflicts with @api")
        XCTAssertTrue(web.pendingMessages.isEmpty, "api is still at it")

        for _ in 0..<2 { store.serverWorkRead(api, facts(["src/a.ts"], in: "/w/api"), turnEnded: true) }
        XCTAssertEqual(web.pendingMessages, ["@api just finished changes to src/a.ts that overlap yours; check before continuing."])
        XCTAssertTrue(api.pendingMessages.isEmpty)

        store.serverWorkRead(api, facts([], in: "/w/api"), turnEnded: true)
        XCTAssertTrue(api.overlaps.isEmpty && web.overlaps.isEmpty)
    }

    func testTwoServerAgentsInOneCheckoutCount() {
        let api = agent("api"), web = agent("web"), store = store([api, web])
        store.serverWorkRead(web, facts([], in: "/w/atlas"), turnEnded: false)
        store.serverWorkRead(api, facts(["a.ts"], in: "/w/atlas"), turnEnded: true)
        XCTAssertEqual(api.overlaps, [web.id: ["a.ts"]])
        XCTAssertEqual(web.overlaps, [api.id: ["a.ts"]])
        XCTAssertEqual(web.pendingMessages.count, 1)
        XCTAssertTrue(api.pendingMessages.isEmpty, "not to itself")
    }

    /// Both sit in the project's folder by their launch, on two machines.
    func testAMacAgentAndAServerAgentAreTwoWorkspaces() {
        let near = agent("near", onServer: false, root: "/elsewhere/atlas"), far = agent("far")
        let store = store([near, far])
        far.serverWork = ServerWork(facts: facts(["a.ts", "b.ts"], in: "/w/atlas"), readAt: Date())
        let pairs = SessionStore.pairs([(near.overlapWorkspace, far)], changed: ["/elsewhere/atlas": ["b.ts", "c.ts"]])
        XCTAssertEqual(pairs, [Overlaps.Pair(a: "/elsewhere/atlas", b: "server:/w/atlas", files: ["b.ts"])])
        XCTAssertTrue(SessionStore.pairs([(near.overlapWorkspace, far)], changed: [:]).isEmpty, "unread isn't clean")

        store.applyOverlaps(pairs, finished: [near.id])
        XCTAssertEqual(near.overlaps, [far.id: ["b.ts"]])
        XCTAssertEqual(far.pendingMessages, ["Another maker just finished changes to b.ts that overlap yours; check before continuing."],
                       "the server isn't told who works on the Mac")
    }

    func testAMacAgentHearsOfAServerAgentOfTheSameRepository() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("server-work-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let path = CloudTransport.realPath(repo.path)
        for arguments in [["init", "-q", "-b", "main"], ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "one"]] {
            XCTAssertNotNil(runGit(["-C", path] + arguments))
        }
        try "mine".write(to: repo.appendingPathComponent("a.ts"), atomically: true, encoding: .utf8)
        let near = agent("near", onServer: false, root: path), far = agent("far"), url = "https://github.com/acme/atlas.git"
        let store = store([near, far], remotes: [path: url, "/workspace/atlas": url])

        store.serverWorkRead(far, facts(["a.ts"], in: "/w/atlas"), turnEnded: true)
        try await eventually("the two are compared") { !near.overlaps.isEmpty }
        XCTAssertEqual(near.overlaps, [far.id: ["a.ts"]])
        XCTAssertEqual(near.pendingMessages, ["@far just finished changes to a.ts that overlap yours; check before continuing."])
    }

    /// The bridge tells of conflicts, by id: an agent here may have the name of one there.
    func testAServerAgentSeesConflictsOnlyWithAgentsItCanSee() throws {
        let api = agent("api"), web = agent("web"), near = agent("homebase", onServer: false), rival = agent("rival", project: "other")
        let store = store([api, web, near, rival])
        api.overlaps = [web.id: ["a.ts"], near.id: ["b.ts"], rival.id: ["c.ts"]]
        var response = ControlResponse.success()
        response.sessions = store.sessions.map { $0.info() }
        let reply = BridgeScope(store: store, caller: web).filtered(response, for: ControlRequest(cmd: .list))
        let info = try XCTUnwrap(reply.sessions?.first { $0.label == "api" })
        XCTAssertEqual(info.conflicts, ["web": ["a.ts"]])
        XCTAssertNil(info.claims)
        XCTAssertNil(info.place)
        let text = describeSessions(reply.sessions ?? [], selfID: web.id.uuidString)
        XCTAssertFalse(text.contains("homebase") || text.contains("rival") || text.contains("b.ts"), text)
    }
}
