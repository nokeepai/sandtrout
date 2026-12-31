import XCTest
@testable import Sandtrout

@MainActor
final class SubagentTests: XCTestCase {
    private func family(_ state: AgentState = .idle) -> MessagingFixture {
        let f = MessagingFixture([("lead", .idle), ("child", state), ("other", .idle)])
        f["child"].spec.delegatedBy = Delegator(session: f["lead"].id, label: "lead", depth: 1)
        f["child"].spec.show = .subagent
        return f
    }

    func testCrossCLIInheritsThePermissionCeilingButNotTheAccountOrModel() throws {
        let f = family(), lead = f["lead"]
        lead.spec.account = "work"
        lead.spec.options = AgentOptions(mode: .plan, model: "opus")
        var request = try mcpToolRequest("start_agent", ["kind": "codex", "task": "review", "helpers": 3],
                                         sessionID: nil, cwd: "/", selfKind: "claude").get()
        XCTAssertEqual(request.helpers, 3)
        let child = try XCTUnwrap(lead.helperSpec(request, kind: .codex, task: "review", whereTo: .mac))
        XCTAssertTrue(child.isSubagent)
        XCTAssertNil(child.account)
        XCTAssertEqual(child.options, AgentOptions(mode: .plan))
        XCTAssertEqual(child.delegatedBy?.session, lead.id)
        request.show = "terminal"
        let tile = try XCTUnwrap(lead.helperSpec(request, kind: .claude, task: "review", whereTo: .mac))
        XCTAssertFalse(tile.isSubagent)
        XCTAssertEqual(tile.account, "work")
        XCTAssertEqual(tile.options, lead.spec.options)
        request.show = "other"
        XCTAssertNil(lead.helperSpec(request, kind: .agy, task: "review", whereTo: .mac))
    }

    func testOldDelegatedSpecsStayTerminals() throws {
        var spec = family()["child"].spec
        let decoder = JSONDecoder()
        for show in [HelperPresentation.subagent, .terminal] {
            spec.show = show
            let saved = try JSONEncoder().encode(spec)
            XCTAssertEqual(try decoder.decode(LaunchSpec.self, from: saved).isSubagent, show == .subagent)
        }
        spec.show = nil
        let old = try decoder.decode(LaunchSpec.self, from: JSONEncoder().encode(spec))
        XCTAssertNotNil(old.delegatedBy)
        XCTAssertFalse(old.isSubagent)
    }

    func testNoTileShelfOrSelectionEvenDuringRestore() {
        let f = family(), child = f["child"]
        for layout in LayoutMode.allCases {
            let store = SessionStore(previewSessions: [child, f["lead"]], previewLayout: layout)
            var arrangements = 0
            store.onArrangementChange = { arrangements += 1 }
            store.select(child)
            store.sessionSurfaceReplaced(child)
            XCTAssertEqual(arrangements, 0)
            XCTAssertTrue(store.inspectedHelper === child)
            XCTAssertEqual(store.selectedID, f["lead"].id)
            XCTAssertEqual(store.visibleIDs, [f["lead"].id])
            XCTAssertEqual(store.navigationOrder.map(\.id), [f["lead"].id])
            store.setMinimized(child, true)
            XCTAssertTrue(ShelfButton.parked(store).isEmpty)
            store.restoration.load([child.spec, f["lead"].spec], unreadable: [])
            store.restoration.marks.selected = child.id
            XCTAssertEqual(store.restoration.firstOnScreen, f["lead"].id)
        }
    }

    func testRestoreAndRestartNeverMountTheHiddenSurface() {
        let f = MessagingFixture([("lead", .idle)])
        var spec = LaunchSpec(label: "worker", kind: .codex, cwd: "/workspace/atlas")
        spec.delegatedBy = Delegator(session: f["lead"].id, label: "lead")
        spec.show = .subagent
        spec.asleep = true
        f.store.onSurfaceChange = { _ in XCTFail("mounted a tile") }
        f.store.onArrangementChange = { XCTFail("changed the layout") }
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let child = f.store.createRestored(PreparedSessionLaunch(spec: spec, config: nil, error: nil))
        f.store.sessionSurfaceReplaced(child)
        XCTAssertEqual(f.store.visibleIDs, [f["lead"].id])
        XCTAssertTrue(f.store.selected === f["lead"])
    }

    func testOpeningAndReturningTheSameSession() {
        let f = family(), child = f["child"]
        var mounted: [UUID] = [], removed: [UUID] = []
        f.store.onSurfaceChange = { mounted.append($0.id) }
        f.store.onRemove = { removed.append($0.id) }
        f.store.openTerminal(child)
        XCTAssertEqual(mounted, [child.id])
        XCTAssertTrue(f.store.visibleIDs.contains(child.id))
        XCTAssertTrue(f.store.selected === child)
        f.store.presentHelper(child, as: .subagent)
        XCTAssertEqual(removed, [child.id])
        XCTAssertFalse(f.store.visibleIDs.contains(child.id))
        XCTAssertTrue(f.store.selected === f["lead"])
        XCTAssertEqual(child.spec.delegatedBy?.session, f["lead"].id)
    }

    func testParallelStartsSpendOneYesAndAskAgainForAnExtra() {
        let f = family(), lead = f["lead"]
        var spec = LaunchSpec(label: "worker", kind: .codex, cwd: "/workspace/atlas")
        spec.options = AgentOptions(mode: .plan, model: "astra")
        let terms = LocalHelperTerms(parent: lead, spec: spec, worktree: true)
        var questions: [(Bool) -> Void] = [], started = 0
        f.store.confirmHandler = { title, message, answer in
            if questions.isEmpty {
                XCTAssertTrue(title.contains("2 Codex"))
                XCTAssertTrue(message.contains("Astra") && message.contains("Plan") && message.contains("atlas"))
            }
            questions.append(answer)
        }
        for i in 1...3 {
            let ask = HelperStart(parent: lead, title: "Start Codex?", place: terms.place, task: "part \(i)", folder: spec.cwd,
                                  key: "part-\(i)", call: nil, whereTo: .mac, helpers: i == 1 ? 2 : nil, localTerms: terms)
            f.store.askToStartHelper(ask, reply: { _ in }) { permit, reply in
                XCTAssertEqual(permit, .local)
                started += 1
                reply(.success())
            }
        }
        XCTAssertEqual(questions.count, 1)
        questions.first?(true)
        XCTAssertEqual(started, 2)
        XCTAssertEqual(questions.count, 2)
        questions.last?(false)
        XCTAssertEqual(started, 2)
    }

    func testUnusedApprovalCannotCrossTermsOrJobs() {
        let f = family(), lead = f["lead"]
        func terms(_ kind: SessionKind = .codex, folder: String = "/a", mode: PermissionMode = .plan,
                   model: String = "astra", own: Bool = true) -> LocalHelperTerms {
            var spec = LaunchSpec(label: "worker", kind: kind, cwd: folder)
            spec.options = AgentOptions(mode: mode, model: model)
            return LocalHelperTerms(parent: lead, spec: spec, worktree: own)
        }
        var grants = LocalHelperGrants()
        grants.allow(2, for: terms())
        XCTAssertTrue(grants.take(terms()))
        XCTAssertFalse(grants.take(terms(.agy)))
        XCTAssertFalse(grants.take(terms(folder: "/b")))
        XCTAssertFalse(grants.take(terms(mode: .fullAccess)))
        XCTAssertFalse(grants.take(terms(model: "other")))
        XCTAssertFalse(grants.take(terms(own: false)))
        lead.turnLog.began()
        XCTAssertFalse(grants.take(terms()))
    }

    func testOwnInterruptCloseAndRefusalForAnotherAgent() throws {
        let f = family(.working), child = f["child"]
        child.spec.worktreeBranch = "ht/child"
        func perform(_ caller: String, stop: Bool) throws -> ControlResponse? {
            let request = try mcpToolRequest("close_terminal", ["terminal": "child", "stop_only": stop],
                                             sessionID: nil, cwd: "/", selfKind: "claude").get()
            let box = ReplyBox()
            ControlHandler(store: f.store, caller: .session(f[caller].id.uuidString)).handle(request, reply: box.add)
            return box.all.first
        }
        XCTAssertEqual(try perform("other", stop: true)?.ok, false)
        XCTAssertEqual(try perform("other", stop: false)?.ok, false)
        XCTAssertEqual(try perform("lead", stop: true)?.ok, true)
        XCTAssertTrue(f.store.find("child") === child)
        XCTAssertTrue(CloseRisk.of(f["lead"], work: .safe).kinds.contains(.subagents))
        let text = try XCTUnwrap(perform("lead", stop: false)?.text)
        XCTAssertTrue(text.contains("ht/child") && text.contains(child.spec.workPath))
        XCTAssertNil(f.store.find("child"))
    }

    func testOnlyParentCanReachHiddenSession() {
        let f = family()
        func resolve(_ label: String) -> TerminalSession? {
            ControlHandler(store: f.store, caller: .session(f[label].id.uuidString)).resolve("child")
        }
        XCTAssertTrue(resolve("lead") === f["child"])
        XCTAssertNil(resolve("other"))
        XCTAssertNotNil(f.wait(for: "child", as: f["other"]).error)
        XCTAssertNotNil(f.send("hello", to: "child", from: f["other"]).error)
    }

    func testRefusesGrandchildDelegationBeforeAskingOrQueuing() {
        let f = family()
        f["child"].spec.delegatedBy?.depth = Delegator.deepest
        f.store.confirmHandler = { _, _, _ in XCTFail("should not ask") }
        var request = ControlRequest(cmd: .new)
        request.kind = "agy"
        request.text = "one more"
        let box = ReplyBox()
        ControlHandler(store: f.store, caller: .session(f["child"].id.uuidString)).handle(request, reply: box.add)
        XCTAssertTrue(box.all.first?.error?.contains("levels deep") == true)
        XCTAssertTrue(f.store.queuedHelpers.isEmpty)
    }

    func testAttentionAndApprovalShortcutsReachTheInspector() {
        let f = family(.needsInput("Allow edit?"))
        XCTAssertEqual(f.store.attentionCount, 1)
        XCTAssertEqual(f.store.waitingSessions.map(\.id), [f["child"].id])
        f.store.selectNextNeedingAttention()
        XCTAssertTrue(f.store.answerTarget === f["child"])
        XCTAssertTrue(f.store.inspectedHelper === f["child"])
        XCTAssertTrue(f.store.selected === f["lead"])
        f["child"].apply(.processStarted, source: "test", force: .idle)
        f["child"].signInNeeded = true
        XCTAssertEqual(f["child"].helperPhase, .waiting)
        XCTAssertEqual(f.store.attentionCount, 1)
    }

    func testOnlyDeliveredQuietHelpersSleepAndMessagesWakeThem() {
        let f = family(), child = f["child"]
        child.summary = "Finished"
        let turn = child.turnLog.number
        func sleep() { f.store.sleepReportedHelper(child, turn: turn) }
        sleep()
        XCTAssertFalse(child.isAsleep)
        child.spec.delegatedBy?.reported = true
        child.delegatedReport.awaitingDelivery = "m1"
        sleep()
        XCTAssertFalse(child.isAsleep)
        child.delegatedReport.awaitingDelivery = nil
        child.backgroundShells = 1
        sleep()
        XCTAssertFalse(child.isAsleep)
        child.backgroundShells = 0
        sleep()
        XCTAssertTrue(child.isAsleep)
        XCTAssertTrue(child.post("Follow up", from: nil).accepted)
        XCTAssertFalse(child.isAsleep)
    }

    func testAParentStaysAwakeWhileItsHelperWorks() {
        for (state, sleeps) in [(AgentState.working, false), (.idle, true)] {
            let f = family(state), lead = f["lead"]
            lead.summary = "Waiting for the helper"
            XCTAssertEqual(f.store.canSleep(lead), sleeps, "\(state)")
        }
        let f = family(), lead = f["lead"]
        lead.summary = "Waiting for the result"
        f["child"].delegatedReport.isDue = true
        XCTAssertFalse(f.store.canSleep(lead), "its result is on the way")
    }

    func testAMessageThatWasRefusedNoLongerKeepsTheHelperAwake() {
        let f = family(), child = f["child"]
        child.spec.delegatedBy?.reported = true
        let message = AgentMessage(text: "Done", from: MessageSender(child))
        child.delegatedReport.awaitingDelivery = message.id
        f.store.messageOutcome(message, to: f["lead"], .queued)
        XCTAssertEqual(child.delegatedReport.awaitingDelivery, message.id)
        f.store.messageOutcome(message, to: f["lead"], .dropped("it was closed"))
        XCTAssertNil(child.delegatedReport.awaitingDelivery)
    }

    func testAHelperAsleepBeforeItsResultIsNotDone() {
        let f = family(), child = f["child"]
        child.summary = "Half way"
        child.fallAsleep()
        XCTAssertEqual(child.helperPhase, .asleep)
        XCTAssertFalse(child.helperPhase.busy)
        child.startsByItself = true
        XCTAssertEqual(child.helperPhase, .queued)
        child.startsByItself = false
        child.spec.delegatedBy?.reported = true
        XCTAssertEqual(child.helperPhase, .done)
    }

    func testAHelpersBrowserIsListedOnItsOwn() {
        let f = family()
        var spec = LaunchSpec(label: "page", kind: .browser, cwd: "/")
        spec.owner = f["child"].id
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let page = TerminalSession(spec: spec, resume: false)
        let sessions = [f["lead"], f["child"], page]
        XCTAssertEqual(SidebarGroups(sessions: sessions, projects: []).looseBrowsers.map(\.id), [page.id])
    }

    func testALaunchHeldForRoomAnswersOnceAndGoesOn() async {
        let f = family()
        let finished = expectation(description: "went on")
        let held = await f.store.answerOnceHeld { onHeld in
            onHeld("memory is short")
            await Task.yield()
            finished.fulfill()
            return .success(text: "started")
        }
        XCTAssertEqual(held.text?.hasPrefix("queued: memory is short"), true)
        await fulfillment(of: [finished], timeout: 5)
        let free = await f.store.answerOnceHeld { _ in .success(text: "started") }
        XCTAssertEqual(free.text, "started")
    }
}
