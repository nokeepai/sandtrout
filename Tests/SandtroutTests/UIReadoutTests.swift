import XCTest
@testable import Sandtrout

/// The data behind the standup, receipts, machine and worktree surfaces.
@MainActor
final class UIReadoutTests: XCTestCase {
    private func agent(_ label: String, state: AgentState) -> TerminalSession {
        let session = TerminalSession(spec: LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas"), resume: false)
        session.apply(.processStarted, source: "test", force: state)
        return session
    }

    // MARK: - Local jobs

    func testLocalJobQueueShowsOrderAndFreshPositionsWithoutRunningAnything() throws {
        var queue = HeavyQueue(capacity: 2)
        let a = UUID(), b = UUID()
        let start = Date(timeIntervalSince1970: 100)
        var grants = 0
        queue.acquire(31, job: .init(label: "a", command: "npm test", session: a)) { grants += 1 }
        queue.acquire(32, job: .init(label: "b", command: "node", session: b)) { grants += 1 }
        queue.acquire(33, job: .init(label: "a", command: "python3 -B script", since: start, session: a)) { grants += 1 }
        queue.acquire(34, job: .init(label: "b", command: nil, since: start, session: b)) { grants += 1 }
        queue.setLimit(.init(slots: 1))
        let board = queue.board
        XCTAssertEqual(board.entries.map(\.id), [31, 32, 33, 34])
        XCTAssertEqual(board.entries.map(\.status), ["Running", "Running", "Next", "#2"])
        XCTAssertEqual(board.entries.map(\.program), ["npm", "node", "python3", "Job"])
        XCTAssertTrue(board.note.contains("1 slot"))
        XCTAssertEqual(board.waiting, 2)
        XCTAssertEqual(grants, 2)
        let message = board.update(for: b, now: start.addingTimeInterval(200))
        XCTAssertTrue(message.contains("waiting 3 min (1 ahead)"))
        XCTAssertFalse(message.contains("@a"))
        XCTAssertFalse(message.contains("python3"))
        XCTAssertEqual(board.update(for: UUID()), "")
        queue.release(31)
        XCTAssertEqual(grants, 2)
        queue.release(32)
        XCTAssertEqual(grants, 3)
        XCTAssertEqual(queue.board.entries.map(\.status), ["Running", "Next"])
        queue.reap { $0 == 34 }
        XCTAssertEqual(grants, 4)
        XCTAssertEqual(queue.board.entries.map(\.id), [34])
        queue.release(34)
        XCTAssertTrue(queue.board.entries.isEmpty)
    }

    func testOverdueStartStopsLookingQueuedAndDoesNotOpenAnExtraSlot() {
        var queue = HeavyQueue(capacity: 1)
        var grants: [pid_t] = []
        for id: pid_t in [31, 32, 33] { queue.acquire(id) { grants.append(id) } }
        queue.startedAfterTimeout(32)
        queue.startedAfterTimeout(32)
        queue.startedAfterTimeout(99)
        XCTAssertEqual(grants, [31, 32])
        XCTAssertEqual(queue.board.entries.map(\.status), ["Running", "Running", "Next"])
        XCTAssertEqual(queue.waiting, 1)
        XCTAssertNil(queue.place(of: 32))
        queue.release(31)
        XCTAssertEqual(grants, [31, 32])
        queue.release(32)
        XCTAssertEqual(grants, [31, 32, 33])
    }

    func testLocalJobReadoutDoesNotPairOwnersByNameOrShowArguments() {
        var queue = HeavyQueue(capacity: 1)
        let previous = UUID(), current = UUID()
        queue.acquire(51, job: .init(label: "build", command: "/opt/bin/swift build", session: previous)) {}
        queue.acquire(52, job: .init(label: "build", command: "FLAG=value", session: current)) {}
        queue.acquire(53, ancestors: [51], job: .init(label: "nested", command: "cc")) {}
        queue.acquire(52, job: .init(label: "other", command: "echo")) {}
        let board = queue.board
        XCTAssertEqual(board.entries.map(\.program), ["swift", "Job"])
        XCTAssertTrue(board.update(for: previous).contains("running"))
        XCTAssertFalse(board.update(for: previous).contains("waiting"))
        XCTAssertTrue(board.update(for: current).contains("(next)"))
        XCTAssertFalse(board.update(for: current).contains("running"))
        XCTAssertEqual(board.entries.count, 2)
    }

    func testQueueEstimatesComeFromTheOwnerExpireAndNeverStartAJob() throws {
        let a = UUID(), b = UUID()
        var queue = HeavyQueue(capacity: 1)
        var grants = 0
        queue.acquire(71, job: .init(label: "one", command: "python3 private", session: a)) { grants += 1 }
        queue.acquire(72, job: .init(label: "two", command: "swift", session: b)) { grants += 1 }
        let ref = try XCTUnwrap(queue.board.entries.first?.reference)
        XCTAssertNil(queue.board.entries.last?.reference)
        XCTAssertTrue(queue.board.update(for: a).contains(ref.uuidString))
        XCTAssertFalse(queue.board.update(for: a).contains("private"))
        XCTAssertFalse(queue.board.update(for: b).contains(ref.uuidString))
        let now = Date()
        XCTAssertFalse(queue.estimate(session: b, reference: ref, minutes: 4))
        XCTAssertFalse(queue.estimate(session: a, reference: ref, minutes: -1))
        XCTAssertFalse(queue.estimate(session: a, reference: ref, minutes: Int.max))
        XCTAssertTrue(queue.estimate(session: a, reference: ref, minutes: 4, now: now))
        let minute = now.addingTimeInterval(61)
        XCTAssertTrue(queue.place(of: 72, now: minute)?.contains("about 3 min left") == true)
        XCTAssertTrue(queue.board.update(for: b, now: minute).contains("about 3 min left"))
        XCTAssertFalse(queue.board.update(for: b, now: now.addingTimeInterval(240)).contains("min left"))
        XCTAssertTrue(queue.estimate(session: a, reference: ref, minutes: 0))
        XCTAssertNil(queue.board.entries.first?.estimate)
        XCTAssertEqual(grants, 1)
        XCTAssertEqual(queue.waiting, 1)
        queue.release(71)
        queue.release(72)
        queue.acquire(71, job: .init(label: "one", command: "python3", session: a)) { grants += 1 }
        XCTAssertNotEqual(queue.board.entries.first?.reference, ref)
        XCTAssertFalse(queue.estimate(session: a, reference: ref, minutes: 2))
    }

    func testStatusAcceptsAnOptionalJobEstimateOnlyAsAPair() throws {
        func status(_ fields: [String: Any]) throws -> ControlRequest {
            try mcpToolRequest("set_status", fields, sessionID: nil, cwd: "/", selfKind: nil).get()
        }
        XCTAssertNil(try status(["text": "Testing"]).minutesLeft)
        let ref = UUID().uuidString
        let estimate = try status(["text": "Running tests", "job_ref": ref, "minutes_left": 9])
        XCTAssertEqual(estimate.jobRef, ref)
        XCTAssertEqual(estimate.minutesLeft, 9)
        XCTAssertThrowsError(try status(["text": "", "minutes_left": 3]))
        XCTAssertThrowsError(try status(["text": "", "job_ref": ref]))
        XCTAssertThrowsError(try status(["text": "", "job_ref": ref, "minutes_left": 1441]))
        XCTAssertThrowsError(try status(["text": "", "job_ref": "other", "minutes_left": 5]))
        XCTAssertEqual(try status(["text": "ok", "job_ref": ref, "minutes_left": 0]).minutesLeft, 0)
    }

    // MARK: - Standup

    func testStandupOrdersNeedsYouFailedWorkingDone() {
        let done = agent("done", state: .idle), working = agent("working", state: .working)
        let failed = agent("failed", state: .failed("hook crashed")), waiting = agent("waiting", state: .needsInput("Allow Bash?"))
        let exited = agent("exited", state: .exited(1))
        waiting.pendingRequest = "pnpm test"
        working.tasks = TaskProgress(subjects: ["a": "A", "b": "B"], completed: ["a"], order: ["a", "b"])
        working.usage = UsageSnapshot(costUSD: 1.5, contextPercent: 10, model: "Opus")
        let store = SessionStore(previewSessions: [done, working, failed, waiting, exited], previewLayout: .grid)

        let rows = store.standupRows()
        XCTAssertEqual(rows.map(\.label), ["waiting", "failed", "exited", "working", "done"])
        XCTAssertEqual(rows[0].blocker, "pnpm test")
        XCTAssertEqual(rows[1].blocker, "hook crashed")
        XCTAssertEqual(rows[2].blocker, "Exited with code 1")
        XCTAssertEqual(rows[3].todosDone, 1)
        XCTAssertEqual(rows[3].todosTotal, 2)
        XCTAssertEqual(rows[3].currentTodo, "B")
        XCTAssertEqual(rows[3].cost, 1.5)
        XCTAssertNil(rows[4].blocker)
    }

    func testDelegatedApprovalOnlyAsksTheOwnerOnceItComesBack() throws {
        let waiting = agent("api", state: .needsInput("Allow Bash?"))
        waiting.delegation = Delegation(scope: .turn, note: "prefer pnpm", toldAt: .now)
        let store = SessionStore(previewSessions: [waiting], previewLayout: .focus)
        let row = try XCTUnwrap(store.standupRows().first)
        XCTAssertEqual(row.group, .withNaib)
        XCTAssertEqual(TileHeaderSnapshot(session: waiting).statusWord, "With Naib")
        XCTAssertFalse(row.needsFollowUp)
        waiting.delegation?.toldAt = nil
        XCTAssertEqual(TileHeaderSnapshot(session: waiting).statusWord, "Needs you")
        let returned = try XCTUnwrap(store.standupRows().first)
        XCTAssertEqual(returned.group, .needsYou)
        XCTAssertTrue(returned.needsFollowUp)
    }

    func testCatchUpIsSearchableAndNeverCallsABackgroundJobDone() throws {
        let f = MessagingFixture([("design", .idle), ("api", .idle)])
        let a = f["design"], b = f["api"]
        a.finishedUnseen = true
        a.summary = "A turn ended"
        a.backgroundJobs["task"] = BackgroundJob(what: "Testing the interface", startedAt: Date().addingTimeInterval(1))
        _ = f.store.createGroup("website", of: [a, b])
        b.summary = "Ready to see"
        b.readyForReview = true
        let rows = f.store.standupRows()
        let job = try XCTUnwrap(rows.first(where: { $0.label == "design" }))
        XCTAssertEqual(job.group, .working)
        XCTAssertTrue(job.matches("#website"))
        XCTAssertTrue(job.matches("ATLAS"))
        XCTAssertTrue(job.matches("interface"))
        XCTAssertFalse(job.matches("irrelevant"))
        XCTAssertFalse(TileHeaderSnapshot(session: a).finished)
        XCTAssertEqual(a.statusWord, "Running")
        XCTAssertTrue(rows.contains { $0.label == "api" && $0.needsFollowUp && $0.doing == b.summary })
        XCTAssertNil(a.pendingWork(now: Date().addingTimeInterval(90)))
        a.ports = [8001]
        XCTAssertEqual(a.statusWord, "Done")
    }

    func testStandupSharesProbesOnlyForMatchingRootsAndBases() {
        let probes: [SessionStore.GitProbe] = [
            (UUID(), "/one", nil), (UUID(), "/one", nil), (UUID(), "/one", "main"), (UUID(), "/two", nil)]
        let sets = SessionStore.standupTargets(probes)
        XCTAssertEqual(sets.count, 3)
        XCTAssertEqual(sets.values.map(\.count).sorted(), [1, 1, 2])
    }

    func testACloudAgentsRowShowsNoDiffOfThisMacsCopy() {
        var spec = LaunchSpec(label: "far", kind: .claude, cwd: "/workspace/atlas")
        spec.cloud = true
        let far = TerminalSession(spec: spec, resume: false)
        far.diffStat = DiffStat(added: 3, removed: 1, files: 2)
        XCTAssertNil(SessionStore(previewSessions: [far], previewLayout: .focus).standupRows()[0].diff)
    }

    func testCrashLoopingCountsAsFailed() {
        let looping = agent("looping", state: .starting)
        let store = SessionStore(previewSessions: [looping], previewLayout: .focus)
        let now = Date()
        for _ in 0...StartupHealth.loopExits { store.startupHealth.sawExit(looping.id, startedAt: now, at: now) }
        let row = store.standupRows(now: now)[0]
        XCTAssertEqual(row.group, .failed)
        XCTAssertTrue(row.crashLooping)
        XCTAssertTrue(row.blocker?.hasPrefix("Crash-looping") == true)
    }

    func testStandupTextIsUnchangedByTheStructuredRows() {
        let working = agent("working", state: .working)
        let store = SessionStore(previewSessions: [working], previewLayout: .focus)
        let text = store.describeStandup([working], git: [working.id: (DiffStat(added: 3, removed: 1, files: 2), 4)], now: Date())
        XCTAssertTrue(text.contains("@working [claude] working"), text)
        XCTAssertTrue(text.contains("+3 −1 · 2 files · 4 uncommitted"), text)
    }

    // MARK: - Sent messages

    func testSentMessagesFollowTheirOutcomeAndStaySettled() async throws {
        let api = agent("api", state: .needsInput("Allow Bash?")), web = agent("web", state: .working)
        let store = SessionStore(previewSessions: [api, web], previewLayout: .grid)
        api.store = store
        let id = api.post("Message from @web (Claude Code, via Sandtrout): rebase please", from: MessageSender(web)).id
        XCTAssertEqual(store.sentMessages.entries(for: web.id).first?.outcome, .queued)
        XCTAssertEqual(store.sentMessages.entries(for: web.id).first?.messageID, id)
        XCTAssertEqual(store.sentMessages.entries(for: web.id).first?.preview, "rebase please")

        api.apply(.processStarted, source: "test", force: .idle)
        api.sendQueuedNow(at: 0)
        XCTAssertEqual(store.sentMessages.entries(for: web.id).first?.outcome, .queued, "typed, but Return isn't pressed yet")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(store.sentMessages.entries(for: web.id).first?.outcome, .delivered)
        // A late "still waiting" doesn't undo a delivery.
        store.sentMessages.update(id, .stillWaiting(.working))
        XCTAssertEqual(store.sentMessages.entries(for: web.id).first?.outcome, .delivered)
    }

    func testSentMessageLogIsBounded() {
        let log = SentMessageLog(), web = UUID()
        for index in 0..<(SentMessageLog.perSender + 5) {
            log.record(.init(messageID: "m\(index)", target: "api", preview: "", sentAt: Date(), outcome: .queued, updatedAt: Date()), from: web)
        }
        XCTAssertEqual(log.entries(for: web).count, SentMessageLog.perSender)
        XCTAssertEqual(log.entries(for: web).first?.messageID, "m5")
        // An evicted message's outcome finds nothing to change.
        log.update("m0", .delivered)
        XCTAssertFalse(log.entries(for: web).contains { $0.messageID == "m0" })
        for _ in 0..<(SentMessageLog.senders + 3) {
            log.record(.init(messageID: nil, target: "api", preview: "", sentAt: Date(), outcome: .delivered, updatedAt: Date()), from: UUID())
        }
        XCTAssertLessThanOrEqual(log.bySender.count, SentMessageLog.senders)
    }

    // MARK: - Worktree decisions

    func testJanitorDecisionsSayWhatAndWhy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let unmerged = WorkAtRisk(uncommitted: 0, unmerged: 2)
        let clean = WorkAtRisk(uncommitted: 0, unmerged: 0)
        XCTAssertEqual(WorktreeJanitor.decision(.init(inUse: true), usedBy: "x", now: now).text, "kept: in use by @x")
        XCTAssertEqual(WorktreeJanitor.decision(.init(dirty: true, risk: unmerged), now: now).text, "kept: uncommitted changes")
        let young = WorktreeJanitor.decision(.init(risk: unmerged, idleSince: now.addingTimeInterval(-86400)), now: now)
        XCTAssertEqual(young.kind, .kept)
        XCTAssertTrue(young.text.hasPrefix("kept: unmerged work (archives after 7 days, on "), young.text)
        XCTAssertEqual(WorktreeJanitor.decision(.init(risk: clean), now: now).text, "archives next pass: nothing left to lose")
        let old = WorktreeJanitor.decision(.init(risk: unmerged, idleSince: now.addingTimeInterval(-8 * 86400)), now: now)
        XCTAssertEqual(old.kind, .archives)
        XCTAssertEqual(WorktreeJanitor.decision(.init(lock: .held(42)), now: now).text, "kept: locked by running pid 42")
        let stale = WorktreeJanitor.decision(.init(lock: .stale(7), dirty: true), now: now)
        XCTAssertEqual(stale.text, "kept: uncommitted changes; stale lock (pid 7 gone) is cleared next pass")
    }

    func testRecentJanitorActionsKeepArchivesAndClearedLocks() {
        let line = { (text: String, ago: TimeInterval) in
            LoggedEvent(date: Date().addingTimeInterval(-ago), kind: "gc", session: nil, text: text, fields: [:])
        }
        let events = [line("kept ~/a: it has uncommitted work", 30), line("archived ~/b (nothing left to lose): done", 20),
                      line("unlocked ~/c: its lock's pid 9 is gone", 10)]
        let recent = WorktreeJanitor.recentActions(since: .distantPast, events: events)
        XCTAssertEqual(recent.map(\.text), ["lock cleared: ~/c: its lock's pid 9 is gone", "archived ~/b (nothing left to lose): done"])
    }

    // MARK: - Machine

    func testFootprintTrendReadsTheHourlyLines() {
        let reading = { (bytes: Double) in
            LoggedEvent(date: Date(), kind: "footprint", session: nil, text: "", fields: ["footprint": NSNumber(value: bytes)])
        }
        let trend = MachineReadout.trend([reading(Double(400 << 20)), reading(Double(900 << 20))], now: 1200 << 20)
        XCTAssertEqual(trend, MachineReadout.Trend(start: 400 << 20, peak: 1200 << 20, growing: true))
        XCTAssertNil(MachineReadout.trend([], now: 1))
    }
}
