import XCTest
@testable import Sandtrout

/// Restarting Sandtrout: the saved list is read before anything can write it, sessions come back one by
/// one with Git off the main thread, and what the user had marked is still there.
@MainActor
final class RestoreTests: XCTestCase {
    private var folder: URL!
    private var sessionsFile: URL { folder.appendingPathComponent("sessions.json") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        SessionLaunchPreparation.loadConfig = { _ in nil }
    }

    override func tearDown() async throws {
        SessionLaunchPreparation.loadConfig = { ProjectConfig.load(for: $0) }
        SessionStore.readUsage = { $0.usage(id: $1, root: $2) }
        SessionStore.persistQueue.sync {}
        try? FileManager.default.removeItem(at: folder)
    }

    private func spec(_ label: String, _ kind: SessionKind = .shell, conversation: String? = nil) -> LaunchSpec {
        var spec = LaunchSpec(label: label, kind: kind, cwd: folder.path)
        spec.agentSessionId = conversation
        return spec
    }

    private func save(_ specs: [LaunchSpec], unreadable: [Data] = []) throws {
        try SavedListFile.encode(specs, unreadable: unreadable, pretty: true).write(to: sessionsFile)
    }

    private func savedLabels() -> [String] { SavedListFile.read(sessionsFile, as: LaunchSpec.self).entries.map(\.label) }

    private func loadedStore() -> SessionStore {
        let store = SessionStore(savedIn: folder)
        store.loadSavedState()
        return store
    }

    private func eventually(_ what: String, within seconds: TimeInterval = 6, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: - Reading and saving

    func testAnUnreadableSessionIsKeptBackedUpAndTold() throws {
        let future = Data(#"{"kind":"from-the-future"}"#.utf8)
        try save([spec("api"), spec("web")], unreadable: [future])
        let before = try Data(contentsOf: sessionsFile)
        let store = loadedStore()
        XCTAssertEqual(store.knownSpecs.map(\.label), ["api", "web"])
        XCTAssertTrue(store.restoration.hidesSessions, "nothing is cleaned up in such a run")
        XCTAssertEqual(store.lastError?.headline, "1 session couldn't be read.")
        let backups = folder.appendingPathComponent("backups")
        let copy = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: backups.path).first { $0.hasPrefix("sessions-unreadable-") })
        XCTAssertEqual(try Data(contentsOf: backups.appendingPathComponent(copy)), before)
        store.flushPersist()
        XCTAssertEqual(SavedListFile.read(sessionsFile, as: LaunchSpec.self).unreadable, [future])
        XCTAssertEqual(savedLabels(), ["api", "web"])
    }

    func testNothingIsSavedBeforeTheListWasRead() throws {
        try save([spec("api")])
        let store = SessionStore(savedIn: folder)
        store.create(spec("early"))
        store.flushPersist()
        XCTAssertEqual(savedLabels(), ["api"])
    }

    func testSavingBeforeSessionsAreBackKeepsThemInPlace() throws {
        try save([spec("api"), spec("web")])
        let store = loadedStore()
        store.create(spec("new"))
        // A name still on its way back isn't given away.
        XCTAssertNotEqual(store.create(spec("web")).label, "web")
        store.flushPersist()
        XCTAssertEqual(Array(savedLabels().prefix(3)), ["api", "web", "new"])
        XCTAssertEqual(savedLabels().count, 4)
    }

    func testSavesCoalesceIntoOneOfTheNewestState() async throws {
        // No real shell: one reporting its folder would ask for saves of its own.
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let store = loadedStore()
        let session = store.create(spec("first"))
        for name in ["second", "third", "fourth"] { store.rename(session, to: name) }
        SessionStore.persistQueue.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionsFile.path), "nothing is written at each ask")
        await eventually("the newest state is saved without a quit", within: 3) { savedLabels() == ["fourth"] }
    }

    func testAsksThatKeepComingDoNotHoldASaveBack() async throws {
        // No real shell: one reporting its folder would ask for saves of its own.
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let store = loadedStore()
        store.create(spec("api"))
        let deadline = Date().addingTimeInterval(3)
        while savedLabels() != ["api"], Date() < deadline {
            store.persist()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(savedLabels(), ["api"])
    }

    func testAQuitWritesTheNewestStateAndNothingOlderFollows() async throws {
        // No real shell: one reporting its folder would ask for saves of its own.
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let store = loadedStore()
        let session = store.create(spec("first"))
        store.rename(session, to: "second")
        store.flushPersist()
        XCTAssertEqual(savedLabels(), ["second"])
        // What waited was dropped with the flush, so it can't write over what comes after.
        try save([spec("later")])
        try await Task.sleep(for: .milliseconds(500))
        SessionStore.persistQueue.sync {}
        XCTAssertEqual(savedLabels(), ["later"])

        store.rename(session, to: "third")
        let saved = await store.persistNow()
        XCTAssertTrue(saved)
        XCTAssertEqual(savedLabels(), ["third"])
    }

    // MARK: - Bringing sessions back

    func testRestoresInOrderWithTheOneOnScreenSelected() async throws {
        let specs = [spec("api"), spec("web"), spec("docs")]
        try save(specs)
        RestartState(selected: specs[1].id).write(to: folder.appendingPathComponent("restart-state.json"))
        let store = loadedStore()
        XCTAssertEqual(store.restoration.sequence(first: store.restoration.firstOnScreen).first, specs[1].id)
        var shown: [[UUID]] = []
        store.onSurfaceChange = { [unowned store] _ in shown.append(store.visibleIDs) }
        await store.restoreSessions()
        XCTAssertEqual(store.sessions.map(\.label), ["api", "web", "docs"])
        XCTAssertEqual(store.selectedID, specs[1].id)
        XCTAssertTrue(shown.allSatisfy { $0.isEmpty || $0 == [specs[1].id] }, "a half-full grid would lose the saved layout")
        XCTAssertEqual(Set(store.visibleIDs), Set(specs.map(\.id)))
    }

    func testProjectSettingsAreNeverReadOnTheMainThread() async throws {
        let onMain = Flag()
        let reads = Flag()
        SessionLaunchPreparation.loadConfig = { _ in
            reads.set()
            if Thread.isMainThread { onMain.set() }
            return nil
        }
        try save([spec("api", .codex, conversation: "c1")])
        let store = loadedStore()
        await store.restoreSessions()
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertTrue(reads.isSet)

        var request = ControlRequest(cmd: .new)
        request.kind = "codex"
        request.cwd = folder.path
        var response: ControlResponse?
        ControlHandler(store: store, caller: .external).handle(request) { response = $0 }
        await eventually("trout new answers") { response != nil }
        XCTAssertEqual(response?.ok, true, response?.error ?? "")
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertFalse(onMain.isSet)
    }

    func testASessionWaitsForItsOldCopy() async throws {
        let held = spec("api"), free = spec("web")
        try save([held, free])
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["60"]
        try old.run()
        defer { old.terminate() }
        let start = try XCTUnwrap(SessionReaper.facts(old.processIdentifier)?.start)
        let copies = OldCopies(processes: [TrackedProcess(pid: old.processIdentifier, start: start, session: held.id.uuidString)])

        let store = loadedStore()
        await store.restoreSessions(oldCopies: copies, patience: 0.3)
        XCTAssertEqual(store.sessions.map(\.label), ["web"])
        XCTAssertEqual(store.knownSpecs.map(\.label), ["api", "web"], "still saved, still its name")
        await eventually("the user is told") { store.lastError?.headline == "@api can't come back yet." }
        old.terminate()
        await eventually("it comes back once the old copy is gone") { store.sessions.map(\.label) == ["api", "web"] }
    }

    func testWhatHasATileComesBackBeforeTheShelf() {
        var hidden = spec("hidden", .claude, conversation: "c1")
        hidden.minimized = true
        let web = spec("web", .browser), api = spec("api", .claude, conversation: "c2"), sh = spec("sh")
        var restoration = Restoration()
        restoration.load([hidden, web, api, sh], unreadable: [])
        XCTAssertEqual(restoration.sequence(first: sh.id), [sh.id, api.id, hidden.id, web.id])
    }

    func testHowEachAgentComesBack() {
        func start(_ spec: LaunchSpec, first: Bool = false, midTurn: Bool = false, started: Int = 0, short: Bool = false, sleeps: Bool = true) -> RestoredStart {
            .of(spec, isFirst: first, midTurn: midTurn, started: started, memoryIsShort: short, sleepsWhenIdle: sleeps)
        }
        let agent = spec("api", .claude, conversation: "c1")
        XCTAssertEqual(start(agent, started: 2), .now)
        XCTAssertEqual(start(agent, started: 3), .inTurn)
        XCTAssertEqual(start(agent, short: true), .asleep)
        XCTAssertEqual(start(agent, first: true, short: true), .now, "the one on screen always starts")
        XCTAssertEqual(start(spec("sh"), started: 9, short: true), .now, "a shell takes next to nothing")
        var hidden = agent
        hidden.minimized = true
        XCTAssertEqual(start(hidden), .asleep)
        XCTAssertEqual(start(hidden, midTurn: true), .now)
        XCTAssertEqual(start(hidden, sleeps: false), .now)
        var cloud = agent
        cloud.cloud = true
        XCTAssertEqual(start(cloud, started: 9, short: true), .now, "its memory is its box's")
    }

    func testAgentsStartAFewAtATime() async throws {
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        try save((1...5).map { spec("a\($0)", .claude, conversation: "c\($0)") })
        let store = loadedStore()
        store.memoryIsShort = { false }
        await store.restoreSessions()
        XCTAssertEqual(store.sessions.map(\.label), ["a1", "a2", "a3", "a4", "a5"], "all have their tile at once")
        XCTAssertEqual(store.sessions.filter(\.isAsleep).map(\.label), ["a4", "a5"])
        XCTAssertTrue(store.knownSpecs.allSatisfy { $0.asleep != true }, "a quit now doesn't leave them asleep")
        store.sessions[0].apply(.processStarted, source: "test", force: .idle)
        await eventually("the next one starts") { !store.sessions[3].isAsleep }
        XCTAssertTrue(store.sessions[4].isAsleep)
        store.sessions[1].apply(.processStarted, source: "test", force: .idle)
        await eventually("and the last") { !store.sessions[4].isAsleep }
    }

    func testAgentsThatDontFitStayAsleep() async throws {
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        try save((1...3).map { spec("a\($0)", .claude, conversation: "c\($0)") })
        let store = loadedStore()
        store.memoryIsShort = { true }
        await store.restoreSessions()
        XCTAssertEqual(store.sessions.map(\.isAsleep), [false, true, true])
        XCTAssertEqual(store.knownSpecs.map { $0.asleep == true }, [false, true, true])
    }

    // MARK: - Messages on their way when Sandtrout stopped

    private var messagesFile: URL { folder.appendingPathComponent("messages.json") }

    private func saveMessage(_ text: String, to targets: [LaunchSpec]) throws {
        let items = targets.map {
            SavedMessages.Item(target: $0.id, targetLabel: $0.label, message: AgentMessage(text: text, from: nil), handedOver: false)
        }
        try JSONEncoder().encode(SavedMessages(issued: AgentMessage.issued, items: items)).write(to: messagesFile)
    }

    private func savedTargets() throws -> Set<UUID> {
        Set(try JSONDecoder().decode(SavedMessages.self, from: Data(contentsOf: messagesFile)).items.map(\.target))
    }

    func testQuittingBeforeSessionsAreBackKeepsTheirMessages() throws {
        let api = spec("api")
        try save([api])
        try saveMessage("still queued", to: [api])
        let store = loadedStore()
        store.messagesChanged()
        store.flushPersist()
        XCTAssertEqual(try savedTargets(), [api.id])
    }

    func testAMessageAcceptedDuringTheRestoreSurvivesQuittingBeforeItsEnd() throws {
        let api = spec("api")
        try save([api])
        try saveMessage("still queued", to: [api])
        let store = loadedStore()
        let early = store.create(spec("early"))
        early.restoreQueue([AgentMessage(text: "accepted meanwhile", from: nil)])
        store.flushPersist()
        XCTAssertEqual(try savedTargets(), [api.id, early.id])
    }

    func testMessagesForASessionThatCouldntBeReadAreKept() async throws {
        let api = spec("api"), unread = spec("web")
        try save([api], unreadable: [Data(#"{"kind":"from-the-future"}"#.utf8)])
        try saveMessage("still queued", to: [api, unread])
        let store = loadedStore()
        await store.restoreSessions()
        XCTAssertEqual(store.sessions.first?.pendingMessages, ["still queued"])
        XCTAssertEqual(store.messagesHeld.map(\.target), [unread.id])
        store.flushPersist()
        XCTAssertEqual(try savedTargets(), [api.id, unread.id])
    }

    func testARunThatSavesNothingLeavesTheMessagesForTheNext() async throws {
        let api = spec("api")
        try save([api], unreadable: [Data(#"{"kind":"from-the-future"}"#.utf8)])
        try saveMessage("still queued", to: [api])
        // No copy of the list can be made: a file is where the folder would go.
        try Data().write(to: folder.appendingPathComponent("backups"))
        let before = try Data(contentsOf: messagesFile)
        let store = loadedStore()
        XCTAssertTrue(store.restoration.savingHeld)
        await store.restoreSessions()
        XCTAssertEqual(store.sessions.first?.pendingMessages, [], "sent now, it would be sent again by the next run")
        store.flushPersist()
        XCTAssertEqual(try Data(contentsOf: messagesFile), before)
    }

    func testAHeldSessionsMessagesWaitWithIt() async throws {
        let held = spec("api"), free = spec("web")
        try save([held, free])
        try saveMessage("still queued", to: [held, free])
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["60"]
        try old.run()
        defer { old.terminate() }
        let start = try XCTUnwrap(SessionReaper.facts(old.processIdentifier)?.start)
        let copies = OldCopies(processes: [TrackedProcess(pid: old.processIdentifier, start: start, session: held.id.uuidString)])

        let store = loadedStore()
        await store.restoreSessions(oldCopies: copies, patience: 30)
        XCTAssertEqual(store.sessions.first?.pendingMessages, ["still queued"])
        SessionStore.persistQueue.sync {}
        XCTAssertEqual(try savedTargets(), [held.id, free.id], "saved again with the held session's in it")
        old.terminate()
        await eventually("its message comes back with it") {
            store.sessions.first { $0.id == held.id }?.pendingMessages == ["still queued"]
        }
        XCTAssertTrue(store.messagesHeld.isEmpty)
    }

    /// A crash just after a close leaves the session in both saved lists.
    func testASessionThatIsOpenOrComingBackIsNotReopened() async throws {
        let api = spec("api", .codex, conversation: "c1")
        try save([api])
        let store = loadedStore()
        store.recentlyClosed = [api]
        let early = await store.reopenExplained(api)
        XCTAssertNil(early.session)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(store.lastError?.headline, "Couldn't reopen @api.")
        await store.restoreSessions()
        let late = await store.reopenExplained(api)
        XCTAssertNil(late.session)
        XCTAssertEqual(late.note, "@api is already open; it's on screen")
        XCTAssertEqual(store.sessions.count, 1)
    }

    // MARK: - What the user had marked

    func testMarksAndInterruptedAgentsSurviveARestart() async throws {
        try save([spec("shell"), spec("api", .codex, conversation: "c1"), spec("web", .codex, conversation: "c2")])
        let first = loadedStore()
        await first.restoreSessions()
        let api = try XCTUnwrap(first.sessions.first { $0.label == "api" }), web = try XCTUnwrap(first.sessions.first { $0.label == "web" })
        api.apply(.processStarted, source: "test", force: .working)
        web.apply(.processStarted, source: "test", force: .idle)
        web.readyForReview = true
        web.unread = true
        web.lastViewedAt = Date(timeIntervalSince1970: 1_800_000_000)
        web.reviewComments = [ReviewComment(path: "a.swift", line: 3, code: "let a = 1", text: "rename", turn: 2)]
        first.flushPersist()

        let second = loadedStore()
        await second.restoreSessions()
        let back = try XCTUnwrap(second.sessions.first { $0.label == "web" })
        XCTAssertTrue(back.readyForReview)
        XCTAssertTrue(back.unread)
        XCTAssertEqual(back.lastViewedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(back.reviewComments.map(\.text), ["rename"])
        XCTAssertEqual(second.interruptedSessions.map(\.label), ["api"], "offered, not continued")

        // A second restart before the user answers still offers it.
        second.flushPersist()
        let third = loadedStore()
        await third.restoreSessions()
        XCTAssertEqual(third.interruptedSessions.map(\.label), ["api"])
        third.dismissInterrupted()
        third.flushPersist()
        XCTAssertEqual(RestartState.load(from: third.marksFile).sessions.values.compactMap(\.midTurn), [])
    }

    /// A crash writes nothing on its way out, so what changed is on disk soon after it did.
    func testMarksAreSavedSoonAfterTheyChangeWithoutAQuit() async throws {
        try save([spec("api", .claude, conversation: "c1"), spec("web", .claude, conversation: "c2")])
        let store = loadedStore()
        await store.restoreSessions()
        let api = try XCTUnwrap(store.sessions.first { $0.label == "api" })
        let web = try XCTUnwrap(store.sessions.first { $0.label == "web" })
        api.apply(.processStarted, source: "test", force: .working)
        web.readyForReview = true
        let marks = store.marksFile
        await eventually("the marks are saved", within: 4) {
            let saved = RestartState.load(from: marks).sessions
            return saved[api.id.uuidString]?.midTurn == true && saved[web.id.uuidString]?.readyForReview == true
        }
        // And again: the first look doesn't stand in for later ones.
        api.apply(.processStarted, source: "test", force: .idle)
        await eventually("the turn's end is saved", within: 4) {
            RestartState.load(from: marks).sessions[api.id.uuidString]?.midTurn != true
        }
    }

    func testAnAgentBackAtWorkIsNoLongerOffered() async throws {
        try save([spec("api", .codex, conversation: "c1")])
        let store = loadedStore()
        await store.restoreSessions()
        let api = try XCTUnwrap(store.sessions.first)
        store.interrupted = [api.id]
        api.apply(.processStarted, source: "test", force: .working)
        XCTAssertTrue(store.interruptedSessions.isEmpty)
    }

    // MARK: - Waits

    func testASlowUsageLookupDoesNotHoldBackHooks() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SessionStore.readUsage = { _, _, _ in release.wait(); return nil }
        let slow = TerminalSession(spec: spec("slow", .codex, conversation: "c1"), resume: false)
        let other = TerminalSession(spec: spec("other", .claude), resume: false)
        let store = SessionStore(previewSessions: [slow, other])
        store.refreshUsage(slow)
        store.receiveHook(source: "claude", sessionID: other.id.uuidString,
                          payload: Data(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#.utf8), sentAt: 0)
        await eventually("the other maker's hook lands", within: 3) { other.state == .working }
    }

    func testAStartedAgentIsReportedWhenItsStateChanges() async {
        let agent = TerminalSession(spec: spec("api", .codex), resume: false)
        let store = SessionStore(previewSessions: [agent])
        agent.store = store
        var lines: [String] = []
        store.awaitStartup([agent], timeout: 30, poll: 20) { lines = $0 }
        agent.apply(.processStarted, source: "test", force: .idle)
        await eventually("without waiting for the next look", within: 3) { lines == ["@api: ready"] }
        XCTAssertTrue(store.startupWaits.isEmpty)
    }

    func testOnlyAgentsThatCannotReportReadyAreWatched() {
        let codex = TerminalSession(spec: spec("a", .codex), resume: false), claude = TerminalSession(spec: spec("b", .claude), resume: false)
        XCTAssertTrue(StartupWatch.isStarting(codex))
        XCTAssertFalse(StartupWatch.isStarting(claude), "Claude's hook says so")
        codex.apply(.processStarted, source: "test", force: .idle)
        XCTAssertFalse(StartupWatch.isStarting(codex))
        let watch = StartupWatch(sessions: { [codex, claude] }, processes: { _ in }, found: { _, _ in })
        watch.begin()
        XCTAssertTrue(watch.isRunning)
        watch.check()
        XCTAssertFalse(watch.isRunning, "nothing is starting")
    }

    func testAStartingAgentsScreenIsReadOncePerLook() {
        let surface = FakeSurface()
        surface.screen = "› Write tests for @filename"
        TerminalSessionFactory.surfaceOverride = { _ in surface }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let codex = TerminalSession(spec: spec("a", .codex), resume: false)
        var asked = 0
        let watch = StartupWatch(sessions: { [codex] }, processes: { _ in asked += 1 }, found: { _, _ in })
        let before = surface.looks
        watch.check()
        XCTAssertEqual(asked, 1, "its prompt is drawn")
        XCTAssertEqual(surface.looks - before, 1)
    }

    // MARK: - Another Sandtrout, and quitting

    func testASocketThatNeverAnswersIsNotTakenOver() throws {
        let path = "/tmp/tako-\(UUID().uuidString.prefix(8)).sock"
        XCTAssertEqual(RunningInstance.probe(socketPath: path, timeout: 1), .none)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(fd, 8), 0)
        let asked = Date()
        XCTAssertEqual(RunningInstance.probe(socketPath: path, timeout: 1), .silent)
        XCTAssertLessThan(Date().timeIntervalSince(asked), 4)
    }

    func testQuitIsTheUsersAndSparesAgentsMidTurn() async {
        let agent = TerminalSession(spec: spec("api", .claude), resume: false)
        let store = SessionStore(previewSessions: [agent])
        var quits = 0
        store.onQuit = { quits += 1 }
        var request = ControlRequest(cmd: .quit)
        func ask(_ caller: CallerIdentity) -> ControlResponse? {
            var response: ControlResponse?
            ControlHandler(store: store, caller: caller).handle(request) { response = $0 }
            return response
        }
        XCTAssertEqual(ask(.session(agent.id.uuidString))?.error, "only the user quits Sandtrout")
        agent.apply(.processStarted, source: "test", force: .working)
        // scripts/install-lib.sh looks for these words.
        XCTAssertTrue(ask(.external)?.error?.contains("in the middle of something") == true)
        XCTAssertEqual(quits, 0)
        request.submit = true
        XCTAssertEqual(ask(.external)?.ok, true)
        await eventually("quits after answering") { quits == 1 }
    }

    func testABuildSaysItsCommitOrThatItCannot() {
        let stamped = BuildInfo(["CFBundleShortVersionString": "0.2.0", "SandtroutBuildNumber": "512", "SandtroutCommit": "3678792abc", "SandtroutBuildDate": "2026-12-22"])
        XCTAssertEqual(stamped.summary, "Sandtrout 0.2.0 · build 512 · 3678792abc · 2026-12-22")
        XCTAssertEqual(BuildInfo(["CFBundleShortVersionString": "0.2.0"]).summary, "Sandtrout 0.2.0 · unknown commit")
    }
}

/// Set from whichever thread notices.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
