import XCTest
@testable import Sandtrout

/// What Naib holds outlives a restart of Sandtrout, an agent waiting on its own job isn't finished,
/// and Naib's conversation is cleared by size and only when the user is quiet.
@MainActor
final class NaibDeskTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    // MARK: - Restart

    func testARestartForgetsNothingAndNaibHearsOnce() throws {
        let api = agent("api"), web = agent("web"), db = agent("db"), naib = agent("naib", naib: true)
        let before = store([api, web, db, naib])
        let asked = Date().addingTimeInterval(-7200)
        api.facts.note(.prompt, "add /orders", at: asked)
        before.naibWatches[api.id] = "tell @web"
        before.naibBrain.repeatWatches[web.id] = "relay it"
        before.naibWatches[web.id] = "relay it"
        _ = before.delegate(db, scope: .count(3), note: "prefer pnpm")
        _ = try before.planCommand(["action": "add", "tasks": [["id": "a", "title": "A", "owner": "api"]]]).get()
        before.setPhoneMode(true)
        let since = try XCTUnwrap(before.phoneModeSince)
        before.naibDigest = NaibDigest()
        before.naibDigest.add(NaibEvent(label: "web", kind: .finished("Page done.")), at: Date().addingTimeInterval(-600))
        api.apply(.processStarted, source: "test", force: .working)
        before.saveDesk(waiting: true)

        // The same sessions, new processes: nothing in memory is shared with the first store.
        let back = [api, web, db, naib].map { TerminalSession(spec: $0.spec, resume: true) }
        back.forEach { $0.apply(.processStarted, source: "test", force: .idle) }
        let after = store(back)
        XCTAssertFalse(after.isPhoneModeOn)
        back.forEach { after.returnToDesk($0) }
        after.settleDesk()

        XCTAssertEqual(after.naibWatches[api.id], "tell @web")
        XCTAssertEqual(after.naibBrain.repeatWatches[web.id], "relay it")
        XCTAssertEqual(back[2].delegation?.scope, .count(3))
        XCTAssertEqual(back[2].delegation?.note, "prefer pnpm")
        XCTAssertEqual(back[0].delegation?.scope, .phoneMode)
        XCTAssertEqual(try XCTUnwrap(back[0].facts.prompt?.at).timeIntervalSince(asked), 0, accuracy: 1)
        XCTAssertTrue(after.isPhoneModeOn)
        XCTAssertTrue(after.phoneModeCameBack, "the sidebar says it is on")
        XCTAssertEqual(try XCTUnwrap(after.phoneModeSince).timeIntervalSince(since), 0, accuracy: 1)

        let notes = after.naibDigest.events.filter { if case .restored = $0.kind { return true } else { return false } }.map(\.line)
        XCTAssertEqual(notes.count, 1)
        let note = notes.first ?? ""
        for part in ["Phone Mode is still on", "you still watch @api, @web", "you still handle @db", "cut off the current turn of @api",
                     "plan task a was running on @api", "1 update from before the restart"] {
            XCTAssertTrue(note.contains(part), "\(part) missing: \(note)")
        }
        let message = after.naibDigest.take(at: Date()) ?? ""
        XCTAssertTrue(message.contains("(10m ago) @web finished: Page done."), message)

        after.setPhoneMode(false)
        XCTAssertFalse(after.phoneModeCameBack)
    }

    func testARestartWithNothingHeldDoesNotWakeNaib() {
        let api = agent("api"), naib = agent("naib", naib: true)
        let before = store([api, naib])
        api.facts.note(.done, "All done")
        before.saveDesk(waiting: true)
        let after = store([api, naib])
        after.returnToDesk(api)
        after.returnToDesk(naib)
        after.settleDesk()
        XCTAssertTrue(after.naibDigest.isEmpty)
        XCTAssertNil(after.naibBrain.returning)
    }

    func testAnAgentThatDoesNotComeBackIsNotForgottenSilently() {
        let api = agent("api"), naib = agent("naib", naib: true)
        let before = store([api, naib])
        before.naibWatches[api.id] = "next"
        before.saveDesk(waiting: true)
        let after = store([naib])
        after.returnToDesk(naib)
        after.saveDesk(waiting: true)
        XCTAssertEqual(NaibBrain(directory: directory).returning?.seats?[api.id.uuidString]?.watch, "next", "kept until everyone is back")
        after.settleDesk()
        XCTAssertTrue(after.naibDigest.events.last?.line.contains("1 maker you watched or handled did not come back") == true)
    }

    func testAnAgentHeldBackByItsOldCopyKeepsItsWatchUntilItReturns() {
        let api = agent("api"), naib = agent("naib", naib: true)
        let before = store([api, naib])
        before.naibWatches[api.id] = "next"
        before.saveDesk(waiting: true)

        let after = store([naib])
        after.restoration.load([api.spec], unreadable: [])
        after.restoration.isUnderWay = false
        after.returnToDesk(naib)
        after.settleDesk()
        XCTAssertTrue(after.naibDigest.isEmpty, "it isn't lost, so there is nothing to say yet")

        after.restoration.arrived(api.id)
        after.returnToDesk(api)
        after.settleDesk()
        XCTAssertEqual(after.naibWatches[api.id], "next")
        XCTAssertTrue(after.naibDigest.events.last?.line.contains("you still watch @api") == true)
        XCTAssertNil(after.naibBrain.returning)
    }

    // MARK: - Digest

    func testUrgentNewsIsNeverDroppedForOrdinaryNews() {
        var digest = NaibDigest()
        digest.add(NaibEvent(label: "db", kind: .needsYou("Bash: ls", note: nil)))
        for index in 0..<(NaibDigest.cap + 5) { digest.add(NaibEvent(label: "a\(index)", kind: .finished("x")), pace: .gather) }
        XCTAssertEqual(digest.events.count, NaibDigest.cap)
        XCTAssertEqual(digest.events.first?.label, "db")
    }

    func testAFinishWaitsForItsDiffButNotForLong() {
        var digest = NaibDigest()
        let start = Date(), reading = UUID()
        digest.add(NaibEvent(label: "api", kind: .finished("Done.")), pace: .soon, reading: reading, at: start)
        XCTAssertFalse(digest.isDue(at: start.addingTimeInterval(1.5)))
        XCTAssertNil(digest.take(at: start.addingTimeInterval(1.5)))
        var late = digest
        XCTAssertTrue(late.take(at: start.addingTimeInterval(2.1))?.contains("diff not read (git was slow)") == true)
        digest.settle(reading, fact: "+3 −1 · 1 file")
        XCTAssertTrue(digest.isDue(at: start.addingTimeInterval(1.5)))
        XCTAssertEqual(digest.take(at: start.addingTimeInterval(1.5)), "Sandtrout: @api finished: Done. [+3 −1 · 1 file]")
    }

    // MARK: - Watches

    func testAMessageSentMidTurnIsWatchedThroughTheTurnThatAnswersIt() {
        let api = agent("api"), naib = agent("naib", naib: true)
        let store = store([api, naib])
        api.apply(.processStarted, source: "test", force: .working)
        var request = ControlRequest(cmd: .send)
        request.target = "api"
        request.text = "also add paging"
        ControlHandler(store: store, caller: .session(naib.id.uuidString)).handle(request) { _ in }

        api.lastReply = "Added /orders."
        store.reportToNaib(api, from: .working)
        XCTAssertTrue(store.naibDigest.isEmpty, "still working")
        api.apply(.processStarted, source: "test", force: .idle)
        XCTAssertNotNil(store.naibWatches[api.id], "that turn may not have been the answer")
        api.apply(.processStarted, source: "test", force: .working)
        api.lastReply = "Added paging."
        api.apply(.processStarted, source: "test", force: .idle)
        XCTAssertEqual(store.naibDigest.events.map(\.line), ["@api finished: Added /orders.", "@api finished: Added paging."])
        XCTAssertNil(store.naibWatches[api.id])
    }

    func testWatchingAnIdleAgentSaysItMayHaveFinishedAlready() {
        let api = agent("api")
        let store = store([api])
        api.facts.note(.done, "Added /orders")
        XCTAssertTrue(store.watchCaveat(api).contains("It isn't working now"))
        XCTAssertTrue(store.watchCaveat(api).contains("Added /orders"))
        api.apply(.processStarted, source: "test", force: .working)
        XCTAssertEqual(store.watchCaveat(api), "")
    }

    // MARK: - Its own background job

    func testAnAgentWaitingOnItsOwnJobIsNotFinished() throws {
        let api = agent("api"), naib = agent("naib", naib: true)
        let store = store([api, naib])
        _ = try store.planCommand(["action": "add", "tasks": [["id": "a", "title": "A", "owner": "api"]]]).get()
        store.naibWatches[api.id] = "next"
        func hook(_ json: [String: Any]) { store.applyHook(source: "claude", session: api, json: json, sentAt: nil) }
        hook(["hook_event_name": "UserPromptSubmit", "prompt": "Message from @naib (Claude Code, via Sandtrout): run the suite"])
        hook(["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": ["command": "npm test", "run_in_background": true],
              "tool_response": ["stdout": "", "stderr": "", "backgroundTaskId": "b7"]])
        hook(["hook_event_name": "Stop", "last_assistant_message": "The suite is running; I'll report when it ends."])
        XCTAssertEqual(api.state, .idle)
        XCTAssertTrue(store.naibDigest.isEmpty, "\(store.naibDigest.events.map(\.line))")
        XCTAssertEqual(store.naibWatches[api.id], "next")
        XCTAssertEqual(store.naibBrain.plan.task("a")?.status, .running)

        api.backgroundShells = 1
        store.checkOwnJob(api, since: api.stateChangedAt, now: api.stateChangedAt.addingTimeInterval(600))
        XCTAssertTrue(store.naibDigest.events.last?.line.contains("its turn ended 10 min ago, but a job it started in the background still runs: npm test") == true)
        store.naibDigest = NaibDigest()

        hook(["hook_event_name": "UserPromptSubmit",
              "prompt": "<task-notification>\n<task-id>b7</task-id>\n<summary>Background command completed</summary>\n</task-notification>"])
        hook(["hook_event_name": "Stop", "last_assistant_message": "All 40 pass.\nTASK a: done"])
        XCTAssertEqual(store.naibBrain.plan.task("a")?.status, .done)
        XCTAssertTrue(store.naibDigest.events.contains { $0.line.hasPrefix("@api finished: All 40 pass.") })
    }

    func testADevServerIsNotAJobToWaitFor() {
        let api = agent("api")
        let store = store([api])
        api.backgroundJobs["b1"] = BackgroundJob(what: "npm run dev", startedAt: Date())
        XCTAssertNotNil(store.ownJob(api))
        api.ports = [5173]
        XCTAssertNil(store.ownJob(api))
        api.ports = []
        XCTAssertNil(store.ownJob(api, now: Date().addingTimeInterval(60)), "nothing of it runs any more")
    }

    // MARK: - A fresh conversation

    func testNaibStartsOverByConversationSizeAndOnlyWhenTheUserIsQuiet() {
        let naib = agent("naib", naib: true)
        let store = store([naib])
        let now = Date()
        naib.usage.contextPercent = 13
        naib.usage.contextTokens = 130_000
        XCTAssertTrue(store.naibShouldStartOver(naib, now: now), "13% of a million is still a long conversation")
        store.naibBrain.userWords.spoke("is the build green?", at: now.addingTimeInterval(-60))
        XCTAssertFalse(store.naibShouldStartOver(naib, now: now), "they are talking")
        store.naibBrain.userWords.answered("Yes, on @api's branch.")
        XCTAssertTrue(store.naibShouldStartOver(naib, now: now.addingTimeInterval(SessionStore.naibQuietBeforeClear)))
        naib.usage.contextTokens = 90_000
        XCTAssertFalse(store.naibShouldStartOver(naib, now: now.addingTimeInterval(3600)))

        let carried = store.naibCarryOver()
        XCTAssertTrue(carried.contains("The user last wrote: \"is the build green?\"."), carried)
        XCTAssertTrue(carried.contains("You answered: \"Yes, on @api's branch.\"."), carried)
    }

    // MARK: - Fixture

    private func store(_ sessions: [TerminalSession]) -> SessionStore {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        store.naibBrain = NaibBrain(directory: directory)
        store.readFinishDiff = { _ in nil }
        sessions.forEach { $0.store = store }
        return store
    }

    private func agent(_ label: String, naib: Bool = false) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas")
        if naib { spec.naib = true }
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "test", force: .idle)
        return session
    }
}
