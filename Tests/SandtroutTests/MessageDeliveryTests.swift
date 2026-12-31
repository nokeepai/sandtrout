import Darwin
import XCTest
@testable import Sandtrout

/// Every message ends once, where it was meant to go, and its sender knows.
@MainActor
final class MessageDeliveryTests: XCTestCase {
    override func tearDown() {
        SessionStore.channelsEnabledOverride = nil
        super.tearDown()
    }

    // MARK: - Return is pressed only on the screen it was meant for

    func testActivityAndScheduledTasksAreReachableFromTheSwitcher() {
        let f = MessagingFixture([("api", .working)])
        func actions(_ query: String) -> [String] {
            SwitcherModel.items(query: "> " + query, store: f.store, projectActions: [], quickCreate: { _ in }).map(\.id)
        }
        XCTAssertTrue(actions("activity").contains("activity"))
        XCTAssertTrue(actions("scheduled tasks").contains("scheduled-tasks"))
    }

    func testInspectorSeparatesNextTurnFromImmediateSubmission() async throws {
        let f = MessagingFixture([("api", .working), ("web", .idle)])
        let api = f["api"]
        api.inspectorMessage.draft = "After this turn"
        XCTAssertTrue(api.sendInspectorMessage(now: false))
        XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .queued)
        XCTAssertEqual(TileHeaderSnapshot(session: api).queuedCount, 1)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
        api.inspectorMessage.draft = "Change direction"
        XCTAssertTrue(api.sendInspectorMessage(now: true))
        XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .channelUnconfirmed)
        XCTAssertFalse(api.requestTurnStop())
        XCTAssertEqual(f.surface("api").typed, ["Change direction"])
        XCTAssertEqual(api.inspectorMessage.draft, "")
        try await eventually("Return was submitted") { api.inspectorMessage.receipt?.outcome == .delivered }
        api.removeQueued(at: 0)
        XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .delivered)
        XCTAssertNil(f["web"].inspectorMessage.receipt)
        XCTAssertTrue(api.requestTurnStop())
    }

    func testLaterDoesNotBlockTwoImmediateSendsOrReceiveTheirReceipts() async throws {
        let f = MessagingFixture([("api", .working)])
        let agent = f["api"]
        for (text, now) in [("Later", false), ("First correction", true), ("Second correction", true)] {
            agent.inspectorMessage.draft = text
            XCTAssertTrue(agent.sendInspectorMessage(now: now))
        }
        XCTAssertEqual(f.surface("api").typed, ["First correction"])
        XCTAssertEqual(agent.queue.map(\.steers), [false, true])
        try await eventually("both immediate sends submitted") { f.surface("api").returns == 2 }
        XCTAssertEqual(f.surface("api").typed, ["First correction", "Second correction"])
        XCTAssertEqual(agent.pendingMessages, ["Later"])
        f.store.messagesSeen(in: "First correction", by: agent)
        XCTAssertEqual(agent.inspectorMessage.receipt?.outcome, .delivered)
        f.store.messagesSeen(in: "You wrote Second correction", by: agent)
        XCTAssertEqual(agent.inspectorMessage.receipt?.outcome, .delivered)
        f.hook("UserPromptSubmit", agent, ["prompt": "Second correction"])
        XCTAssertEqual(agent.inspectorMessage.receipt?.outcome, .seen)
    }

    func testSendNowWaitsForSafePromptButNotTurnEnd() async throws {
        let f = MessagingFixture([("api", .working)])
        let agent = f["api"]
        f.surface("api").screen = FakeSurface.dialog
        agent.inspectorMessage.draft = "Please check the French pages"
        XCTAssertTrue(agent.sendInspectorMessage(now: true))
        XCTAssertTrue(agent.queue.first?.steers == true)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
        f.surface("api").screen = nil
        agent.retryPendingMessages()
        try await eventually("immediate send after dialog") { f.surface("api").returns == 1 }
        XCTAssertEqual(agent.inspectorMessage.receipt?.outcome, .delivered)
    }

    func testOnePromptNeverMarksTwoSimilarMessagesSeen() async throws {
        let f = MessagingFixture([("api", .working), ("web", .working)])
        let common = String(repeating: "a", count: 240)
        for end in ["A", "B", "B"] {
            _ = f.send(common + end, to: "api", from: f["web"])
        }
        try await eventually("all three submitted") { f.surface("api").returns == 3 }
        f.store.messagesSeen(in: f.surface("api").typed[1], by: f["api"])
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).map(\.outcome), [.delivered, .seen, .delivered])
    }

    func testAgentSteerCannotBorrowTheUsersAuthorizationInNaib() async throws {
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        var spec = LaunchSpec(label: "naib", kind: .claude, cwd: "/tmp")
        spec.naib = true
        let target = TerminalSession(spec: spec, resume: false)
        let store = SessionStore(previewSessions: [target], previewLayout: .grid)
        target.store = store
        target.apply(.processStarted, source: "test", force: .working)
        target.turnFromUser = true
        target.userPrompt = "Please check it"
        let fake = try XCTUnwrap(target.surface as? FakeSurface)
        _ = target.post("a direct maker instruction", from: MessageSender(id: nil, label: "worker"), steer: true)
        try await eventually("submitted to Naib") { fake.returns == 1 }
        XCTAssertFalse(target.turnFromUser)
        XCTAssertNil(target.userPrompt)
    }

    func testInspectorProtectsDialogAndRetainsUnsentDraft() {
        let f = MessagingFixture([("api", .working), ("other", .exited(0))])
        let api = f["api"], other = f["other"]
        f.surface("api").unsent = "Half a command"
        api.noteDraft(true)
        XCTAssertFalse(api.requestTurnStop())
        api.noteDraft(false)
        f.surface("api").unsent = ""
        f.surface("api").screen = FakeSurface.dialog
        XCTAssertFalse(api.requestTurnStop())
        api.inspectorMessage.draft = "Don’t answer the dialog"
        XCTAssertTrue(api.sendInspectorMessage(now: true))
        XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .queued)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
        api.removeQueued(at: 0)
        XCTAssertNotNil(api.inspectorMessage.receipt?.outcome.failure)
        other.inspectorMessage.draft = "Keep my draft"
        XCTAssertFalse(other.sendInspectorMessage(now: true))
        XCTAssertEqual(other.inspectorMessage.draft, "Keep my draft")
        XCTAssertFalse(other.requestTurnStop())
    }

    func testADialogOpeningAfterThePasteIsNeverAnsweredAndTheMessageGoesInLater() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        XCTAssertEqual(f.surface("api").typed.count, 1)
        let text = f.surface("api").unsent
        f.surface("api").screen = FakeSurface.dialog

        try await eventually("the sender hears it is held") { answer.response != nil }
        XCTAssertTrue(answer.text?.contains("NOT delivered yet; a prompt opened in @api") == true, answer.text ?? answer.error ?? "")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.surface("api").returns, 0, "Return would have approved rm -rf build")

        f.surface("api").screen = nil
        XCTAssertEqual(f.surface("api").unsent, text)
        try await eventually("the message goes in") { f.surface("api").returns == 1 }
        XCTAssertEqual(f.surface("api").typed.count, 1, "not typed a second time")
        let receipts = f.store.messageReceipts.pending[f["web"].id] ?? []
        XCTAssertEqual(receipts.count, 1)
        XCTAssertTrue(receipts.first?.contains("reached @api") == true, "\(receipts)")
    }

    func testAMessageTheDialogSwallowedIsTypedAgain() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        _ = f.send("rebase please", to: "api", from: f["web"])
        f.surface("api").screen = FakeSurface.dialog
        try await Task.sleep(for: .milliseconds(400))
        f.surface("api").unsent = ""
        f.surface("api").screen = nil
        try await eventually("typed again and submitted") { f.surface("api").returns == 1 }
        XCTAssertEqual(f.surface("api").typed.count, 2)
        XCTAssertTrue(f["api"].queue.isEmpty)
    }

    func testTheUsersHalfWrittenWordsAreNotSent() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        f["api"].surfaceUserEdited(clearsDraft: false)
        try await eventually("held") { answer.response != nil }
        XCTAssertTrue(answer.text?.contains("the user is typing") == true, answer.text ?? "")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.surface("api").returns, 0)
        f["api"].surfaceUserSubmitted()
        XCTAssertFalse(f["api"].submitInFlight, "it went with the user's own Return")
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .delivered)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(f.surface("api").returns, 0, "and Sandtrout adds none of its own")
    }

    func testAPromptTheUserClearsAtOnceStillAnswersTheSender() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        f.surface("api").unsent = ""
        f["api"].surfaceUserEdited(clearsDraft: true)
        try await eventually("answered") { answer.response != nil }
        XCTAssertTrue(answer.text?.contains("NOT delivered yet; it was cleared from @api's prompt") == true, answer.text ?? "")
        try await eventually("typed again and submitted") { f.surface("api").returns == 1 }
        XCTAssertEqual(f.surface("api").typed.count, 2)
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("reached @api") == true)
    }

    func testAnUndisturbedMessageIsDeliveredOnceReturnIsPressed() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let answer = f.send("rebase please", to: "api", from: f["web"])
        XCTAssertNil(answer.response, "not before Return")
        try await eventually("answered") { answer.response != nil }
        XCTAssertEqual(answer.text, "delivered to @api")
        XCTAssertEqual(f.surface("api").returns, 1)
        f.hook("UserPromptSubmit", f["api"], ["prompt": f.surface("api").typed[0]])
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .seen)
    }

    func testAMessageHeldBackByADialogMidTurnGoesInWhenItClears() async throws {
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("web", .working)])
        _ = f.send("the port changed", to: "api", from: f["web"])
        XCTAssertEqual(f["api"].queue.count, 1)
        f["api"].apply(.processStarted, source: "test", force: .working)
        try await eventually("steers the turn it was for") { f.surface("api").returns == 1 }
        XCTAssertTrue(f["api"].queue.isEmpty)
    }

    // MARK: - Messages follow the terminal, not its label

    func testReceiptsNeverGoToATerminalThatTookTheSendersLabel() {
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("web", .working), ("other", .needsInput("busy"))])
        _ = f.send("rebase please", to: "api", from: f["web"])
        let web = f["web"], other = f["other"]
        f.store.close(web)
        f.store.rename(other, to: "web")
        XCTAssertEqual(other.label, "web")
        f.store.messagesDropped(from: f["api"], reason: "@api was closed")
        XCTAssertTrue(f.store.messageReceipts.pending.isEmpty)
        XCTAssertTrue(f.store.sentMessages.entries(for: other.id).isEmpty)
    }

    func testALabelThatPassedToAnotherTerminalIsQuestionedOnce() async throws {
        let f = MessagingFixture([("api", .idle), ("web", .working), ("other", .idle)])
        _ = f.send("one", to: "api", from: f["web"])
        let api = f["api"], other = f["other"]
        f.store.close(api)
        f.store.rename(other, to: "api")
        let refused = f.send("two", to: "api", from: f["web"])
        XCTAssertTrue(refused.error?.contains("the terminal you knew as @api has closed") == true, refused.text ?? refused.error ?? "")
        XCTAssertTrue(f.surface("other").typed.isEmpty)
        _ = f.send("two", to: "api", from: f["web"])
        XCTAssertEqual(f.surface("other").typed.count, 1, "said again, it is meant")
    }

    func testAnAgentCantTakeANameAnotherTerminalHadButTheUserCan() {
        let f = MessagingFixture([("api", .idle), ("web", .idle)])
        f.store.rename(f["api"], to: "auth", source: .agent)
        XCTAssertEqual(f.store.rename(f["web"], to: "api", source: .agent), "api-2", "@api still leads to @auth")
        XCTAssertEqual(f.store.rename(f["web"], to: "api", source: .user), "api")
        XCTAssertEqual(f.store.find("api")?.id, f["web"].id)
        XCTAssertFalse(f["api"].spec.previousLabels?.contains("api") == true)
    }

    func testAnUnconfirmedChannelMessageKeepsItsIDAndSenderWhenTyped() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        var handed: ControlResponse?
        f.store.subscribeChannel(f["api"], acks: [], reply: { handed = $0 })
        _ = f.send("rebased", to: "api", from: f["web"])
        let id = try XCTUnwrap(handed?.messageIDs?.first)
        f["api"].apply(.processStarted, source: "test", force: .needsInput("Allow Bash?"))
        f.store.channelConfirmationDue(id)
        XCTAssertEqual(f["api"].queue.map(\.id), [id])
        XCTAssertEqual(f["api"].queue.first?.from?.id, f["web"].id)
        f.store.messagesDropped(from: f["api"], reason: "@api was closed")
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("\(id) to @api was NOT delivered") == true)
    }

    // MARK: - Phone and remote delivery

    func testDisconnectedBeforePasteWaitsForAnEmptyPromptOnTheOriginalAgent() throws {
        try withCloudPane { f, marker in
            let api = f["api"], surface = f.surface("api")
            try FileManager.default.removeItem(at: marker)
            api.inspectorMessage.draft = "Review the footer"
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .queued)
            let id = try XCTUnwrap(api.inspectorMessage.receipt?.id)
            f.store.selectedID = f["web"].id
            api.sendQueuedNow(at: 0)
            try attach(marker)
            for screen in ["Connecting…", "❯ Leave my words here", FakeSurface.dialog] {
                surface.screen = screen
                api.sendQueuedNow(at: 0)
                XCTAssertEqual(api.queue.map(\.id), [id])
                XCTAssertTrue(surface.typed.isEmpty)
            }
            surface.screen = nil
            api.sendQueuedNow(at: 0)
            api.sendQueuedNow(at: 0)
            api.returnDue()
            api.returnDue()
            XCTAssertEqual(surface.typed, ["Review the footer"])
            XCTAssertEqual(surface.returns, 1)
            XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .delivered)
            XCTAssertTrue(f.surface("web").typed.isEmpty)
            XCTAssertNil(f["web"].inspectorMessage.receipt)
            XCTAssertTrue(f.store.messagesInFlight().items.isEmpty)
        }
    }

    func testDisconnectedAfterPasteKeepsTextWithoutRetryOrOverwritingANewDraft() throws {
        try withCloudPane { f, marker in
            let api = f["api"], inspector = api.inspectorMessage
            inspector.draft = "Check headings"
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            XCTAssertEqual(inspector.receipt?.outcome, .channelUnconfirmed)
            XCTAssertEqual(f.store.messagesInFlight().items.map(\.handedOver), [true])
            try FileManager.default.removeItem(at: marker)
            api.returnDue()
            XCTAssertEqual(inspector.receipt?.outcome, .uncertain)
            XCTAssertEqual(inspector.receipt?.outcome.receiptName, "unknown")
            XCTAssertEqual(inspector.interrupted?.text, "Check headings")
            try attach(marker)
            api.returnDue()
            api.sendQueuedNow(at: 0)
            XCTAssertFalse(api.submitInFlight)
            XCTAssertEqual(f.surface("api").typed, ["Check headings"])
            XCTAssertEqual(f.surface("api").returns, 0)
            XCTAssertTrue(f.store.messagesInFlight().items.isEmpty)
            inspector.draft = "Keep this instead"
            inspector.recoverDraft()
            XCTAssertEqual(inspector.draft, "Keep this instead")
            inspector.draft = ""
            inspector.recoverDraft()
            XCTAssertEqual(inspector.draft, "Check headings")
            XCTAssertNil(inspector.interrupted)
            XCTAssertEqual(f.surface("api").typed.count, 1)
        }
    }

    func testReconnectWithTheSamePIDBetweenPasteAndReturnAnswersExactlyOnce() throws {
        try withCloudPane { f, marker in
            let api = f["api"], web = f["web"]
            let answer = f.send("measure the result", to: "api", from: web)
            XCTAssertNil(answer.response)
            // The loop's PID can survive multiple SSH connections.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: marker.path)
            XCTAssertTrue(api.reachable)
            f.store.selectedID = web.id
            api.returnDue()
            api.returnDue()
            XCTAssertTrue(answer.text?.contains("is unknown") == true, answer.error ?? "missing reply")
            XCTAssertTrue(f.store.messageReceipts.pending.isEmpty)
            XCTAssertEqual(f.store.sentMessages.entries(for: web.id).map(\.outcome), [.uncertain])
            XCTAssertEqual(f.surface("api").typed.count, 1)
            XCTAssertEqual(f.surface("api").returns, 0)
            XCTAssertTrue(f.surface("web").typed.isEmpty)
            XCTAssertTrue(api.queue.isEmpty)
        }
    }

    func testQueuedRemoteTextCannotCrossAConversationChangeEvenAfterRestore() throws {
        try withCloudPane { f, marker in
            let api = f["api"]
            try FileManager.default.removeItem(at: marker)
            api.inspectorMessage.draft = "For the original thread"
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            let data = try JSONEncoder().encode(f.store.messagesInFlight())
            let saved = try JSONDecoder().decode(SavedMessages.self, from: data)
            XCTAssertEqual(saved.items.first?.message.destination?.conversation, "original-conversation")
            _ = api.takeQueue()
            api.recordAgentSessionId("new-conversation")
            f.store.applyRestored(saved)
            try attach(marker)
            api.sendQueuedNow(at: 0)
            XCTAssertEqual(api.inspectorMessage.receipt?.outcome.receiptName, "failed")
            let interrupted = try XCTUnwrap(api.inspectorMessage.interrupted)
            XCTAssertFalse(api.stillAccepts(interrupted))
            XCTAssertFalse(f["web"].stillAccepts(interrupted))
            XCTAssertTrue(f.surface("api").typed.isEmpty)
            XCTAssertTrue(api.queue.isEmpty)
        }
    }

    func testPasteOnlyWhileOfflineCannotGrowAReturnOnReconnect() throws {
        try withCloudPane { f, marker in
            let api = f["api"]
            try FileManager.default.removeItem(at: marker)
            let result = api.post("edit this first", submit: false, from: nil)
            XCTAssertEqual(result.outcome, .queued)
            let data = try JSONEncoder().encode(f.store.messagesInFlight())
            _ = api.takeQueue()
            f.store.applyRestored(try JSONDecoder().decode(SavedMessages.self, from: data))
            try attach(marker)
            api.sendQueuedNow(at: 0)
            api.returnDue()
            XCTAssertEqual(f.surface("api").unsent, "edit this first")
            XCTAssertEqual(f.surface("api").returns, 0)
            XCTAssertNil(api.pendingReturn)
        }
    }

    func testRemoteControlLosingItsPaneDoesNotReplayOnReconnect() throws {
        try withCloudPane { f, marker in
            let api = f["api"]
            api.openRemoteControl()
            XCTAssertEqual(api.phoneHandoff?.phase, .sending)
            try FileManager.default.removeItem(at: marker)
            api.returnDue()
            try attach(marker)
            api.returnDue()
            api.openRemoteControl()
            XCTAssertEqual(api.phoneHandoff?.phase, .interrupted)
            XCTAssertEqual(f.surface("api").typed, ["/remote-control"])
            XCTAssertEqual(f.surface("api").returns, 0)
            XCTAssertTrue(f.store.messagesInFlight().items.isEmpty)
        }
    }

    func testMissingPhoneAcknowledgmentAndALateAckCannotSendAgain() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let api = f["api"], web = f["web"]
        f.store.phoneModeSince = Date()
        var handed: ControlResponse?
        f.store.subscribeChannel(api, acks: [], reply: { handed = $0 })
        let answer = f.send("push the deadline back", to: "api", from: web)
        XCTAssertTrue(answer.text?.contains("Waiting for confirmation") == true)
        let id = try XCTUnwrap(handed?.messageIDs?.first)
        f.store.phoneModeSince = nil
        f.store.channelConfirmationDue(id)
        f.store.channelConfirmationDue(id)
        f.store.subscribeChannel(api, acks: [id], reply: { _ in })
        XCTAssertTrue(api.queue.isEmpty)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
        XCTAssertEqual(f.store.sentMessages.entries(for: web.id).map(\.outcome), [.uncertain])
        let receipts = f.store.messageReceipts.pending[web.id] ?? []
        XCTAssertEqual(receipts.count, 1)
        XCTAssertTrue(receipts.first?.contains("it may have arrived") == true)
        XCTAssertFalse(receipts.first?.contains("NOT delivered") == true)
    }

    func testOnlyAnUnclaimedPhoneMessageMayUseTheTypingFallback() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle)])
        let api = f["api"]
        f.store.phoneModeSince = Date()
        f.store.channelLastSeen[api.id] = Date()
        f.store.channelConfirming.insert(api.id)
        api.inspectorMessage.draft = "Try the small layout"
        XCTAssertTrue(api.sendInspectorMessage(now: true))
        let id = try XCTUnwrap(f.store.channelInbox[api.id]?.first?.id)
        f.store.channelPickupDue(id, to: api)
        f.store.channelPickupDue(id, to: api)
        api.returnDue()
        XCTAssertEqual(f.surface("api").typed, ["Try the small layout"])
        XCTAssertEqual(f.surface("api").returns, 1)
        XCTAssertEqual(api.inspectorMessage.receipt?.outcome, .delivered)
        XCTAssertTrue(f.store.messagesInFlight().items.isEmpty)
    }

    func testPollFromAReplacementConversationCannotClaimAnEarlierMessage() {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle)])
        let api = f["api"]
        f.store.phoneModeSince = Date()
        f.store.channelLastSeen[api.id] = Date()
        f.store.channelConfirming.insert(api.id)
        api.spec.agentSessionId = nil
        api.inspectorMessage.draft = "For the first conversation only"
        XCTAssertTrue(api.sendInspectorMessage(now: true))
        api.recordAgentSessionId("original-conversation")
        api.recordAgentSessionId("replacement-conversation")
        var taken: ControlResponse?
        f.store.subscribeChannel(api, acks: [], reply: { taken = $0 })
        XCTAssertNil(taken, "the new channel waits for its own messages")
        XCTAssertNil(f.store.channelInbox[api.id])
        XCTAssertEqual(api.inspectorMessage.receipt?.outcome.receiptName, "failed")
        XCTAssertEqual(api.inspectorMessage.interrupted?.text, "For the first conversation only")
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testRelaunchDuringACloudPasteRestoresTheWarningAndTextWithoutAnyTyping() throws {
        try withCloudPane { f, _ in
            let api = f["api"]
            api.inspectorMessage.draft = "Compare the heading sizes"
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            let data = try JSONEncoder().encode(f.store.messagesInFlight())
            let saved = try JSONDecoder().decode(SavedMessages.self, from: data)
            XCTAssertEqual(saved.items.first?.inspector, true)
            let surface = FakeSurface()
            TerminalSessionFactory.surfaceOverride = { _ in surface }
            defer { TerminalSessionFactory.surfaceOverride = nil }
            let next = TerminalSession(spec: api.spec, resume: false)
            let restarted = SessionStore(previewSessions: [next])
            next.store = restarted
            restarted.applyRestored(saved)
            next.returnDue()
            XCTAssertEqual(next.inspectorMessage.receipt?.outcome, .uncertain)
            XCTAssertEqual(next.inspectorMessage.interrupted?.text, "Compare the heading sizes")
            XCTAssertTrue(next.queue.isEmpty)
            XCTAssertTrue(surface.typed.isEmpty)
            XCTAssertEqual(surface.returns, 0)
        }
    }

    func testAnOldLongPollCannotClaimTheNewConversationsText() {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle)])
        let api = f["api"]
        f.store.phoneModeSince = Date()
        var oldPoll: ControlResponse?
        f.store.subscribeChannel(api, acks: [], reply: { oldPoll = $0 })
        api.recordAgentSessionId("new-conversation")
        XCTAssertNotNil(oldPoll)
        XCTAssertNil(oldPoll?.messages)
        api.inspectorMessage.draft = "For the new conversation"
        XCTAssertTrue(api.sendInspectorMessage(now: true))
        api.returnDue()
        XCTAssertEqual(f.surface("api").typed, ["For the new conversation"])
        XCTAssertEqual(f.surface("api").returns, 1)
        XCTAssertTrue(f.store.channelUnconfirmed.isEmpty)
    }

    func testAcknowledgingAPhoneMessageTwiceSendsOnlyOneReceipt() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let api = f["api"], web = f["web"]
        f.store.phoneModeSince = Date()
        var handed: ControlResponse?
        f.store.subscribeChannel(api, acks: [], reply: { handed = $0 })
        let answer = f.send("rerun the layout check", to: "api", from: web)
        XCTAssertTrue(answer.text?.contains("Waiting for confirmation") == true)
        let id = try XCTUnwrap(handed?.messageIDs?.first)
        f.store.subscribeChannel(api, acks: [id, id], reply: { _ in })
        f.store.channelConfirmationDue(id)
        XCTAssertEqual(f.store.sentMessages.entries(for: web.id).map(\.outcome), [.delivered])
        XCTAssertEqual(f.store.messageReceipts.pending[web.id]?.count, 1)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testUnknownDeliveryAppearsInThePhoneBriefingAndDiagnostics() {
        let snapshot = Doctor.Snapshot()
        let event = LoggedEvent(date: snapshot.now.addingTimeInterval(-10), kind: "message", session: "api", text: "",
                                fields: ["outcome": MessageOutcome.uncertain.title])
        let summary = Briefing.describe(since: snapshot.now.addingTimeInterval(-60), now: snapshot.now,
                                        events: [event], live: Briefing.Live())
        XCTAssertTrue(summary.contains("delivery unknown (@api, check before resending)"), summary)
        let report = Doctor.report(snapshot, events: [event])
        XCTAssertTrue(report.contains("1 delivery unknown (check before resending)"), report)
        XCTAssertFalse(report.contains("none dropped or unconfirmed"))
    }

    func testDirectPhoneAgentRetainsTheDeliveryRuleWhenSendingToAnotherAgent() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle), ("web", .idle)])
        let web = f["web"], api = f["api"]
        web.openRemoteControl()
        web.returnDue()
        XCTAssertEqual(web.phoneHandoff?.phase, .submitted)
        XCTAssertFalse(f.store.isPhoneModeOn)
        var taken: ControlResponse?
        f.store.subscribeChannel(api, acks: [], reply: { taken = $0 })
        _ = f.send("check my work", to: "api", from: web)
        let id = try XCTUnwrap(taken?.messageIDs?.first)
        f.store.channelConfirmationDue(id)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
        XCTAssertEqual(f.store.sentMessages.entries(for: web.id).first?.outcome, .uncertain)
    }

    func testTwoInterruptedSendsCanBeReviewedWithoutReplacingTheLastSuccess() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle)])
        let api = f["api"], inspector = api.inspectorMessage
        f.store.phoneModeSince = Date()
        var ids: [String] = []
        for text in ["First change", "Second change", "Third change"] {
            f.store.subscribeChannel(api, acks: [], reply: { _ in })
            inspector.draft = text
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            ids.append(try XCTUnwrap(inspector.receipt?.id))
        }
        f.store.subscribeChannel(api, acks: [ids[2]], reply: { _ in })
        f.store.channelConfirmationDue(ids[0])
        f.store.channelConfirmationDue(ids[1])
        XCTAssertEqual(inspector.interruptedCount, 2)
        XCTAssertEqual(inspector.receipt?.id, ids[2])
        XCTAssertEqual(inspector.receipt?.outcome, .delivered)
        inspector.recoverDraft()
        XCTAssertEqual(inspector.draft, "First change")
        inspector.dismissInterrupted(ids[0])
        XCTAssertEqual(inspector.interrupted?.text, "Second change")
        inspector.dismissInterrupted(ids[1])
        XCTAssertNil(inspector.interrupted)
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testNaibCannotReportTypingIntoAnOfflinePane() throws {
        try withCloudPane { f, marker in
            try FileManager.default.removeItem(at: marker)
            f.store.phoneModeSince = Date()
            var failure: String?
            f.store.typeForNaib(f["api"], text: "answer", submit: true) { result in
                if case .failure(let error) = result { failure = error.description }
            }
            XCTAssertTrue(failure?.contains("Nothing typed") == true)
            XCTAssertTrue(f.surface("api").typed.isEmpty)
            XCTAssertTrue(f["api"].queue.isEmpty)
        }
    }

    func testChangingConversationsDuringDirectInputNeverReturnsNewScreenText() async throws {
        let f = MessagingFixture([("api", .idle)])
        let agent = f["api"], surface = f.surface("api")
        f.store.phoneModeSince = Date()
        var replies: [String] = []
        f.store.typeForNaib(agent, text: "answer", submit: true) { result in
            switch result {
            case .success(let message): replies.append(message)
            case .failure(let error): replies.append(error.description)
            }
        }
        agent.recordAgentSessionId("a-different-conversation")
        surface.screen = "❯ This belongs to someone else"
        agent.returnDue()
        try await eventually("Naib knows direct input was interrupted") { !replies.isEmpty }
        XCTAssertEqual(replies, [DelegationError.inputInterrupted.description])
        XCTAssertEqual(surface.typed, ["answer"])
        XCTAssertEqual(surface.returns, 0)
        XCTAssertTrue(agent.queue.isEmpty)
    }

    func testQueuedKeysStopIfTheConversationChangedBeforeTheFirstKey() async throws {
        let f = MessagingFixture([("api", .idle)])
        let agent = f["api"]
        f.store.phoneModeSince = Date()
        var failure: String?
        f.store.pressKeysForNaib(agent, keys: ["down", "enter"], userApproved: false) { result in
            if case .failure(let error) = result { failure = error.description }
        }
        agent.recordAgentSessionId("a-different-conversation")
        try await eventually("Naib stops sending keys") { failure != nil }
        XCTAssertEqual(failure, DelegationError.inputInterrupted.description)
        XCTAssertEqual(f.surface("api").pressedKeys, [])
    }

    func testReplacingAnOfflineConversationImmediatelyReleasesItsUnsentMessage() throws {
        try withCloudPane { f, marker in
            let api = f["api"]
            try FileManager.default.removeItem(at: marker)
            api.inspectorMessage.draft = "Do not pass to the replacement"
            XCTAssertTrue(api.sendInspectorMessage(now: true))
            let message = try XCTUnwrap(api.queue.first)
            api.recordAgentSessionId("new-conversation")
            XCTAssertTrue(api.queue.isEmpty)
            XCTAssertEqual(api.inspectorMessage.receipt?.outcome.receiptName, "failed")
            XCTAssertEqual(api.inspectorMessage.interrupted?.id, message.id)
            XCTAssertFalse(api.stillAccepts(message))
            try attach(marker)
            api.sendQueuedNow(at: 0)
            XCTAssertTrue(f.surface("api").typed.isEmpty)
        }
    }

    func testChangingConversationAfterPickupEndsOnlyThatGroupRecipientsDelivery() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .idle), ("web", .idle)])
        let api = f["api"], web = f["web"]
        f.store.phoneModeSince = Date()
        f.store.subscribeChannel(api, acks: [], reply: { _ in })
        let post = GroupMessage(text: "Check your part")
        let accepted = api.post(post.text, from: nil)
        let other = web.post(post.text, from: nil)
        f.store.groupDeliveries.record([.init(api, accepted), .init(web, other)], for: post)
        api.recordAgentSessionId("new-conversation")
        web.returnDue()
        f.store.subscribeChannel(api, acks: [accepted.id], reply: { _ in })
        f.store.channelConfirmationDue(accepted.id)
        let rows = try XCTUnwrap(f.store.groupDeliveries.recipients[post.id])
        XCTAssertEqual(rows.map(\.outcome), [.uncertain, .delivered])
        XCTAssertEqual(GroupDeliveries.summary(rows), "1 unknown · 1 delivered")
        XCTAssertTrue(f.surface("api").typed.isEmpty)
        XCTAssertEqual(f.surface("web").typed, [post.text])
        XCTAssertEqual(f.surface("web").returns, 1)
    }

    // MARK: - Exits, limits, refusals

    func testTheSenderHearsAtOnceWhenTheTargetExitsAndTheUsersOwnMessageStays() {
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("web", .working)])
        _ = f.send("rebase please", to: "api", from: f["web"])
        _ = f["api"].post("mine", from: nil)
        f["api"].apply(.childExited(0), source: "process")
        XCTAssertEqual(f["api"].queue.map(\.text), ["mine"])
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("NOT delivered (@api exited)") == true)
        XCTAssertEqual(f.store.sentMessages.entries(for: f["web"].id).first?.outcome, .targetGone("@api exited"))
    }

    func testAMessageToAnExitedAgentIsRefusedAndTheCallerKeepsTheText() {
        let f = MessagingFixture([("api", .exited(0)), ("web", .working)])
        XCTAssertEqual(f["api"].sendFollowUp("review comments", now: false)?.accepted, false)
        let answer = f.send("rebase please", to: "api", from: f["web"])
        XCTAssertEqual(answer.error, "not delivered: @api has exited; restart it first")
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testATextOverTheLimitIsRefusedWithItsSizeAndNothingIsCut() {
        let f = MessagingFixture([("api", .idle), ("web", .working)])
        let long = String(repeating: "a", count: MessageLimit.characters + 1)
        let answer = f.send(long, to: "api", from: f["web"])
        XCTAssertTrue(answer.error?.contains("8001 characters and the limit is 8000. Write it to a file") == true, answer.error ?? "")
        XCTAssertTrue(f.surface("api").typed.isEmpty)
    }

    func testOneAgentCantFloodAnother() {
        var book = AddressBook()
        let web = UUID(), api = UUID(), now = Date()
        for _ in 0..<AddressBook.perMinute { XCTAssertNil(book.secondsToWait(from: web, to: api, now: now)) }
        XCTAssertEqual(book.secondsToWait(from: web, to: api, now: now.addingTimeInterval(20)), 40)
        XCTAssertNil(book.secondsToWait(from: api, to: web, now: now), "the other way is its own count")
        XCTAssertNil(book.secondsToWait(from: web, to: api, now: now.addingTimeInterval(61)))
    }

    // MARK: - Restarts

    func testQueuedMessagesComeBackAfterARestartAndNothingIsSentTwice() throws {
        SessionStore.channelsEnabledOverride = true
        let f = MessagingFixture([("api", .needsInput("Allow Bash?")), ("chan", .idle), ("web", .working)])
        _ = f.send("still queued", to: "api", from: f["web"])
        f.store.subscribeChannel(f["chan"], acks: [], reply: { _ in })
        _ = f.send("handed over", to: "chan", from: f["web"])
        let data = try JSONEncoder().encode(f.store.messagesInFlight())
        let saved = try JSONDecoder().decode(SavedMessages.self, from: data)
        XCTAssertEqual(saved.items.map(\.handedOver).sorted { !$0 && $1 }, [false, true])

        // The next run: the same sessions, by id, with nothing queued.
        let api = f["api"], id = api.queue[0].id
        _ = api.takeQueue()
        f.store.applyRestored(saved)
        XCTAssertEqual(api.queue.map(\.id), [id])
        XCTAssertEqual(api.queue.first?.from?.id, f["web"].id)
        XCTAssertTrue(f["chan"].queue.isEmpty, "it may have arrived, so it isn't sent again")
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.contains { $0.contains("it may have arrived") } == true)
        XCTAssertGreaterThanOrEqual(AgentMessage.issued, saved.issued)
    }

    func testRestoredMessagesTooOldOrWithoutATerminalEndWithAReceipt() {
        let f = MessagingFixture([("api", .idle), ("web", .needsInput("busy"))])
        let sender = MessageSender(f["web"])
        let old = AgentMessage(text: "old", from: sender, queuedAt: Date().addingTimeInterval(-SessionStore.messageLifetime - 60))
        let lost = AgentMessage(text: "lost", from: sender)
        f.store.applyRestored(SavedMessages(issued: 0, items: [
            .init(target: f["api"].id, targetLabel: "api", message: old, handedOver: false),
            .init(target: UUID(), targetLabel: "gone", message: lost, handedOver: false),
        ]))
        XCTAssertTrue(f["api"].queue.isEmpty)
        XCTAssertTrue(f.store.messageReceipts.pending[f["web"].id]?.first?.contains("waited over 24 hours") == true)
        XCTAssertTrue(f["web"].pendingMessages.first?.contains("@gone didn't come back when Sandtrout restarted") == true)
    }

    func testCodexWaitsForItsPromptBeforeAQueuedMessageGoesIn() {
        let f = MessagingFixture([("api", .starting)], kind: .codex)
        f["api"].agentProcessSeen = true
        f.surface("api").screen = "Sign in with ChatGPT\n"
        XCTAssertFalse(f["api"].atRest, "a running process alone isn't a prompt")
        f.surface("api").screen = "›  \n"
        XCTAssertTrue(f["api"].atRest)
    }
}
