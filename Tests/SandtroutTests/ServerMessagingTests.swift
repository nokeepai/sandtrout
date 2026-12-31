import XCTest
@testable import Sandtrout

/// Messages, tasks and turns of agents on the user's server, when the link or the server fails.
@MainActor
final class ServerMessagingTests: XCTestCase {
    nonisolated(unsafe) private var hints: UserDefaults!
    nonisolated(unsafe) private var suite = ""

    override func setUp() async throws {
        suite = "hints-\(UUID().uuidString)"
        hints = UserDefaults(suiteName: suite)
        PromptHints.defaults = hints
    }

    override func tearDown() async throws {
        PromptHints.defaults = .standard
        hints.removePersistentDomain(forName: suite)
        TerminalSessionFactory.surfaceOverride = nil
    }

    // MARK: - The empty prompt

    func testCodexsPlaceholderIsAnEmptyPromptButADraftThatBeginsLikeItIsNot() throws {
        try withCloudPane(kind: .codex) { f, _ in
            let api = f["api"], surface = f.surface("api")
            surface.screen = "› Ask Codex to do anything about the footer"
            XCTAssertEqual(api.post("one", from: nil).outcome, .queued)
            api.sendQueuedNow(at: 0)
            XCTAssertTrue(surface.typed.isEmpty)
            surface.screen = "› Ask Codex to do anything"
            api.sendQueuedNow(at: 0)
            XCTAssertEqual(surface.typed, ["one"])
        }
    }

    func testANewPlaceholderIsLearnedFromAFreshStartOnly() throws {
        try withCloudPane(kind: .codex) { f, _ in
            let api = f["api"], surface = f.surface("api"), start = Date()
            surface.screen = "› What shall we build"
            api.watchPromptHint(ScreenLook(surface), now: start)
            api.watchPromptHint(ScreenLook(surface), now: start.addingTimeInterval(5))
            XCTAssertFalse(api.remotePromptIsFree, "reattached: this may be somebody's draft")
            api.promptIsFresh(now: start)
            api.watchPromptHint(ScreenLook(surface), now: start.addingTimeInterval(3))
            XCTAssertFalse(api.remotePromptIsFree, "seen once")
            api.watchPromptHint(ScreenLook(surface), now: start.addingTimeInterval(6))
            XCTAssertTrue(api.remotePromptIsFree)
            XCTAssertFalse(PromptHints.knows("What shall we build", kind: .codex), "one start speaks for one maker")
            PromptHints.seenAtStart("What shall we build", kind: .codex)
            XCTAssertTrue(PromptHints.knows("What shall we build", kind: .codex))
            XCTAssertFalse(PromptHints.knows("What shall we build", kind: .claude))
        }
    }

    func testAnyDoubtEndsTheWatch() {
        let start = Date()
        func watch() -> PromptHintWatch { PromptHintWatch(startedAt: start, userEdits: 0) }
        var typedHere = watch()
        XCTAssertNil(typedHere.look("Do a thing", userEdits: 0, now: start))
        XCTAssertNil(typedHere.look("Do a thing", userEdits: 1, now: start.addingTimeInterval(5)))
        XCTAssertTrue(typedHere.isOver)
        var changed = watch()
        XCTAssertNil(changed.look("Fix the", userEdits: 0, now: start))
        XCTAssertNil(changed.look("Fix the build", userEdits: 0, now: start.addingTimeInterval(5)))
        XCTAssertTrue(changed.isOver)
        var late = watch()
        XCTAssertNil(late.look("Do a thing", userEdits: 0, now: start.addingTimeInterval(PromptHintWatch.window + 1)))
        XCTAssertTrue(late.isOver)
    }

    // MARK: - States, edit, resend

    func testTheStatesAUserReads() {
        XCTAssertEqual([MessageOutcome.queued, .delivered, .seen].map(\.receiptName), ["queued", "delivered", "read"])
    }

    func testAQueuedMessageCanBeTakenBackToEditButNotOverADraftOrFromAnotherAgent() {
        let f = MessagingFixture([("api", .working), ("web", .working)])
        let api = f["api"]
        _ = api.postLater("from web", from: MessageSender(f["web"]))
        _ = api.postLater("mine", from: nil)
        XCTAssertFalse(api.editQueued(at: 0))
        api.inspectorMessage.draft = "half written"
        XCTAssertFalse(api.editQueued(at: 1))
        api.inspectorMessage.draft = ""
        XCTAssertTrue(api.editQueued(at: 1))
        XCTAssertEqual(api.inspectorMessage.draft, "mine")
        XCTAssertEqual(api.pendingMessages, ["from web"])
    }

    func testAMessageRefusedByAChangedConversationCanBeResentToTheNewOneOnce() throws {
        try withCloudPane { f, marker in
            let api = f["api"], inspector = api.inspectorMessage
            try FileManager.default.removeItem(at: marker)
            inspector.draft = "Check the footer"
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            api.recordAgentSessionId("new-conversation")
            let refused = try XCTUnwrap(inspector.interrupted)
            inspector.draft = "something else"
            XCTAssertTrue(api.resendInterrupted(refused.id))
            XCTAssertFalse(api.resendInterrupted(refused.id))
            XCTAssertEqual(api.pendingMessages, ["Check the footer"])
            XCTAssertEqual(api.queue.first?.destination?.conversation, "new-conversation")
            XCTAssertEqual(inspector.draft, "something else")
            XCTAssertNil(inspector.interrupted)
        }
    }

    // MARK: - Telling the sender

    func testALongTurnIsSaidOnceAndNotAsAFailure() {
        let f = MessagingFixture([("api", .working), ("web", .working)])
        let api = f["api"], web = f["web"]
        _ = api.postLater("next", from: MessageSender(web))
        let late = Date().addingTimeInterval(TerminalSession.staleQueuedMessage + 1)
        for minute in 0..<5 { api.noticeStaleQueued(now: late.addingTimeInterval(Double(minute) * 60)) }
        let receipts = f.store.messageReceipts.pending[web.id] ?? []
        XCTAssertEqual(receipts.count, 1)
        XCTAssertTrue(receipts.first?.contains("still waiting: @api is working") == true, receipts.first ?? "")
        XCTAssertFalse(receipts.first?.contains("NOT delivered") == true)
    }

    func testWhatIsInTheWayIsSaidAfterTwoMinutesOfItAlsoLateInALongTurn() {
        let f = MessagingFixture([("api", .working), ("web", .working)])
        let api = f["api"], web = f["web"]
        _ = api.postLater("next", from: MessageSender(web))
        let late = Date().addingTimeInterval(1800)
        api.noticeStaleQueued(now: late)
        api.apply(.processStarted, source: "test", force: .needsInput("Allow Bash?"))
        api.noticeStaleQueued(now: late.addingTimeInterval(10))
        XCTAssertEqual(f.store.messageReceipts.pending[web.id]?.count, 1, "it has only just opened")
        api.noticeStaleQueued(now: late.addingTimeInterval(140))
        api.noticeStaleQueued(now: late.addingTimeInterval(400))
        let receipts = f.store.messageReceipts.pending[web.id] ?? []
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.last?.contains("waiting for an answer: Allow Bash?") == true, receipts.last ?? "")
    }

    func testUnknownTextInARemotePromptAndALostLinkAreNamed() throws {
        try withCloudPane { f, marker in
            let api = f["api"]
            f.surface("api").screen = "❯ Leave my words here"
            _ = api.post("next", from: MessageSender(f["web"]))
            let message = try XCTUnwrap(api.queue.first)
            XCTAssertEqual(api.whyWaiting(message), .blocked("its prompt already holds text that wasn't sent"))
            try FileManager.default.removeItem(at: marker)
            XCTAssertEqual(api.whyWaiting(message), .blocked("its server isn't connected"))
        }
    }

    // MARK: - A dead link

    func testReturnWaitsUntilTheServerShowsTheText() throws {
        try withCloudPane { f, _ in
            let api = f["api"], surface = f.surface("api")
            surface.screen = "❯ "
            _ = api.post("Check the headings", from: MessageSender(f["web"]))
            for _ in 0..<12 { api.returnDue() }
            XCTAssertEqual(surface.returns, 0)
            XCTAssertEqual(api.pendingReturn?.held, .unseen)
            XCTAssertNotEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .delivered)
            surface.screen = "mosh: Last contact 9 seconds ago.\n❯ Check the headings"
            api.returnDue()
            XCTAssertEqual(surface.returns, 0, "drawn here, not there")
            surface.screen = "❯ Check the\n  headings"
            api.returnDue()
            XCTAssertEqual(surface.returns, 1)
            XCTAssertEqual(surface.typed.count, 1)
            XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .delivered)
        }
    }

    func testTextThatNeverShowsEndsAsUnknownAndIsNotTypedAgain() throws {
        try withCloudPane { f, _ in
            let api = f["api"], surface = f.surface("api")
            surface.screen = "❯ "
            _ = api.post("Check the headings", from: MessageSender(f["web"]))
            api.pendingReturn?.typedAt = Date().addingTimeInterval(-TerminalSession.unseenLasts - 1)
            api.returnDue()
            XCTAssertNil(api.pendingReturn)
            XCTAssertTrue(api.queue.isEmpty)
            XCTAssertEqual(surface.typed.count, 1)
            XCTAssertEqual(surface.returns, 0)
            XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .uncertain)
        }
    }

    func testWhatAPromptHolds() {
        let long = String(repeating: "word ", count: 80) + "and the very last words of it"
        XCTAssertTrue(PromptScreen.promptHolds(long, screen: "› [Pasted Content 1200 chars]", kind: .codex))
        XCTAssertTrue(PromptScreen.promptHolds(long, screen: "❯ word word\n  and the very last\n  words of it", kind: .claude))
        XCTAssertFalse(PromptScreen.promptHolds(long, screen: "❯ something else", kind: .claude))
        let rule = String(repeating: "─", count: 20)
        XCTAssertTrue(PromptScreen.promptHolds("!git status", screen: "\(rule)\n! git status\n\(rule)", kind: .claude))
        XCTAssertTrue(PromptScreen.promptHolds("look:\n❯ npm test", screen: "\(rule)\n❯ look:\n  ❯ npm test\n\(rule)", kind: .claude))
        XCTAssertFalse(PromptScreen.promptHolds("hello", screen: "❯ hello\n⏺ Hi\n\(rule)\n❯ \n\(rule)", kind: .claude))
        XCTAssertFalse(PromptScreen.promptHolds("hello", screen: "❯ hello\n⏺ Hi\n❯ ", kind: .claude), "an old message above the prompt")
    }

    func testAResultCountsAsReportedOnlyOnceItWasSubmitted() async throws {
        let f = MessagingFixture([("parent", .working), ("child", .working)])
        let child = f["child"]
        child.spec.delegatedBy = Delegator(session: f["parent"].id, label: "parent")
        f.surface("parent").screen = FakeSurface.dialog
        let result = TurnResult(number: 1, status: .finished, reason: nil, reply: "Done", messages: [], endedAt: Date())
        f.store.reportDelegated(child, result, facts: WorkFacts())
        XCTAssertNil(child.spec.delegatedBy?.reported)
        XCTAssertEqual(child.spec.delegatedBy?.resultID, f["parent"].queue.first?.id)
        f.surface("parent").screen = nil
        f["parent"].sendQueuedNow(at: 0)
        try await eventually("submitted") { child.spec.delegatedBy?.reported == true }
        XCTAssertNil(child.spec.delegatedBy?.resultID)
    }

    // MARK: - The first task

    private func started(_ kind: SessionKind = .claude, cloud: Bool = false, task: String) -> (SessionStore, TerminalSession) {
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        var spec = LaunchSpec(label: "api", kind: kind, cwd: "/nonexistent")
        if cloud { spec.cloud = true }
        let session = TerminalSession(spec: spec, resume: false, task: task)
        let store = SessionStore(previewSessions: [session], previewLayout: .grid)
        session.store = store
        return (store, session)
    }

    private func lineTyped(afterRestarting session: TerminalSession) -> String {
        session.restart()
        session.surfacePwdChanged("/nonexistent")
        return (session.surface as? FakeSurface)?.typed.first ?? ""
    }

    func testARestartGivesAnUntakenTaskAgainAndATakenOneNever() throws {
        let saved = ClaudeAdapter.conversationExists
        defer { ClaudeAdapter.conversationExists = saved }
        ClaudeAdapter.conversationExists = { _, _ in false }
        let (store, session) = started(task: "Fix the footer")
        session.apply(.childExited(0), source: "process")
        XCTAssertTrue(lineTyped(afterRestarting: session).hasSuffix(" -- 'Fix the footer'"))
        XCTAssertEqual(session.turnLog.owed, [TurnTracker.launchTask])
        let copy = try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(session.spec))
        XCTAssertEqual(copy.pendingTask, "Fix the footer")

        store.applyHook(source: "claude", session: session, json: ["hook_event_name": "UserPromptSubmit", "prompt": "Fix the footer"], sentAt: nil)
        XCTAssertNil(session.spec.pendingTask)
        XCTAssertFalse(lineTyped(afterRestarting: session).contains("Fix the footer"))
    }

    func testCodexsOwnPromptAlsoShowsItHasTheTaskButItsTrustQuestionDoesNot() {
        let (_, session) = started(.codex, task: "Fix the footer")
        session.agentProcessSeen = true
        let surface = session.surface as? FakeSurface
        surface?.screen = "Do you trust the contents of this directory?\n› 1. Yes, continue\n  2. No, quit"
        session.checkTrustPrompt()
        XCTAssertEqual(session.spec.pendingTask, "Fix the footer")
        surface?.screen = "› Ask Codex to do anything"
        session.checkTrustPrompt()
        XCTAssertNil(session.spec.pendingTask)
    }

    func testAServerAgentGetsItsUntakenTaskWhenItsCLIStartsAgain() {
        var spec = LaunchSpec(label: "api", kind: .codex, cwd: "/workspace/atlas")
        spec.cloud = true
        spec.pendingTask = "Fix the footer"
        var plan = CloudSessionPlan(sessionID: spec.id.uuidString, tmuxSession: "tako-test", projectRoot: "/workspace/atlas", projectName: "atlas",
                                    repoURL: "https://github.com/o/r.git", remoteDir: "", command: "codex")
        plan.firstStart = false
        XCTAssertTrue(plan.again(for: spec).firstCommand?.contains("'Fix the footer'") == true)
        spec.pendingTask = nil
        XCTAssertNil(plan.again(for: spec).firstCommand)
    }

    // MARK: - Starting

    func testACloudPaneRunsItsScriptAndIsNeverTypedInto() throws {
        try withCloudPane { _, _ in
            let (_, session) = started(cloud: true, task: "go")
            session.surfacePwdChanged("/nonexistent")
            XCTAssertEqual((session.surface as? FakeSurface)?.typed, [])
            XCTAssertEqual(session.spec.pendingTask, "go", "a start that failed keeps the task")
            let command = try XCTUnwrap(AgentIntegration.surfaceCommand(for: session.spec, resume: false, task: "go"))
            XCTAssertFalse(command.hasPrefix("exec"), "libghostty puts its own exec in front")
            XCTAssertFalse(command.hasSuffix("\n"))
            XCTAssertEqual(AgentIntegration.surfaceLaunch(for: session.spec, command: command).command, command)
            var local = session.spec
            local.cloud = nil
            XCTAssertNil(AgentIntegration.surfaceCommand(for: local, resume: false, task: "go"))
        }
    }

    func testClaudeAsksItsTrustQuestionInAWorktreeMadeForIt() throws {
        let saved = ClaudeAdapter.trustsFolder
        defer { ClaudeAdapter.trustsFolder = saved }
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("trust \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        XCTAssertNotNil(runGit(["-C", repo.path, "init", "-q"]))
        XCTAssertNotNil(runGit(["-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "first"]))
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: repo.path)
        (spec.worktreeName, spec.worktreeBranch) = ("api", "worktree-api")

        ClaudeAdapter.trustsFolder = { _ in true }
        XCTAssertTrue(AgentIntegration.initialInput(for: spec, resume: false)?.contains("--worktree 'api'") == true)
        ClaudeAdapter.trustsFolder = { _ in false }
        let line = try XCTUnwrap(AgentIntegration.initialInput(for: spec, resume: false, task: "go"))
        XCTAssertFalse(line.contains("--worktree"), line)
        let end = try XCTUnwrap(line.range(of: " && ", options: .backwards))
        for _ in 0..<2 {
            let shown = runProcess("/bin/sh", ["-c", line[..<end.lowerBound] + " && git branch --show-current"], timeout: 20)
            XCTAssertEqual(shown?.trimmingCharacters(in: .whitespacesAndNewlines), "worktree-api")
        }
    }

    // MARK: - Turns that only look finished

    /// Codex does it too, and Sandtrout has no PreCompact hook there.
    func testCompactingInTheMiddleOfATurnIsNoEnd() {
        for kind in [SessionKind.claude, .codex] {
            let f = MessagingFixture([("api", .idle)], kind: kind)
            let api = f["api"]
            f.hook("UserPromptSubmit", api, ["prompt": "Refactor it"])
            if kind == .claude { f.hook("PreCompact", api) }
            f.hook("SessionStart", api, ["source": "compact"])
            XCTAssertEqual(api.state, .working, kind.rawValue)
            XCTAssertTrue(api.turnLog.running, kind.rawValue)
            XCTAssertNil(api.turnLog.last, kind.rawValue)
            f.hook("PostToolUse", api, ["tool_name": "Bash", "tool_input": ["command": "true"]])
            f.hook("Stop", api, ["last_assistant_message": "Refactored"])
            let ended = api.turnLog.settling ?? api.turnLog.last
            XCTAssertEqual(ended?.status, .finished, kind.rawValue)
            XCTAssertEqual(ended?.number, 1, "one turn, ended once: \(kind.rawValue)")
        }
    }

    func testAStillScreenIsAQuestionOrSeemsStoppedButNeverFinished() {
        let f = MessagingFixture([("api", .working), ("web", .working)])
        f.surface("api").screen = FakeSurface.dialog
        f["api"].screenStoodStill()
        XCTAssertEqual(f["api"].state, .needsInput("Waiting for your answer"))
        f["web"].screenStoodStill()
        XCTAssertEqual(f["web"].state, .idle)
        XCTAssertTrue(f["web"].seemsStopped)
        XCTAssertFalse(f["web"].finishedUnseen)
        XCTAssertEqual(f["web"].turnLog.settling?.status, .interrupted)
    }

    func testAServerRestartInterruptsTheTurnKeepsTheQueueAndOffersContinue() throws {
        try withCloudPane { f, _ in
            let api = f["api"], begun = Date()
            api.apply(.processStarted, source: "test", force: .working)
            _ = api.postLater("then this", from: nil)
            api.serverStartedCLI(again: true, begun: begun)
            XCTAssertEqual(api.state, .starting)
            XCTAssertEqual(api.turnLog.last?.status, .interrupted)
            XCTAssertEqual(api.turnLog.last?.reason, "your server restarted")
            XCTAssertEqual(api.pendingMessages, ["then this"])
            XCTAssertEqual(f.store.interruptedSessions.map(\.label), ["api"])
            f.hook("SessionStart", api, ["source": "resume"])
            XCTAssertEqual(api.turnLog.last?.status, .interrupted)
            XCTAssertEqual(f.store.interruptedSessions.count, 1)
        }
    }

    func testAnAgentThatReportsInBeforeTheServersAnswerIsInterruptedAsWell() throws {
        try withCloudPane { f, _ in
            let api = f["api"], begun = Date()
            api.apply(.processStarted, source: "test", force: .working)
            f.hook("SessionStart", api, ["source": "resume"])
            api.serverStartedCLI(again: true, begun: begun)
            XCTAssertEqual(api.state, .idle)
            XCTAssertEqual((api.turnLog.settling ?? api.turnLog.last)?.status, .interrupted)
            XCTAssertEqual((api.turnLog.settling ?? api.turnLog.last)?.reason, "your server restarted")
            XCTAssertEqual(f.store.interruptedSessions.count, 1)
        }
    }

    func testARestartOfAnAgentAtRestOffersNothing() throws {
        try withCloudPane { f, _ in
            f["api"].serverStartedCLI(again: true, begun: Date())
            XCTAssertEqual(f["api"].state, .idle)
            XCTAssertTrue(f.store.interruptedSessions.isEmpty)
        }
    }
}
