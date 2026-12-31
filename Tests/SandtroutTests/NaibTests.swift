import XCTest
@testable import Sandtrout

/// Naib behind the sidebar's box. Only paths that write nothing to disk or defaults:
/// the test host shares the app's.
@MainActor
final class NaibTests: XCTestCase {
    func testButtonEmphasizesWhenNaibNeedsYouOrHasAnUnseenReply() {
        let mood = KuronamiMark.naibMood
        XCTAssertEqual(mood(.idle, false, false), .resting)
        XCTAssertEqual(mood(.working, true, false), .working, "working animates the mark even with an old unread reply")
        XCTAssertEqual(mood(.needsInput("ok?"), false, true), .needsYou, "blocked on you shows even with the panel open")
        XCTAssertEqual(mood(.idle, true, false), .needsYou, "a reply nobody has opened")
        XCTAssertEqual(mood(.idle, true, true), .resting, "the panel is open, so the reply is being read")
    }

    func testNaibKeepsItsOldNameOnDiskAndOnTheWire() throws {
        // A sessions.json written before the rename still marks the session as Naib.
        let saved = try JSONEncoder().encode(LaunchSpec(label: "naib", kind: .claude, cwd: "/tmp"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        json["organizer"] = true
        let old = try JSONSerialization.data(withJSONObject: json)
        let spec = try JSONDecoder().decode(LaunchSpec.self, from: old)
        XCTAssertEqual(spec.naib, true)
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(spec)) as? [String: Any])
        XCTAssertEqual(again["organizer"] as? Bool, true)
        XCTAssertNil(again["naib"])

        // Same for the session info an `ht` from before the rename reads.
        let info = try JSONEncoder().encode(agent("naib", naib: true).info())
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: info) as? [String: Any])
        XCTAssertEqual(wire["organizer"] as? Bool, true)
    }

    func testNaibTakesNoTileAndNoCard() {
        let api = agent("api"), web = agent("web"), naib = agent("naib", naib: true)
        let store = SessionStore(previewSessions: [api, naib, web], previewLayout: .grid)

        XCTAssertTrue(store.naib === naib)
        XCTAssertFalse(store.visibleIDs.contains(naib.id))
        XCTAssertEqual(Set(store.visibleIDs), [api.id, web.id])
        XCTAssertFalse(store.projects.flatMap(\.agents).contains { $0 === naib })
        XCTAssertEqual(naib.info().naib, true)
        XCTAssertNil(api.info().naib)
    }

    func testNaibsBrowsersAreListedWithTheLooseOnes() {
        let api = agent("api"), naib = agent("naib", naib: true)
        func browser(_ label: String, owner: TerminalSession?) -> TerminalSession {
            var spec = LaunchSpec(label: label, kind: .browser, cwd: "/workspace/atlas")
            spec.owner = owner?.id
            return TerminalSession(spec: spec, resume: false)
        }
        let mine = browser("docs", owner: api), its = browser("alpha", owner: naib), loose = browser("web", owner: nil)
        let store = SessionStore(previewSessions: [api, naib, mine, its, loose], previewLayout: .grid)

        XCTAssertEqual(store.browsers(ownedBy: api).map(\.id), [mine.id])
        XCTAssertEqual(store.looseBrowsers.map(\.id), [its.id, loose.id])
    }

    func testChoosingTheNaibOpensItsPanelInsteadOfATile() {
        let api = agent("api"), naib = agent("naib", naib: true)
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .focus)
        store.select(api)
        var opened = 0
        store.onShowNaib = { opened += 1 }

        store.select(naib)

        XCTAssertEqual(opened, 1)
        XCTAssertEqual(store.selectedID, api.id)
        XCTAssertEqual(store.visibleIDs, [api.id])
    }

    func testWatchedAgentFinishingTellsTheNaibOnce() {
        let api = agent("api", state: .idle), naib = agent("naib", naib: true, state: .needsInput("busy"))
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        api.lastReply = "Added /orders.\nTests pass."
        store.naibWatches[api.id] = "tell @web the endpoint is ready"

        store.reportToNaib(api, from: .working)
        store.reportToNaib(api, from: .working)
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window))

        // Queued because Naib is at a prompt; one line, so it can't submit early.
        XCTAssertEqual(naib.pendingMessages.count, 1)
        let report = naib.pendingMessages.first ?? ""
        XCTAssertTrue(report.contains("@api finished: Added /orders. / Tests pass."), report)
        XCTAssertTrue(report.contains("tell @web the endpoint is ready"), report)
        XCTAssertFalse(report.contains("\n"))
        XCTAssertNil(store.naibWatches[api.id])
    }

    func testNaibHearsInItsDigestThatItsMessageNeverArrived() {
        let api = agent("api", state: .needsInput("Allow Bash?")), naib = agent("naib", naib: true, state: .needsInput("busy"))
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        api.store = store
        _ = api.post("rebase", from: MessageSender(naib))
        api.apply(.childExited(0), source: "process")
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window))
        let report = naib.pendingMessages.joined()
        XCTAssertTrue(report.contains("NOT delivered (@api exited)"), report)
    }

    func testWatchWaitsThroughStatesThatAreNotAFinish() {
        let api = agent("api", state: .working), naib = agent("naib", naib: true, state: .needsInput("busy"))
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        store.naibWatches[api.id] = "next"

        store.reportToNaib(api, from: .idle)

        XCTAssertTrue(naib.pendingMessages.isEmpty)
        XCTAssertEqual(store.naibWatches[api.id], "next")
    }

    func testWhatHappensWhileNaibIsGoneIsKeptForTheNextOne() {
        let api = agent("api", state: .idle), naib = agent("naib", naib: true)
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        naib.apply(.childExited(0), source: "test")
        store.naibWatches[api.id] = "next"

        store.reportToNaib(api, from: .working)
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window))

        XCTAssertEqual(store.naibDigest.events.map(\.label), ["api"], "not thrown away because nobody could hear it")
    }

    func testAFinishedTurnIsMarkedDoneUntilLookedAtOrWorkResumes() {
        let api = agent("api", state: .working), web = agent("web", state: .idle)
        let store = SessionStore(previewSessions: [api, web], previewLayout: .grid)
        store.select(web)

        api.apply(.childExited(0), source: "test", force: .idle)
        store.sessionStateChanged(api, from: .working)
        XCTAssertTrue(api.finishedUnseen)
        XCTAssertFalse(web.finishedUnseen)

        store.select(api)
        XCTAssertFalse(api.finishedUnseen, "looking at it clears the mark")

        store.markFinished(web)
        XCTAssertTrue(web.finishedUnseen)
        web.apply(.childExited(0), source: "test", force: .working)
        XCTAssertFalse(web.finishedUnseen, "a new turn is not done")

        web.apply(.childExited(0), source: "test", force: .idle)
        web.runningSubagents = ["a1": Subagent(type: "Explore", startedAt: Date())]
        store.markFinished(web)
        XCTAssertFalse(web.finishedUnseen, "not done while a subagent still runs")
    }

    func testASelectedAgentIsMarkedDoneWhenOtherTerminalsAreOnScreen() {
        let api = agent("api", state: .idle), web = agent("web", state: .idle)
        let store = SessionStore(previewSessions: [api, web], previewLayout: .grid)
        store.select(web)

        store.markFinished(web)

        XCTAssertTrue(web.finishedUnseen, "two tiles are showing, so finishing is still worth marking")
    }

    func testMessagingAnAgentWatchesItForTheNaib() {
        let api = agent("api"), naib = agent("naib", naib: true)
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        var request = ControlRequest(cmd: .send)
        request.target = "api"
        request.text = "check the orders endpoint"

        ControlHandler(store: store, caller: .session(naib.id.uuidString)).handle(request) { _ in }
        XCTAssertEqual(store.naibWatches[api.id], "", "the reply will be reported")

        store.naibWatches[api.id] = "then tell @web"
        ControlHandler(store: store, caller: .session(naib.id.uuidString)).handle(request) { _ in }
        XCTAssertEqual(store.naibWatches[api.id], "then tell @web", "an earlier note is kept")
    }

    func testBackgroundSubagentsHoldTheFinishUntilTheLastOneStops() {
        let api = agent("api", state: .idle), naib = agent("naib", naib: true, state: .needsInput("busy"))
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        store.naibWatches[api.id] = "next"
        func hook(_ event: String, _ id: String) {
            store.applyHook(source: "claude", session: api, json: ["hook_event_name": event, "agent_id": id, "agent_type": "Explore"], sentAt: nil)
        }
        hook("SubagentStart", "a1")
        hook("SubagentStart", "a2")

        // The session's own turn ends while both still run.
        store.reportToNaib(api, from: .working)
        XCTAssertEqual(api.info().subagents, 2)
        XCTAssertEqual(api.runningSubagents["a1"]?.type, "Explore", "the sidebar names each one")
        hook("SubagentStop", "a1")
        hook("SubagentStop", "a1")
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window))
        XCTAssertTrue(naib.pendingMessages.isEmpty)
        XCTAssertEqual(store.naibWatches[api.id], "next")

        hook("SubagentStop", "a2")
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window))
        XCTAssertTrue((naib.pendingMessages.first ?? "").contains("@api finished"), "\(naib.pendingMessages)")
        XCTAssertNil(store.naibWatches[api.id])
        XCTAssertNil(api.info().subagents)
    }

    func testEventsWaitForTheWindowAndArriveAsOneDigest() {
        let api = agent("api", state: .idle), db = agent("db", state: .failed("API error"))
        let naib = agent("naib", naib: true, state: .needsInput("busy"))
        let store = SessionStore(previewSessions: [api, db, naib], previewLayout: .grid)
        api.lastReply = "Added /orders."
        store.readFinishDiff = { _ in DiffStat(added: 4, removed: 0, files: 1) }
        store.naibWatches[api.id] = "tell @web"
        store.naibWatches[db.id] = ""
        let start = Date()

        store.reportToNaib(api, from: .working)
        store.reportToNaib(db, from: .working)
        store.flushNaibDigest(now: start)
        XCTAssertTrue(naib.pendingMessages.isEmpty)

        store.flushNaibDigest(now: start.addingTimeInterval(NaibDigest.window + 1))
        XCTAssertEqual(naib.pendingMessages,
                       ["Sandtrout: 2 updates: [1] @api finished: Added /orders. [diff not read (git was slow)] (your note: tell @web) [2] @db failed: API error"])
        XCTAssertTrue(store.naibDigest.isEmpty)
    }

    func testDigestReachesTheNaibEvenMidTurn() {
        let api = agent("api", state: .exited(0)), naib = agent("naib", naib: true, state: .working)
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        store.naibWatches[api.id] = "restart it"

        store.reportToNaib(api, from: .working)
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window + 1))

        XCTAssertTrue(store.naibDigest.isEmpty, "sent while it works: its CLI queues the message for the next step")
    }

    func testDigestWaitsWhileTheNaibIsStarting() {
        let api = agent("api", state: .exited(0)), naib = agent("naib", naib: true, state: .starting)
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        store.naibWatches[api.id] = "restart it"

        store.reportToNaib(api, from: .working)
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window + 1))
        XCTAssertEqual(store.naibDigest.events, [NaibEvent(label: "api", kind: .exited, note: "restart it")])
    }

    func testAHeldBackDigestIsTriedAgainWithoutWaitingForNaibsNextChange() {
        let api = agent("api", state: .exited(0)), naib = agent("naib", naib: true, state: .starting)
        let store = SessionStore(previewSessions: [api, naib], previewLayout: .grid)
        store.naibWatches[api.id] = "restart it"

        store.reportToNaib(api, from: .working)
        store.flushNaibDigest(now: Date().addingTimeInterval(NaibDigest.window + 1))
        XCTAssertFalse(store.naibDigest.isEmpty)
        naib.apply(.processStarted, source: "test", force: .working)
        RunLoop.main.run(until: Date().addingTimeInterval(NaibDigest.soonWindow + NaibDigest.retryInterval + 0.5))
        XCTAssertTrue(store.naibDigest.isEmpty, "sent on the retry, though Naib's state changed without a report")
    }

    func testDigestWindowStartsAtTheFirstEvent() {
        var digest = NaibDigest()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertFalse(digest.isDue(at: start))
        digest.add(NaibEvent(label: "api", kind: .exited), pace: .gather, at: start)
        digest.add(NaibEvent(label: "web", kind: .exited), pace: .gather, at: start.addingTimeInterval(NaibDigest.window / 2))
        XCTAssertFalse(digest.isDue(at: start.addingTimeInterval(NaibDigest.window / 2)))
        XCTAssertTrue(digest.isDue(at: start.addingTimeInterval(NaibDigest.window)))

        let message = digest.take(cleared: SessionStore(previewSessions: [], previewLayout: .grid).naibCarryOver(), at: start.addingTimeInterval(NaibDigest.window)) ?? ""
        XCTAssertTrue(message.hasPrefix("Sandtrout: Context was cleared: call standup, plan and recall"), message)
        XCTAssertTrue(message.contains(ControlPaths.naibNotes), message)
        XCTAssertTrue(message.hasSuffix("[1] @api exited [2] @web exited"), message)
        XCTAssertNil(digest.take())
    }

    func testTileSpecsDecodeFromTheWire() throws {
        let json = #"{"split":"row","sizes":[2,1],"children":[{"terminal":"api"},{"split":"column","children":[{"terminal":"web"},{"terminal":"fix"}]}]}"#
        let spec = try JSONDecoder().decode(TileSpec.self, from: Data(json.utf8))
        XCTAssertEqual(spec.split, "row")
        XCTAssertEqual(spec.sizes, [2, 1])
        XCTAssertEqual(spec.children?.first?.terminal, "api")
        XCTAssertEqual(spec.children?.last?.children?.map(\.terminal), ["web", "fix"])
    }

    func testHistoryDescribesEachClosedSessionOnItsOwnLines() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var api = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace/atlas")
        api.createdAt = now.addingTimeInterval(-3 * 3600)
        api.agentSessionId = "abc"
        api.worktreeBranch = "kuronami/api"
        api.summary = "Added /orders.\nTests pass."
        api.memory = SessionMemory(task: "Add an orders endpoint", closedAt: now.addingTimeInterval(-600),
                                   finalState: "Idle", events: ["Ran tests", "Committed"])
        var web = LaunchSpec(label: "web", kind: .codex, cwd: "/workspace/shop")
        web.createdAt = now.addingTimeInterval(-60)

        let lines = SessionStore.describeHistory([api, web], now: now, folderExists: { _ in true }).components(separatedBy: "\n")

        XCTAssertEqual(lines, [
            "@api [claude] /workspace/atlas (branch kuronami/api) · started 3 hours ago, closed 10 minutes ago · resumes its conversation",
            "    ended: Idle",
            "    summary: Added /orders. Tests pass.",
            "    task: Add an orders endpoint",
            "    - Ran tests",
            "    - Committed",
            "@web [codex] /workspace/shop · started 1 minute ago · starts fresh",
        ])
    }

    func testHistoryFiltersByFolderAndLeavesOutPastNaibs() {
        let store = SessionStore(previewSessions: [], previewLayout: .grid)
        var naib = LaunchSpec(label: "naib", kind: .claude, cwd: "/workspace/atlas")
        naib.naib = true
        var renamed = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace/atlas/server")
        renamed.previousLabels = ["bravo"]
        let other = LaunchSpec(label: "web", kind: .claude, cwd: "/workspace/atlas-web")
        store.recentlyClosed = [naib, renamed, other]

        XCTAssertEqual(store.closedSessions().map(\.label), ["api", "web"])
        XCTAssertEqual(store.closedSessions(in: "/workspace/atlas/").map(\.label), ["api"])
        XCTAssertEqual(store.closedSession(named: "@Bravo")?.id, renamed.id)
        XCTAssertEqual(store.closedSession(named: other.id.uuidString)?.id, other.id)
        XCTAssertNil(store.closedSession(named: "naib"))
    }

    // MARK: - Choosing its CLI

    /// Runs `body` with Naib's choice kept in a throwaway suite, not the app's defaults.
    private func withOwnDefaults(_ body: (UserDefaults) -> Void) {
        let name = "NaibTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let saved = SessionStore.naibDefaults
        SessionStore.naibDefaults = defaults
        defer { SessionStore.naibDefaults = saved; defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    func testNaibStartsAtOnceOnItsCLIsDefaultModel() {
        withOwnDefaults { _ in
            let store = SessionStore(previewSessions: [], previewLayout: .grid)
            XCTAssertNil(SessionStore.chosenNaibKind)
            XCTAssertFalse(store.naibNeedsChoice, "no chooser: Naib starts when its panel opens")
            for kind in SessionStore.naibChoices {
                XCTAssertNil(SessionStore.naibModel(for: kind), "\(kind) launches with no model flag: the CLI's default")
            }
            SessionStore.setNaibModel("sonnet", for: .claude)
            XCTAssertEqual(SessionStore.naibModel(for: .claude), "sonnet", "a model the user picked still sticks")
        }
    }

    func testAModelSavedForAnotherCLIIsNeverLaunched() {
        withOwnDefaults { _ in
            // Codex's model saved under Claude, as an earlier mix-up left it.
            SessionStore.naibDefaults.set("gpt-6-luna", forKey: "organizerModel.claude")
            XCTAssertNil(SessionStore.chosenNaibModel(for: .claude), "it is dropped, so Naib uses the default")
            XCTAssertNil(SessionStore.naibModel(for: .claude), "and Claude is launched with no model flag")
            XCTAssertNil(SessionStore.naibDefaults.string(forKey: "organizerModel.claude"), "the bad value is cleaned up")

            XCTAssertTrue(SessionStore.isNaibModel("haiku", of: .claude))
            XCTAssertFalse(SessionStore.isNaibModel("haiku", of: .codex))
            XCTAssertTrue(SessionStore.isNaibModel("", of: .codex), "the CLI's own default fits every CLI")
        }
    }

    func testTheModelStepSavesForTheCLIItShowedNotTheCurrentOne() {
        withOwnDefaults { _ in
            let store = SessionStore(previewSessions: [], previewLayout: .grid)
            SessionStore.naibKind = .claude
            store.chooseNaibModel("gpt-6-luna", for: .codex)
            XCTAssertEqual(SessionStore.naibKind, .codex, "the CLI whose models were shown is the one chosen")
            XCTAssertEqual(SessionStore.chosenNaibModel(for: .codex), "gpt-6-luna")
            XCTAssertNil(SessionStore.chosenNaibModel(for: .claude), "nothing lands under the other CLI")

            store.chooseNaibModel("haiku", for: .codex)
            XCTAssertEqual(SessionStore.chosenNaibModel(for: .codex), "gpt-6-luna", "a model of another CLI is refused")
        }
    }

    func testAModelPickedMidSwitchKeepsTheChosenCLI() {
        withOwnDefaults { _ in
            // Codex is still running (or launching) while Claude is already the choice.
            let store = SessionStore(previewSessions: [agent("naib", naib: true, kind: .codex)], previewLayout: .grid)
            SessionStore.naibKind = .claude
            SessionStore.setNaibModel("haiku", for: .claude)

            // The menu lists the chosen CLI's models, so picking one never writes the running CLI back.
            store.chooseNaibModel("sonnet", for: SessionStore.naibKind)
            XCTAssertEqual(SessionStore.naibKind, .claude)
            XCTAssertEqual(SessionStore.chosenNaibModel(for: .claude), "sonnet")
        }
    }

    func testEachCLIListsItsOwnDefaultFirst() {
        for kind in SessionStore.naibChoices {
            let models = SessionStore.naibModels(for: kind)
            XCTAssertNil(models.first?.name, "\(kind)'s own default comes first")
            XCTAssertTrue(models.dropFirst().allSatisfy { $0.name.flatMap(AgentOptions.validModel) != nil }, "\(kind)")
        }
    }

    func testAnNaibRunningFromBeforeNeedsNoChoice() {
        withOwnDefaults { _ in
            let store = SessionStore(previewSessions: [agent("naib", naib: true)], previewLayout: .grid)
            XCTAssertNil(SessionStore.chosenNaibKind)
            XCTAssertFalse(store.naibNeedsChoice)
        }
    }

    func testChoosingPersists() {
        withOwnDefaults { defaults in
            SessionStore.naibKind = .codex
            XCTAssertEqual(defaults.string(forKey: SessionStore.naibKindKey), "codex")
            XCTAssertEqual(SessionStore.chosenNaibKind, .codex)
            // Something that can't run it reads as not chosen.
            defaults.set("shell", forKey: SessionStore.naibKindKey)
            XCTAssertNil(SessionStore.chosenNaibKind)
        }
    }

    func testNaibChoicesAreTheAgentKinds() {
        XCTAssertEqual(SessionStore.naibChoices, SessionKind.allCases.filter(\.isAgent))
        XCTAssertTrue(SessionStore.naibChoices.contains(.claude))
        XCTAssertTrue(SessionStore.naibChoices.contains(.agy))
        XCTAssertFalse(SessionStore.naibChoices.contains(.shell))
    }

    func testNaibRunsOnAgyWithAgysOwnModels() {
        withOwnDefaults { _ in
            // Names as `agy models` lists them (agy 1.5.32).
            XCTAssertTrue(SessionStore.isNaibModel("gemini-pro-orchestrator-neon", of: .agy))
            XCTAssertTrue(SessionStore.isNaibModel("claude-opus-5-5-high", of: .agy))
            XCTAssertFalse(SessionStore.isNaibModel("haiku", of: .agy), "Claude Code's alias isn't an agy model")
            XCTAssertFalse(SessionStore.isNaibModel("gemini-pro-orchestrator-neon", of: .codex))

            let store = SessionStore(previewSessions: [], previewLayout: .grid)
            SessionStore.naibKind = .claude
            store.chooseNaibModel("gemini-pro-orchestrator-neon", for: .agy)
            XCTAssertEqual(SessionStore.naibKind, .agy)
            XCTAssertEqual(SessionStore.naibModel(for: .agy), "gemini-pro-orchestrator-neon")
            XCTAssertEqual(AgyAdapter().arguments(for: AgentOptions(mode: .fullAccess, model: SessionStore.naibModel(for: .agy))),
                           ["--model", "gemini-pro-orchestrator-neon", "--dangerously-skip-permissions"])
            XCTAssertFalse(store.phoneModeAvailable, "Phone Mode rides on Claude's Remote Control")
        }
    }

    func testAgyNaibTrustsItsOwnFolderAndNoOtherSessionDoes() {
        var naib = LaunchSpec(label: "naib", kind: .agy, cwd: "/Users/me/.sandtrout/organizer")
        naib.naib = true
        XCTAssertEqual(AgentIntegration.surfaceLaunch(for: naib).environment[AgyLaunch.trustVariable], "/Users/me/.sandtrout/organizer")
        let worker = LaunchSpec(label: "api", kind: .agy, cwd: "/Users/me/api")
        XCTAssertNil(AgentIntegration.surfaceLaunch(for: worker).environment[AgyLaunch.trustVariable])
        var codexNaib = LaunchSpec(label: "naib", kind: .codex, cwd: "/Users/me/.sandtrout/organizer")
        codexNaib.naib = true
        XCTAssertNil(AgentIntegration.surfaceLaunch(for: codexNaib).environment[AgyLaunch.trustVariable])
    }

    func testInstalledCLIsComeFromThePATHWithoutKuronamisWrappers() {
        let executables: Set<String> = ["/Users/me/.sandtrout/bin/claude", "/Users/me/.sandtrout/bin/codex", "/opt/homebrew/bin/codex"]
        let installed = InstalledAgents.installed([.claude, .codex], path: "/Users/me/.sandtrout/bin/:/usr/bin:/opt/homebrew/bin",
                                                  skipping: ["/Users/me/.sandtrout/bin"], isExecutable: executables.contains)
        XCTAssertEqual(installed, [.codex])
        XCTAssertEqual(InstalledAgents.installed([.claude, .codex], path: "", skipping: ["/x"], isExecutable: { _ in true }), [])
    }

    private func agent(_ label: String, naib: Bool = false, kind: SessionKind = .claude, state: AgentState = .idle) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: kind, cwd: "/workspace/atlas")
        if naib { spec.naib = true }
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "test", force: state)
        return session
    }
}
