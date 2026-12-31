import AppKit
import Network
import SwiftUI
import XCTest
@testable import Sandtrout

/// Opt-in native visual QA. Fixtures never launch a PTY, restore sessions, or persist state.
/// Run with TEST_RUNNER_TAKO_CAPTURE_UI=/absolute/output/directory in xcodebuild's environment.
@MainActor
final class InterfaceSnapshotTests: XCTestCase {
    func testCaptureInterface() async throws {
        guard let path = ProcessInfo.processInfo.environment["TAKO_CAPTURE_UI"], !path.isEmpty else {
            throw XCTSkip("Set TAKO_CAPTURE_UI to capture native interface previews.")
        }
        guard GhosttyRuntime.shared.app == nil else {
            throw XCTSkip("Visual fixtures require an inactive Ghostty runtime.")
        }
        MarkFiles.find()
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        if ProcessInfo.processInfo.environment["TAKO_CAPTURE_PHONE"] == "1" {
            return try capturePhone(output)
        }

        let sessions = fixtures()
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        v2State(store, sessions: sessions)
        store.inspectorTab = .info
        let actions = inertActions

        try capture(SidebarView(store: store, actions: actions), size: NSSize(width: 336, height: 900),
                    name: "sidebar", output: output)
        try capture(InspectorView(store: store, actions: actions), size: NSSize(width: 360, height: 900),
                    name: "inspector-info", output: output)
        store.inspectorTab = .activity
        try capture(InspectorView(store: store, actions: actions), size: NSSize(width: 360, height: 740),
                    name: "inspector-activity", output: output)
        store.inspectorTab = .info
        try capture(QuickSwitcherView(store: store, quickCreate: { _ in }, dismiss: {}),
                    size: NSSize(width: 600, height: 520), name: "command-palette", output: output)

        let patch = PatchLine.parse("""
        @@ -10,7 +10,8 @@ struct Workspace {
             let sessions: [Session]
        -    var layout: Layout = .grid
        -    var focused: Session?
        +    var layout: LayoutTree = LayoutTree()
        +    /// The tile with keyboard focus.
        +    var focused: Session.ID?
             func arrange() {
        -        grid.reflow()
        +        layout.reconcile(visible: sessions.map(\\.id), in: bounds)
             }
        """)
        let file = "Sources/Workspace/Workspace.swift"
        try capture(VStack(spacing: 0) {
                        DiffFileHeader(path: file, added: 4, removed: 3)
                        DiffText(lines: patch, sideBySide: false, commented: [12], onComment: { _ in })
                    }
                    .frame(width: 520, height: 270), size: NSSize(width: 520, height: 270), name: "diff-unified", output: output)
        try capture(VStack(spacing: 0) {
                        DiffFileHeader(path: file, added: 4, removed: 3)
                        DiffText(lines: patch, sideBySide: true, commented: [], onComment: { _ in })
                    }
                    .frame(width: 720, height: 290), size: NSSize(width: 720, height: 290), name: "diff-split", output: output)

        try capture(QuickAskView(store: store, dismiss: {}), size: NSSize(width: 640, height: 130),
                    name: "quick-ask", output: output)

        try capture(SettingsView(pane: .general, signIn: { _ in }), size: NSSize(width: 560, height: 360),
                    name: "settings", output: output)
        try capture(SettingsWindow(pane: .general, signIn: { _ in }), size: NSSize(width: 780, height: 700), name: "settings-all", output: output)
        try capture(SettingsWindow(pane: .general, query: "memory", signIn: { _ in }), size: NSSize(width: 780, height: 700), name: "settings-search", output: output)
        for (name, facts) in [("settings-cloud", CloudSetupFacts()),
                              ("settings-cloud-ready", CloudSetupFacts(hostAddress: "workspace.local:22", publicKey: "ssh-ed25519 " + String(repeating: "A", count: 68),
                                                                      sshKey: .ready, hasClaudeToken: true, hasGitHubCLI: true))] {
            let cloud = CloudSettingsView(setup: CloudSetup(preview: facts), connectClaude: {}, newCloudAgent: {}).background(Tone.floor)
            try capture(cloud, size: NSSize(width: 560, height: fittingHeight(cloud, width: 560, max: 1000)), name: name, output: output)
        }
        try capturePhone(output)

        var draft = NewSessionDraft()
        draft.kind = .codex
        draft.label = "feature-lab"
        draft.cwd = "/workspace/atlas"
        draft.worktree = true
        try capture(NewSessionView(draft: draft, recentDirectories: ["/workspace/atlas", "/workspace/api"], defaultName: "alpha",
                                   onCreate: { _ in }, onCancel: {}),
                    size: NSSize(width: 584, height: 710), name: "new-session", output: output)
        try capture(EmptyStateView(), size: NSSize(width: 420, height: 760),
                    name: "empty-narrow", output: output)
        try capture(EmptyStateView(), size: NSSize(width: 1060, height: 760),
                    name: "empty-wide", output: output)
        try capture(NaibPlanBoard(plan: store.naibBrain.plan, select: { _ in }),
                    size: NSSize(width: 380, height: 360), name: "naib-plan-board", output: output)
        try captureLink(output)
        try capture(NothingOnCanvasView(), size: NSSize(width: 720, height: 420),
                    name: "nothing-on-canvas", output: output)
        try capture(StandupView(store: store, dismiss: {}), size: NSSize(width: StandupView.width, height: 364),
                    name: "standup", output: output)
        try captureBusyDesk(output)
        // As tall as its content (up to the popover's own cap), so a new row never gets cut off.
        let machine = MachinePopover(store: store, preview: machinePreview())
        try capture(machine, size: NSSize(width: MachinePopover.width, height: fittingHeight(machine, width: MachinePopover.width, max: 620)),
                    name: "machine", output: output)
        let server = ServerStats(cpuPercent: 37, cores: 32, memory: BoxMemory(totalMB: 128_000, availableMB: 81_000),
                                 disk: BoxDisk(totalMB: 1_800_000, freeMB: 1_210_000), agents: 6, at: Date())
        var lost = server
        lost.at = Date().addingTimeInterval(-720)
        lost.problem = "the server doesn't answer. Check the network"
        for (name, stats) in [("machine-server", server), ("machine-server-lost", lost)] {
            let popover = MachinePopover(store: store, preview: machinePreview(), previewServer: stats)
            try capture(popover, size: NSSize(width: MachinePopover.width, height: fittingHeight(popover, width: MachinePopover.width, max: 620)),
                        name: name, output: output)
        }
        var measured = server
        measured.uses = [ServerUse(id: "a1", label: "api", memoryMB: 9_200), ServerUse(id: "a2", label: "web", memoryMB: 640)]
        measured.otherMB = 37_160
        var unreachable = measured
        (unreachable.at, unreachable.problem) = (lost.at, "the service isn't connected")
        for (name, stats) in [("servers", measured), ("servers-lost", unreachable), ("servers-first-look", nil)] as [(String, ServerStats?)] {
            try capture(ServerLoadView(stats: stats, doing: { $0 == "a1" ? "running the browser tests" : nil }, now: Date()),
                        size: NSSize(width: 860, height: 520), name: name, output: output)
        }
        var limited = machinePreview()
        var disk = DiskWatch()
        limited.readout.diskFree = 2_900_000_000
        limited.readout.diskTotal = 494_000_000_000
        limited.readout.diskWarning = disk.update(.init(free: limited.readout.diskFree, total: limited.readout.diskTotal), now: Date())
        let queue = MachinePopover(store: store, preview: limited, previewJobs: localQueuePreview(store: store, disk: disk))
        try capture(queue, size: NSSize(width: MachinePopover.width, height: 620), name: "local-jobs", output: output)
        try capture(WorktreeCleanupView(repoRoots: [], inUse: [], preview: worktreePreview(), onDone: {}),
                    size: NSSize(width: 760, height: 480), name: "worktree-cleanup", output: output)
        let tick = Int(Date().timeIntervalSince1970)
        let schedule = ScheduledTasksModel(client: ScheduleClient { command, _ in
            if let reply = Self.vmReply(command) { return reply }
            return Data("""
            {"worker_online":true,"jobs":[{"name":"page-speed","mode":"goal","cwd":"work/site","every_minutes":60,
            "timeout_seconds":3600,"attempts":3,"control_id":"first","enabled":true,"queued":false,"next_at":\(tick + 1800),
            "last_run":{"id":7,"started_at":\(tick - 120),"finished_at":null,"state":"running","exit_code":null,
            "goal":{"phase":"comparing","attempt":2,"limit":3}}},
            {"name":"answer-css","mode":"goal","control_id":"second","attempts":3,"seen":false,"cwd":"work/site","every_minutes":1440,
            "timeout_seconds":3600,"enabled":false,"queued":false,"next_at":null,
            "last_run":{"id":8,"started_at":\(tick - 720),"finished_at":\(tick - 480),"state":"succeeded","exit_code":0,
            "goal":{"phase":"review","attempt":2,"limit":3}}},
            {"name":"search-traffic","mode":"goal","control_id":"third","attempts":3,"seen":false,"cwd":"work/site","every_minutes":10080,
            "timeout_seconds":3600,"enabled":false,"queued":false,"next_at":null,
            "last_run":{"id":9,"started_at":\(tick - 820),"finished_at":\(tick - 780),"state":"succeeded","exit_code":0,
            "goal":{"phase":"blocked","attempt":0,"limit":3}}},
            {"name":"check-links","control_id":"fourth","seen":true,"cwd":"work/site","every_minutes":30,"timeout_seconds":900,"enabled":true,
            "queued":false,"next_at":\(tick + 600),"last_run":{"id":6,"started_at":\(tick - 1250),
            "finished_at":\(tick - 1200),"state":"failed","exit_code":1}}]}
            """.utf8)
        })
        await schedule.reload()
        XCTAssertEqual(schedule.tasks.count, 4)
        try capture(ScheduledTasksView(model: schedule), size: NSSize(width: 760, height: 380),
                    name: "scheduled-tasks", output: output)
        let fromChat = ScheduledTasksModel()
        try fromChat.prepareGoal(from: "Leave pricing alone for this run.")
        guard case .newTask(let seed)? = fromChat.panel else { return XCTFail("Expected a Goal draft") }
        try capture(NewScheduledTaskView(model: schedule, fromActivity: seed, onDone: {}),
                    size: NSSize(width: 560, height: 640), name: "activity-goal", output: output)
        let timing = ScheduleTimingView(task: try XCTUnwrap(schedule.tasks.first { $0.name == "answer-css" }),
                                        model: schedule, onDone: {})
        try capture(timing, size: NSSize(width: 470, height: fittingHeight(timing, width: 470, max: 440)),
                    name: "edit-schedule", output: output)
        try capture(NewScheduledTaskView(model: schedule, initialMode: "command", onDone: {}), size: NSSize(width: 560, height: 610),
                    name: "scheduled-task-new", output: output)
        try captureAutomations(output, model: schedule, tick: tick)
        try await captureServerSchedules(output, tick: tick)
        try await captureClosedAgents(output)
        try await captureServerBoards(output)
        try await captureProjectChoice(output)
        let offer = SwarmOffer(SwarmTerms(helpers: 12, boxes: 2, dollars: 0.5), mostBoxes: 3, mostDollars: 1)
        try capture(SwarmTermsView(offer: offer).background(Tone.floor), size: NSSize(width: 320, height: 110), name: "swarm-terms", output: output)
        try await captureGroups(output)
        try captureSwarm(output, store: store)
        try captureStartup(output)
        try captureServerWork(output)
        try captureApprovals(output)
        try await captureWorkspace(store: store, output: output)
        try await captureWorkspace(store: SessionStore(previewSessions: []), output: output,
                             name: "workspace-empty", inspector: nil, captureNarrow: false)
        try await captureServerSwarm(output)
    }

    private func capturePhone(_ output: URL) throws {
        let since = Date(timeIntervalSinceReferenceDate: 813_402_000)
        var spec = LaunchSpec(label: "naib", kind: .claude, cwd: "/workspace/atlas")
        spec.naib = true
        let original = TerminalSessionFactory.surfaceOverride
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = original }
        let naib = TerminalSession(spec: spec, resume: false)
        naib.apply(.processStarted, source: "test", force: .working)
        let store = SessionStore(previewSessions: [naib])
        naib.store = store
        store.phoneModeSince = since
        store.requestPhoneHandoff()
        func popover(_ name: String) throws {
            let panel = PhoneModePopover(since: since, naib: naib, turnOff: {})
            let height = fittingHeight(panel, width: 300, max: 340)
            try capture(panel, size: NSSize(width: 300, height: height), name: name, output: output)
        }
        XCTAssertEqual(naib.phoneHandoff?.phase, .queued)
        try popover("phone-queued")
        naib.apply(.processStarted, source: "test", force: .idle)
        naib.sendQueuedNow(at: 0)
        naib.returnDue()
        XCTAssertEqual(naib.phoneHandoff?.phase, .submitted)
        try popover("phone-mode")

        let f = MessagingFixture([("atlas", .idle)])
        let agent = f["atlas"]
        f.store.phoneModeSince = since
        agent.inspectorMessage.draft = "Keep the navigation visible"
        XCTAssertTrue(agent.sendInspectorMessage(now: true))
        let pending = try XCTUnwrap(agent.pendingReturn?.message)
        agent.pendingReturn = nil
        f.store.messageOutcome(pending, to: agent, .uncertain)
        let composer = FollowUp(session: agent)
        let height = fittingHeight(composer, width: 300, max: 350)
        try capture(composer, size: NSSize(width: 300, height: height), name: "phone-recovery", output: output)
    }

    private func captureBusyDesk(_ output: URL) throws {
        let sessions = fixtures() + [
            sample("mobile-pages", kind: .agy, branch: "main", state: .working),
            sample("links", kind: .codex, branch: "main", state: .idle),
            sample("build", kind: .claude, branch: "main", state: .idle),
            sample("translations", kind: .codex, branch: "main", state: .failed("The local checks failed.")),
            sample("docs", kind: .claude, branch: "main", state: .idle)]
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        for agent in sessions { agent.store = store }
        let build = try XCTUnwrap(store.find("build"))
        store.find("api-contracts")?.delegation?.toldAt = .now
        build.backgroundJobs["check"] = .init(what: "Comparing mobile layouts", startedAt: .now.addingTimeInterval(1))
        build.backgroundShells = 1
        let mobile = try XCTUnwrap(store.find("mobile-pages"))
        mobile.spec.cloud = true
        mobile.activity = "Checking mobile navigation"
        _ = mobile.postLater("Only check small screens", from: nil)
        let view = StandupView(store: store, dismiss: {})
        try capture(view, size: NSSize(width: StandupView.width, height: fittingHeight(view, width: StandupView.width, max: 590)),
                    name: "standup-busy", output: output)
    }

    /// The tasks on the server: with a sentence being written, empty, and without an answer.
    private func captureServerSchedules(_ output: URL, tick: Int) async throws {
        let tasks = """
        {"worker_online":true,"schedules":[
        {"name":"check-checkout","cwd":"work/harbor","every_minutes":1440,"when":{"at":"09:00","days":["mon","tue","wed","thu","fri","sat","sun"],"zone":"\(ScheduleClock.zoneHere)"},
        "timeout_seconds":600,"enabled":true,"queued":false,"next_at":\(tick + 50_000),"last_run":{"id":7,"started_at":\(tick - 36_400),"finished_at":\(tick - 36_100),
        "state":"succeeded","exit_code":0},"kind":"claude","brief":"Check the checkout","project":"/home/u/work/harbor","version":"1","signed_in":true},
        {"name":"shrink-css","cwd":"work/harbor","every_minutes":60,"timeout_seconds":1200,"enabled":true,"queued":false,"next_at":\(tick + 900),"last_run":null,
        "kind":"codex","brief":"Shrink the CSS","project":"/home/u/work/harbor","version":"1","signed_in":false},
        {"name":"weekly-report","cwd":"work/sandtrout","every_minutes":10080,"timeout_seconds":600,"enabled":false,"queued":false,"next_at":null,"last_run":null,
        "kind":"claude","brief":"Write the report","project":"/home/u/work/sandtrout","version":"1","signed_in":true}]}
        """
        let full = try JSONDecoder().decode(BrainJSON.self, from: Data(tasks.utf8))
        let empty = BrainJSON.object(["schedules": .array([]), "worker_online": .bool(true)])
        for (name, answer, words) in [("server-tasks", full, "Check harbor's checkout every morning at 9"), ("server-tasks-question", full, "Check harbor's checkout"),
                                      ("server-tasks-empty", empty, ""), ("server-tasks-unreachable", nil, "")] as [(String, BrainJSON?, String)] {
            let model = ServerSchedulesModel(.init(run: { _, _ in if let answer { return answer } else { throw ActionProblem("Sandtrout's service on your server isn't running.") } },
                                                   folder: { _ in .failure(.init("no server")) }, projects: { [.init(name: "harbor", folder: "/home/u/work/harbor")] }))
            await model.loadProjects()
            await model.reload()
            model.request.words = words
            try capture(ServerSchedulesView(model: model), size: NSSize(width: 860, height: 620), name: name, output: output)
            if name == "server-tasks", let first = model.schedules.first {
                try capture(ScheduleEditView(schedule: first, model: model, onDone: {}), size: NSSize(width: 520, height: 420), name: "server-task-edit", output: output)
                try capture(ScheduleSignInView(kind: .codex, model: model, onDone: {}), size: NSSize(width: 460, height: 230), name: "server-task-sign-in", output: output)
            }
        }
    }

    private final class QuietLine: BrainConnection {
        func write(_ line: Data) {}
        func close() {}
    }

    /// The server's closed agents and a group it paused, from a service that says these lines.
    private func captureClosedAgents(_ output: URL) async throws {
        let original = TerminalSessionFactory.surfaceOverride, suite = "ClosedAgentsSnapshots"
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        Vault.use(MemorySecretStore())
        defer {
            TerminalSessionFactory.surfaceOverride = original
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        var tell: (@MainActor (BrainLinkEvent) -> Void)?
        let service = BrainService(doors: BrainService.Doors(
            hostID: { "vm-1" },
            run: { _ in BoxCommandResult(exitCode: 0, stdout: "Token for mac. It is shown once:\ntest-window-token-0123456789\n", stderr: "", timedOut: false) },
            dial: { events in
                tell = events
                return QuietLine()
            },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }), defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let store = SessionStore(previewSessions: [])
        store.followBrain(service)
        service.startIfOn(notifier: AttentionNotifier())
        try await eventually("it dials") { tell != nil }
        func say(_ line: String) throws { tell?(.lines([try XCTUnwrap(BrainLine(Data(line.utf8)))])) }
        func agent(_ number: Int, _ label: String, _ more: String) -> String {
            #"{"id":"\#(number)1111111-1111-4111-8111-111111111111","label":"\#(label)","kind":"claude","cwd":"/home/u/work/atlas","project":"/home/u/work/atlas","created_at":5,\#(more)}"#
        }
        let group = #"{"id":"33333333-3333-4333-8333-333333333333","name":"release","members":["11111111-1111-4111-8111-111111111111"],"paused":true,"paused_reason":"Waiting for the review of the checkout","created_at":5}"#
        try say(#"{"id":1,"result":{"protocol":1,"server_version":"0.1.0","capabilities":["agents"],"epoch":"e1","head":0}}"#)
        try say(#"{"id":2,"result":{"epoch":"e1","seq":1,"agents":[\#(agent(1, "api", #""state":"working""#))],"groups":[\#(group)],"messages":[],"approvals":[]}}"#)
        try say(#"{"id":3,"result":{"head":1}}"#)
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 336, height: 620), name: "group-paused-server", output: output)

        let now = Date().timeIntervalSince1970
        let closed = [agent(2, "checkout-fix", #""state":"exited","first_task":"Find out why the checkout shows an old price","closed_at":\#(now - 7_300),"closed_because":"closed""#),
                      agent(3, "landing-copy", #""state":"exited","first_task":null,"closed_at":\#(now - 200_000),"closed_because":"its usage limit was reached""#)]
        let full = try JSONDecoder().decode(BrainJSON.self, from: Data(#"{"agents":[\#(closed.joined(separator: ","))],"more":12}"#.utf8))
        let empty = BrainJSON.object(["agents": .array([]), "more": .int(0)])
        func list(_ name: String, words: String = "", _ answer: BrainReading?) async throws {
            let model = ClosedAgentsModel()
            model.query = words
            if let answer { await model.load(words, pause: .zero, read: { _ in answer }, unreachable: { "" }) }
            try capture(ClosedOnServer(store: store, service: service, model: model).background(Tone.floor), size: NSSize(width: 336, height: 220), name: "closed-server" + name, output: output)
        }
        try await list("", .gave(full))
        try await list("-empty", .gave(empty))
        try await list("-no-match", words: "login", .gave(empty))
        try await list("-loading", nil)
        try await list("-error", .refused("searching took too long; use other words or name the project"))
        tell?(.ended(code: 255, errors: "Connection reset"))
        try await list("-unreachable", .gave(full))
    }

    /// A group's messages and board and a project's board on the server: full, empty and with the connection lost.
    private func captureServerBoards(_ output: URL) async throws {
        let surface = TerminalSessionFactory.surfaceOverride
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }  // no terminal, no ssh
        defer { TerminalSessionFactory.surfaceOverride = surface }
        let suite = "InterfaceSnapshotBoards"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for isFull in [true, false] {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            let store = SessionStore(previewSessions: [])
            var line: BoardLine?
            let service = BrainService(doors: .init(
                hostID: { "vm-1" },
                run: { _ in BoxCommandResult(exitCode: 0, stdout: "Token for mac. It is shown once:\ntest-window-token-0123456789\n", stderr: "", timedOut: false) },
                dial: { tell in
                    let made = BoardLine(isFull: isFull, tell)
                    line = made
                    return made
                },
                sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }), defaults: UserDefaults(suiteName: suite)!)
            defer { service.stop() }
            store.followBrain(service)
            service.startIfOn(notifier: AttentionNotifier())
            try await eventually("the service is there") { service.session.isLive }
            let group = try XCTUnwrap(store.groups.first), member = try XCTUnwrap(store.sessions.first)
            let size = NSSize(width: 360, height: 620)
            let views: [(String, AnyView)] = [
                ("messages", AnyView(GroupChat(group: group, store: store))), ("board", AnyView(GroupChat(group: group, store: store, page: .board))),
                ("project", AnyView(BrainBoardView(brain: service, store: store, scope: .project("/srv/atlas"), agent: member, isSection: true).padding(Space.m)))]
            for (name, view) in views { try await captureAnswered(view, size: size, name: "server-\(name)" + (isFull ? "" : "-empty"), output: output) }
            guard isFull else { continue }
            line?.tell(.ended(code: 255, errors: "Connection reset"))
            for (name, view) in views { try await captureAnswered(view, size: size, name: "server-\(name)-lost", output: output) }
        }
    }

    private func captureAutomations(_ output: URL, model: ScheduledTasksModel, tick: Int) throws {
        try captureFirstRun(output)
        for mode in ["goal", "agent"] {
            try capture(NewScheduledTaskView(model: model, initialMode: mode, onDone: {}),
                        size: NSSize(width: 560, height: 610), name: "create-" + mode, output: output)
        }
        let run = ScheduledTask.Run(id: 7, startedAt: Date(timeIntervalSince1970: Double(tick - 125)),
                                    finishedAt: nil, state: .running, exitCode: nil,
                                    goal: .init(phase: "editing", attempt: 2, limit: 3))
        let info = AutomationThread.Evidence(base: "8a9d0cb2fbadc7906a7bce61e9049cd3", method: "gzip",
            metric: "Reduce the compressed size of the answer page stylesheet.",
            baseline: "1,286 bytes compressed", checks: ["Keep the layout and keyboard focus styles."],
            paths: ["web/answers.css"], search: "Check the common mobile breakpoint.",
            holdout: "Check narrow screens with a long heading.",
            notes: ["1. Kept. 1,286 → 1,181 gzip bytes. Both focus styles are intact.",
                    "2. Rejected. The small-screen rules changed.",
                    "Final check with 1 accepted direction. The long heading wraps and focus stays visible."])
        var sample = AutomationThread(key: "demo", revision: 2,
            brief: "Reduce the CSS sent to mobile answer pages. Keep the layout and keyboard focus states.",
            online: true, queued: false, stopping: false, truncated: false, history: [run],
            events: [
                .init(id: 1, created: .now.addingTimeInterval(-118), scope: "phase",
                      text: "Inspecting the project and choosing how to measure the goal", state: "planning", detail: ""),
                .init(id: 2, created: .now.addingTimeInterval(-110), scope: "progress",
                      text: "Measure • Compressed size of the answer page stylesheet", state: "reported", detail: ""),
                .init(id: 3, created: .now.addingTimeInterval(-90), scope: "now",
                      text: "Keep the visible focus ring on every link.", state: "submitted", detail: ""),
                .init(id: 4, created: .now.addingTimeInterval(-68), scope: "progress",
                      text: info.notes[0], state: "reported", detail: ""),
                .init(id: 5, created: .now.addingTimeInterval(-22), scope: "phase",
                      text: "Trying change 2 of 3", state: "editing", detail: "")],
            result: "", timeoutSeconds: 3600,
            evidence: .init(base: info.base, method: info.method, metric: info.metric, baseline: info.baseline,
                checks: info.checks, paths: info.paths, search: info.search, holdout: info.holdout, notes: [info.notes[0]]))
        let notes: [AutomationThread.Event] = [
            .init(id: 6, created: .now.addingTimeInterval(-15), scope: "next",
                  text: "Check headings in Chinese on narrow screens.", state: "pending", detail: ""),
            .init(id: 7, created: .now.addingTimeInterval(-5), scope: "next",
                  text: "Leave the pricing page alone.", state: "pending", detail: "")]
        sample.pendingNotes = notes
        try captureRun(sample, name: "automation-thread", output: output)
        let saved = PendingNotesView(notes: notes, canRemove: true, withdraw: { _ in })
        try capture(saved, size: NSSize(width: 390, height: fittingHeight(saved, width: 390, max: 420)),
                    name: "saved-notes", output: output)
        try captureLocalDraft(output)
        try captureOutcome(info, sample: sample, model: model, output: output)
    }

    /// The VM's side of the New Task form. Nil for the commands that aren't about projects.
    private nonisolated static func vmReply(_ command: ScheduleCommand, signIn: String = "ready", isOld: Bool = false) -> Data? {
        switch command {
        case .projects: return Data(#"{"folders":["work/site","work/notes"],"truncated":false}"#.utf8)
        case .setup where !isOld:
            return Data("""
            {"folders":[{"path":"work/site","github":"acme/site"},{"path":"work/notes","github":null}],"truncated":false,
            "codex":"\(signIn)","github":"\(signIn)","folder_state":null}
            """.utf8)
        default: return nil
        }
    }

    /// The form's project list, a project the VM lacks with missing sign-ins, and an older scheduler.
    private func captureProjectChoice(_ output: URL) async throws {
        let atlas = SandtroutProject(root: "/workspace/atlas", github: "acme/atlas")
        let projects = [atlas, SandtroutProject(root: "/workspace/site", github: "acme/site")]
        for isOld in [false, true] {
            let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
                if let reply = Self.vmReply(command, signIn: "signed_out", isOld: isOld) { return reply }
                guard command == .list else { throw ScheduleError.outdated("use this from Sandtrout") }
                return Data(#"{"worker_online":true,"jobs":[]}"#.utf8)
            }, projects: { projects })
            await model.reload()
            await model.loadProjects()
            await model.checkVM()
            XCTAssertEqual(model.vm?.isOutdated, isOld)
            var draft = ScheduleDraft(name: "mobile-speed", timeoutMinutes: "60", mode: "goal", brief: "Load answer pages faster.")
            draft.choose(atlas, path: nil, check: nil)
            model.newDraft = draft
            try capture(NewScheduledTaskView(model: model, onDone: {}), size: NSSize(width: 560, height: 640),
                        name: isOld ? "task-old-scheduler" : "task-missing-project", output: output)
            guard !isOld else { continue }
            let picker = ScheduleFolderPicker(model: model, forGoal: true, choose: { _ in })
            try capture(picker, size: NSSize(width: 320, height: fittingHeight(picker, width: 320, max: 420)),
                        name: "task-projects", output: output)
        }
    }

    private func captureLocalDraft(_ output: URL) throws {
        let model = ScheduledTasksModel(client: ScheduleClient { _, _ in throw CancellationError() })
        model.newDraft = ScheduleDraft(name: "mobile-speed", cwd: "work/site", timeoutMinutes: "60", mode: "goal",
                                       brief: "Reduce the CSS sent to mobile answer pages. Preserve the layout and focus styles.")
        try capture(NewScheduledTaskView(model: model, onDone: {}),
                    size: NSSize(width: 560, height: 610), name: "local-draft", output: output)
    }

    private func captureOutcome(_ info: AutomationThread.Evidence, sample: AutomationThread,
                                model: ScheduledTasksModel, output: URL) throws {
        let run = ScheduledTask.Run(id: 8, startedAt: .now.addingTimeInterval(-720), finishedAt: .now.addingTimeInterval(-480),
                                    state: .succeeded, exitCode: 0, goal: .init(phase: "review", attempt: 2, limit: 3))
        let patch = """
        Ready for review.
        --- patch ---
        diff --git a/web/answers.css b/web/answers.css
        --- a/web/answers.css
        +++ b/web/answers.css
        @@ -1,7 +1,5 @@
        -.answer h1 {
        -  overflow-wrap: anywhere;
        -}
        +.answer h1,
         .answer h2 {
           overflow-wrap: anywhere;
         }
         .answer a:focus-visible { outline: 2px solid currentColor; }
        """
        var finished = AutomationThread(key: "demo", revision: 2, brief: sample.brief, online: true, queued: false,
                                       stopping: false, truncated: false, history: [run], events: sample.events,
                                       result: patch + "\n", timeoutSeconds: 3600, evidence: info)
        finished.discussion = []
        finished.runBrief = sample.brief
        finished.evidence?.sizeChange = .init(before: 1286, after: 1181)
        try captureRun(finished, name: "automation-result", output: output)
        try captureRun(finished, name: "automation-changes", page: .patch, output: output)
        try captureRun(finished, name: "automation-plan", page: .plan, output: output)
        try captureDiscussion(finished, run: run, output: output)
        try captureMobileLab(finished, model: model, output: output)
        let blocked = ScheduledTask.Run(id: 9, startedAt: .now.addingTimeInterval(-820), finishedAt: .now.addingTimeInterval(-780),
                                        state: .succeeded, exitCode: 0, goal: .init(phase: "blocked", attempt: 0, limit: 3))
        let needsData = AutomationThread(key: "demo", revision: 2, brief: "Increase organic visits to answer pages.",
            online: true, queued: false, stopping: false, truncated: false, history: [blocked], events: [],
            result: "Unable to verify this goal. No patch.\nProvide a dated search performance export by page and query, or choose a check available in this checkout.",
            discussion: [])
        try captureRun(needsData, name: "automation-blocked", output: output)
    }

    private func captureMobileLab(_ finished: AutomationThread, model: ScheduledTasksModel, output: URL) throws {
        XCTAssertTrue(model.canChange)
        let saved = model.newDraft
        defer { model.newDraft = saved }
        let check = ScheduleClient.MobileCheck(folder: "work/website", base: String(repeating: "846ca2ed", count: 5),
                                               paths: ["web/Answer.tsx"], token: String(repeating: "d", count: 64))
        let brief = "Help readers see the answer sooner on mobile. Keep every heading, link and call to action."
        model.newDraft = ScheduleDraft(name: "mobile-speed", cwd: check.folder, timeoutMinutes: "60",
                                      mode: "goal", brief: brief, prepared: check, measureMobile: true)
        try capture(NewScheduledTaskView(model: model, onDone: {}),
                    size: NSSize(width: 560, height: 640), name: "mobile-goal", output: output)
        var evidence = AutomationThread.Evidence(base: check.base, method: "mobile_lcp",
            metric: "Show the largest visible element sooner on mobile.",
            baseline: "Measured noise of 2.1%. The required improvement was 5%.",
            checks: ["Headings, text, links, metadata and layout stay intact."], paths: check.paths,
            search: "Three fixed mobile pages.", holdout: "Three different pages, checked once at the end.",
            notes: ["Two reviewers checked the proposed changes."])
        evidence.mobileChange = .init(before: [1800, 2120, 1900], after: [1570, 1900, 1650], threshold: 0.05,
                                      pages: ["/answers/getting-started", "/answers/privacy", "/answers/sharing"])
        let report = """
        Ready for review.
        --- patch ---
        diff --git a/web/Answer.tsx b/web/Answer.tsx
        --- a/web/Answer.tsx
        +++ b/web/Answer.tsx
        @@ -8 +8 @@
        -  <img src={hero} alt={title} loading="lazy" />
        +  <img src={hero} alt={title} fetchPriority="high" />
        """
        let demo = AutomationThread(key: "demo", revision: 1, brief: brief, online: true, queued: false,
            stopping: false, truncated: false, history: finished.history, events: [], result: report + "\n",
            timeoutSeconds: 3600, runBrief: brief, evidence: evidence, discussion: [])
        try captureRun(demo, name: "mobile-result", output: output)
    }

    private func captureDiscussion(_ record: AutomationThread, run: ScheduledTask.Run, output: URL) throws {
        var thread = record
        thread.discussion = [
            .init(id: 21, created: .now.addingTimeInterval(-83), scope: "question",
                  text: "Why did you reject the second change?", state: "answered",
                  detail: "It changed the small-screen rules. The first change already saved 105 compressed bytes and preserved the focus styles. The patch contains only that first change."),
            .init(id: 22, created: .now.addingTimeInterval(-12), scope: "question",
                  text: "Does that mean the pages load faster?", state: "answering", detail: ""),
            .init(id: 23, created: .now.addingTimeInterval(-2), scope: "clarify",
                  text: "Focus on what the run actually measured.", state: "submitted", detail: "", questionId: 22)]
        let model = ScheduledTasksModel(client: ScheduleClient { _, _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        })
        try capture(RunDiscussionView(name: "answer-css", model: model, run: run, snapshot: thread, back: {}),
                    size: NSSize(width: 700, height: 590), name: "automation-discussion", output: output)
    }

    private func captureFirstRun(_ output: URL) throws {
        let task = ScheduledTask(name: "page-speed", cwd: "work/site", everyMinutes: 1440, timeoutSeconds: 3600,
                                 enabled: false, queued: false, nextAt: nil, lastRun: nil, mode: "goal",
                                 controlId: "initial", attempts: 3)
        let preview = AutomationThread(key: "demo", revision: 1,
            brief: "Reduce the CSS sent to mobile answer pages. Keep the layout and keyboard focus states.",
            online: true, queued: false, stopping: false, truncated: false, history: [], events: [], result: "",
            timeoutSeconds: 3600, discussion: [], pendingNotes: [], firstRun: task)
        try captureRun(preview, name: "first-run", output: output)
    }

    private func captureRun(_ thread: AutomationThread, name: String, page: AutomationRunView.Page? = nil, output: URL) throws {
        let example = thread.evidence?.method == "mobile_lcp" ? "mobile-speed" : "answer-css"
        let task = thread.firstRun?.name ?? (thread.active != nil ? "page-speed" : thread.evidence == nil ? "search-traffic" : example)
        let preview = ScheduledTasksModel(client: ScheduleClient { _, _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        })
        try capture(AutomationThreadView(name: task, model: preview, mode: "goal", onDone: {}, thread: thread, initialPage: page),
                    size: NSSize(width: 700, height: 590), name: name, output: output)
    }

    /// v2 coordination state the new surfaces show: Naib's plan, the team board, remembered
    /// answers and a queued message.
    private func v2State(_ store: SessionStore, sessions: [TerminalSession]) {
        var plan = NaibPlan()
        plan.goal = "Ship the workspace refresh"
        _ = plan.upsert([
            PlanTask(id: "t1", title: "Polish workspace layout", owner: "design-system", status: .done, note: "finished: 42 checks"),
            PlanTask(id: "t2", title: "Validate API contracts", owner: "api-contracts", deps: ["t1"], status: .running),
            PlanTask(id: "t3", title: "Navigation refresh", owner: "navigation", deps: ["t1"], status: .done),
            PlanTask(id: "t4", title: "Write the release notes", deps: ["t2", "t3"], folder: "/workspace/atlas"),
        ])
        store.naibBrain.plan = plan
        let builder = sessions[0], waiting = sessions[1]
        var board = TeamBoard()
        board.loaded = true
        _ = board.claim(["components/workspace.tsx"], owner: builder.id, label: builder.label, until: Date().addingTimeInterval(1800))
        _ = board.claim(["api/**/*.ts"], owner: waiting.id, label: waiting.label, until: Date().addingTimeInterval(1800))
        board.add(BoardNote(author: "api-contracts", text: "Empty responses now return 204, not 200 with []. Update callers.",
                            date: Date().addingTimeInterval(-600)))
        board.add(BoardNote(author: "design-system", text: "Workspace grid gap is 8pt everywhere; use Space.s.",
                            date: Date().addingTimeInterval(-120)))
        store.agentTools.boards["/workspace/atlas"] = board
        store.naibBrain.approvals.learn(project: "/workspace/atlas", key: "Bash(pnpm test)", answer: .always)
        store.naibBrain.approvals.learn(project: "/workspace/atlas", key: "Bash(git status)", answer: .approve)
        let framed = "Rebase on main before running the suite"
        waiting.store = store
        waiting.post(framed, from: MessageSender(builder))
        let navigation = sessions[2], now = Date()
        store.sentMessages.record(.init(messageID: "c3", target: navigation.label, preview: "Navigation tokens moved to Space.s; pull before editing",
                                        sentAt: now.addingTimeInterval(-540), outcome: .delivered, updatedAt: now.addingTimeInterval(-530)),
                                  from: builder.id)
        store.sentMessages.record(.init(messageID: "m2", target: "release-notes", preview: "Hold the notes until the API lands",
                                        sentAt: now.addingTimeInterval(-1500), outcome: .dropped("@release-notes was closed"),
                                        updatedAt: now.addingTimeInterval(-1200)),
                                  from: builder.id)
    }

    /// A group while it works, asks, asks in plain words and is done; then open, with its messages.
    private func captureGroups(_ output: URL) async throws {
        let claude = sample("papers", kind: .claude, branch: "main", state: .working), neon = sample("neon", kind: .agy, branch: "main", state: .working)
        let other = sample("navigation", kind: .claude, branch: "feat/navigation", state: .idle)
        claude.activity = "WebSearch: local-first sync"
        neon.activity = "Read: docs/sync.md"
        let builder = sample("api", kind: .claude, branch: "feat/api", state: .working), tester = sample("checks", kind: .codex, branch: "feat/api", state: .working)
        let sessions = [claude, neon, other, builder, tester]
        defer { sessions.forEach { $0.terminate() } }
        for session in sessions { terminalPixels(session, lines: [("@" + session.label, .accent), ("", .normal), ("  Reading…", .muted)]) }
        let store = SessionStore(previewSessions: sessions)
        sessions.forEach { $0.store = store }
        let group = try XCTUnwrap(store.createGroup("research", of: [claude, neon]))
        func sidebar(_ name: String) throws {
            try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 336, height: 620), name: "group-" + name, output: output)
        }
        try sidebar("working")
        claude.pendingQuestion = PendingQuestion.parse(toolInput: ["questions": [[
            "question": "Which sync engine should I go deep on?", "header": "Engine", "multiSelect": false,
            "options": [["label": "Automerge", "description": "Mature, larger documents"], ["label": "Yjs", "description": "Fast, plain text first"]],
        ]]])
        claude.apply(.processStarted, source: "visual fixture", force: .needsInput("Question"))
        try sidebar("asks")
        claude.pendingQuestion = nil
        claude.apply(.processStarted, source: "visual fixture", force: .idle)
        claude.summary = "Compared the two engines"
        neon.apply(.processStarted, source: "visual fixture", force: .idle)
        neon.summary = "Read the docs"
        neon.lastReply = "Both work offline.\n\nShould I also look at pricing?"
        try sidebar("asks-in-words")
        neon.settledReply = neon.replyCount
        try sidebar("done")
        let post = GroupMessage(text: "Compare notes before you write anything up.")
        store.groupDeliveries.record([.init(claude, .init(id: "demo1", outcome: .seen, reply: "")),
                                      .init(neon, .init(id: "demo2", outcome: .queued, reply: ""))], for: post)
        store.note(post, in: group.id)
        store.note(GroupMessage(from: "papers", text: "Automerge keeps full history; I have benchmarks for 10k edits."), in: group.id)
        store.note(GroupMessage(from: "neon", text: "Yjs is smaller on the wire. I'll take the network part."), in: group.id)
        store.choose(other)
        try await captureWorkspace(store: store, output: output, name: "group-none", inspector: nil, captureNarrow: false)
        store.setLayout(.grid)
        try await captureWorkspace(store: store, output: output, name: "group-all", inspector: nil, captureNarrow: false)
        let build = try XCTUnwrap(store.createGroup("build", of: [builder, tester]))
        store.open(try XCTUnwrap(store.groups.first))
        store.toggleBeside(build.id)
        try await captureWorkspace(store: store, output: output, name: "group-beside", inspector: nil, captureNarrow: false)
        store.setLayout(.grid)
        try await captureWorkspace(store: store, output: output, name: "group-everything", inspector: nil, captureNarrow: false)
        store.open(try XCTUnwrap(store.groups.first))
        try await captureWorkspace(store: store, output: output, name: "group-open", inspector: .group, captureNarrow: false)
    }

    /// The swarm: the page with two groups, with nothing yet and in a narrow window, the map with
    /// 60 groups and 1,000 agents, and the same as a list. The page draws the sample it is given,
    /// so no server is asked.
    private func captureSwarm(_ output: URL, store: SessionStore) throws {
        let page = NSSize(width: 1100, height: 860), narrow = NSSize(width: 480, height: 720)
        try capture(SwarmPage(store: store, preview: SwarmSamples.small), size: page, name: "swarm", output: output)
        try capture(SwarmPage(store: store, preview: SwarmSamples.empty), size: page, name: "swarm-empty", output: output)
        try capture(SwarmPage(store: store, preview: SwarmSamples.small), size: narrow, name: "swarm-narrow", output: output)
        // In a narrow window the chat comes first, and the map is a tab.
        try capture(SwarmPage(store: store, preview: SwarmSamples.small, opens: .swarm), size: narrow, name: "swarm-narrow-map", output: output)
        try capture(SwarmMap(snapshot: SwarmSamples.large, flights: [], focus: .constant(nil), open: { _ in }),
                    size: page, name: "swarm-large", output: output)
        try capture(SwarmMap(snapshot: SwarmSamples.small, flights: [], focus: .constant(.agent("web-lead")), open: { _ in }),
                    size: NSSize(width: 720, height: 720), name: "swarm-map", output: output)
        try capture(SwarmList(snapshot: SwarmSamples.large, open: { _ in }), size: NSSize(width: 720, height: 860), name: "swarm-list", output: output)
    }

    /// The same page with Naib on the server: its chat, a group at work, one that is done, and a
    /// question.
    private func captureServerSwarm(_ output: URL) async throws {
        let surface = TerminalSessionFactory.surfaceOverride, suite = "InterfaceSnapshotSwarm"
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }  // no terminal, no ssh
        Vault.use(MemorySecretStore())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer {
            TerminalSessionFactory.surfaceOverride = surface
            defaults.removePersistentDomain(forName: suite)
        }
        defaults.set(NaibPlace.server.rawValue, forKey: NaibPlace.key)
        let service = BrainService(doors: .init(
            hostID: { "vm-1" },
            run: { _ in BoxCommandResult(exitCode: 0, stdout: "Token for mac. It is shown once:\ntest-window-token-0123456789\n", stderr: "", timedOut: false) },
            dial: { SwarmLine($0) },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }), defaults: defaults)
        defer { service.stop() }
        let store = SessionStore(previewSessions: [])
        store.followBrain(service)
        service.startIfOn(notifier: AttentionNotifier())
        try await eventually("the service is there") { service.session.isLive && store.groups.count == 2 }
        try await captureAnswered(SwarmPage(store: store), size: NSSize(width: 1280, height: 860), name: "swarm-server", output: output)
        try await captureAnswered(SwarmPage(store: store, opens: .chat), size: NSSize(width: 480, height: 860), name: "swarm-server-chat", output: output)
    }

    /// Agents in their first moments: starting, waiting on folder trust, exited before their
    /// prompt, and crash-looping. The one already up shows no startup line.
    /// An agent of the server's service: its changed files, its limits and what it waits for.
    private func captureServerWork(_ output: URL) throws {
        func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }
        let now = Date(), soon = now.timeIntervalSince1970 + 5_400
        let record = try XCTUnwrap(BrainAgent(try json(#"""
        {"id":"a1","label":"checkout","kind":"codex","cwd":"/home/u/work/atlas","state":"working","created_at":5,"last_reply":"Rebuilt it.","waits_for":["pnpm build"],
        "result":{"status":"blocked","summary":"The payment keys are missing on the server.","tests":"41 passed","at":\#(now.timeIntervalSince1970)},
        "usage":{"cost_usd":null,"context_percent":61,"limits":[{"window":"5h","used_percent":93,"resets_at":\#(soon)},{"window":"week","used_percent":40,"resets_at":\#(soon * 1.0001)}],"at":\#(now.timeIntervalSince1970)}}
        """#)))
        let changes = try XCTUnwrap(BrainChanges(try json(#"""
        {"folder":"/home/u/work/atlas","branch":"feat/checkout","head":"1a2b3c4","commits":["1a2b3c4 Add the summary step","9f8e7d6 Split the form"],"more_commits":false,
        "files":[{"path":"src/checkout/Summary.tsx","added":2,"removed":1,"is_new":false},{"path":"src/checkout/total.ts","added":null,"removed":null,"is_new":true}],
        "file_count":2,"added":2,"removed":1,"uncommitted":1,"unpushed":2,"patch":"@@ -1,2 +1,3 @@\n-const total = 0\n+const total = sum(items)\n+const tax = total * rate\n export {}\n"}
        """#)))
        let agent = sample("checkout", kind: .codex, branch: "feat/checkout", state: .working)
        defer { agent.terminate() }
        agent.spec.cloud = true
        agent.spec.brain = BrainSeat(agent: "a1")
        agent.brainFacts = BrainFacts(record)
        agent.usage.contextPercent = 61
        agent.serverWork = ServerWork(facts: changes.facts, readAt: now)
        let store = SessionStore(previewSessions: [agent])
        agent.store = store
        let size = NSSize(width: 360, height: 740)
        try capture(ServerChangesView(session: agent, store: store, pane: InspectorPane(isShown: true), changes: changes, readAt: now), size: size, name: "server-changes", output: output)
        try capture(ServerChangesView(session: agent, store: store, pane: InspectorPane(isShown: true)), size: size, name: "server-changes-off", output: output)
        store.inspectorTab = .info
        try capture(InspectorView(store: store, actions: inertActions), size: size, name: "server-info", output: output)
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 336, height: 620), name: "server-sidebar", output: output)
    }

    private func captureStartup(_ output: URL) throws {
        let starting = sample("fresh-start", kind: .claude, branch: "feat/search", state: .starting)
        let trust = sample("new-folder", kind: .claude, branch: "feat/billing", state: .needsInput(TerminalSession.trustReason))
        let exited = sample("broken-config", kind: .codex, branch: "feat/export", state: .exited(1))
        let looping = sample("flaky-hooks", kind: .claude, branch: "feat/hooks", state: .exited(1))
        let ready = sample("ready", kind: .claude, branch: "feat/ready", state: .idle)
        let sessions = [starting, trust, exited, looping, ready]
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        store.startupHealth.sawReady(ready.id, startedAt: ready.createdAt)
        let now = Date()
        for _ in 0...StartupHealth.loopExits { store.startupHealth.sawExit(looping.id, startedAt: now, at: now) }
        // At the sidebar's narrowest, with usage meters: the footer's machine button still fits.
        store.rateLimits = RateLimits(fiveHourPercent: 34, fiveHourResets: now.addingTimeInterval(7200),
                                      sevenDayPercent: 12, sevenDayResets: now.addingTimeInterval(86400 * 3))
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 280, height: 720),
                    name: "sidebar-startup", output: output)
    }

    /// Requests too long for the card: closed, opened, and the first of two in line.
    private func captureApprovals(_ output: URL) throws {
        let long = sample("release-build", kind: .claude, branch: "feat/release", state: .working)
        let first = sample("two-waiting", kind: .claude, branch: "feat/search", state: .working)
        let sessions = [long, first]
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        sessions.forEach { $0.store = store }
        let command = "cd /workspace/atlas\npnpm install --frozen-lockfile\npnpm build\npnpm test\ntar -czf build.tgz dist\n"
            + "ls -la dist\necho packed\npnpm lint\nrm -rf dist node_modules\ngit status --short\necho done"
        store.registerApproval(for: long, source: "claude", payload: try permission(command)) { _ in }
        store.registerApproval(for: first, source: "claude", payload: try permission("pnpm test --filter search")) { _ in }
        store.registerApproval(for: first, source: "claude", payload: try permission("pnpm lint")) { _ in }
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 336, height: 620),
                    name: "sidebar-approvals", output: output)
        let request = try XCTUnwrap(long.pendingDetail)
        try capture(RequestText(request: request, open: .constant(true)).padding(Space.m).background(Tone.raised),
                    size: NSSize(width: 300, height: 260), name: "approval-opened", output: output)
    }

    private func permission(_ command: String) throws -> String {
        let payload: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": command]]
        return String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
    }

    private func localQueuePreview(store: SessionStore, disk: DiskWatch) -> HeavyQueue.Board {
        let now = Date()
        func job(_ id: pid_t, _ owner: String, _ program: String, _ age: TimeInterval, _ rank: Int?) -> HeavyQueue.Board.Entry {
            let session = store.sessions.first { $0.label == owner }?.id
            return .init(id: id, session: session, label: owner, program: program,
                         since: now.addingTimeInterval(-age), position: rank,
                         estimate: id == 101 ? .init(posted: now.addingTimeInterval(-20), minutes: 3) : nil)
        }
        let limit = StewardRules.heavyLimit(performanceCores: 8, pressure: .normal, thermal: .nominal, disk: disk.warning?.kind)
        return .init(capacity: limit.slots, entries: [
            job(101, "design-system", "swift", 268, nil),
            job(102, "api-contracts", "python3", 138, nil),
            job(103, "navigation", "node", 65, 1),
            job(104, "design-system", "node", 12, 2)
        ], reason: limit.reason)
    }

    private func machinePreview() -> (readout: MachineReadout, trend: MachineReadout.Trend?, orphans: [OrphanProcess]?) {
        var readout = MachineReadout()
        readout.takoBytes = 812 << 20
        readout.uptime = 26 * 3600
        readout.freeBytes = 9_400 << 20
        readout.totalBytes = 32 << 30
        readout.browser = (true, 6, 640 << 20)
        readout.agentCount = 3
        readout.agentBytes = 2_150 << 20
        readout.topAgents = [("design-system", 1_020 << 20), ("api-contracts", 730 << 20), ("navigation", 400 << 20)]
        readout.helpers = [("navigation", 11), ("design-system", 3), ("api-contracts", 3)]
        let orphan = OrphanProcess(pid: 48211, pgid: 48211, start: UInt64(Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1_000_000),
                                   command: "node /workspace/atlas/node_modules/.bin/vite --port 5174", memory: 182 << 20,
                                   why: "its terminal @web closed")
        return (readout, MachineReadout.Trend(start: 520 << 20, peak: 904 << 20, growing: false), [orphan])
    }

    private func worktreePreview() -> (entries: [WorktreeEntry], recent: [(date: Date, text: String)]) {
        let now = Date(), root = "/workspace/atlas", base = root + "/.claude/worktrees/"
        let unmerged = WorkAtRisk(uncommitted: 0, unmerged: 3), clean = WorkAtRisk(uncommitted: 0, unmerged: 0)
        func entry(_ name: String, _ branch: String, merged: Bool = false, dirty: Bool = false, inUse: Bool = false,
                   _ facts: WorktreeJanitor.Facts, usedBy: String? = nil) -> WorktreeEntry {
            WorktreeEntry(path: base + name, branch: branch, repoRoot: root, merged: merged, dirty: dirty, inUse: inUse,
                          decision: WorktreeJanitor.decision(facts, usedBy: usedBy, now: now))
        }
        let entries = [
            entry("design-system", "feat/interface", inUse: true, .init(inUse: true), usedBy: "design-system"),
            entry("search", "feat/search", dirty: true, .init(dirty: true, risk: unmerged)),
            entry("billing", "feat/billing", .init(risk: unmerged, idleSince: now.addingTimeInterval(-2 * 86400))),
            entry("old-spike", "spike/grid", merged: true, .init(risk: clean)),
            entry("export", "feat/export", .init(lock: .held(51207), risk: unmerged)),
        ]
        let recent = [(date: now.addingTimeInterval(-3 * 3600), text: "archived ~/workspace/atlas/.claude/worktrees/menu (nothing left to lose): archived"),
                      (date: now.addingTimeInterval(-26 * 3600), text: "lock cleared: ~/workspace/atlas/.claude/worktrees/ui-pass: its lock's pid 4411 is gone")]
        return (entries, recent)
    }

    private var inertActions: SessionActions {
        SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in },
                       close: { _ in }, review: { _ in })
    }

    private func fixtures() -> [TerminalSession] {
        let now = Date()
        let builder = sample("design-system", kind: .claude, branch: "feat/interface", state: .working)
        builder.agentStatus = "Refining the workspace experience"
        builder.activity = "Edit: components/workspace.tsx"
        builder.usage = UsageSnapshot(costUSD: 0.84, contextPercent: 34, model: "Opus")
        builder.tasks = TaskProgress(subjects: ["layout": "Polish workspace layout", "tests": "Check keyboard navigation"],
                                     completed: ["layout"], order: ["layout", "tests"])
        builder.spec.agentSessionId = "84c601df-792d-4af1-9d19-ff863c0dd4e7"
        builder.runningSubagents = ["a1": Subagent(type: "Explore", startedAt: now.addingTimeInterval(-150)),
                                    "a2": Subagent(type: "code-reviewer", startedAt: now.addingTimeInterval(-40))]
        builder.timeline = [
            TimelineEvent(date: now.addingTimeInterval(-240), kind: .prompt, text: "Make the workspace feel focused, clear, and fast."),
            TimelineEvent(date: now.addingTimeInterval(-180), kind: .edit, text: "Updated workspace layout and spacing."),
            TimelineEvent(date: now.addingTimeInterval(-120), kind: .tool, text: "pnpm test --filter workspace"),
            TimelineEvent(date: now.addingTimeInterval(-90), kind: .test, text: "Tests passed · 42 checks"),
            TimelineEvent(date: now.addingTimeInterval(-30), kind: .edit, text: "Refining keyboard navigation and focus states."),
        ]
        builder.lastViewedAt = now.addingTimeInterval(-200)
        terminalPixels(builder, lines: [
            ("claude · design-system", .accent),
            ("", .normal),
            ("› Refine the workspace experience", .normal),
            ("", .normal),
            ("  ✓ Workspace layout and spacing", .success),
            ("  ✓ Clearer session states", .success),
            ("  ✓ 42 checks passed", .success),
            ("", .normal),
            ("  Editing components/workspace.tsx", .normal),
            ("  Reviewing keyboard focus behavior…", .muted),
        ])

        let waiting = sample("api-contracts", kind: .codex, branch: "feat/api", state: .needsInput("Run the API test suite?"))
        waiting.agentStatus = "Ready to verify the API changes"
        let call = PendingToolCall(tool: "Bash", input: ["command": "pnpm test --filter api"], cwd: nil, workspace: nil)
        waiting.pendingRequest = call.summary
        waiting.pendingCall = call
        // Handed to Naib, so its card shows the Naib tag.
        waiting.delegation = Delegation(scope: .turn, note: "prefer pnpm")
        terminalPixels(waiting, lines: [
            ("codex · api-contracts", .accent),
            ("", .normal),
            ("  Updated API response validation.", .normal),
            ("  Added coverage for empty responses.", .normal),
            ("", .normal),
            ("  Approval requested", .attention),
            ("  pnpm test --filter api", .normal),
            ("", .normal),
            ("  Waiting for your decision.", .muted),
        ])

        let review = sample("navigation", kind: .claude, branch: "feat/navigation", state: .idle)
        review.summary = "Navigation refresh ready for review"
        review.readyForReview = true
        review.finishedUnseen = true
        review.diffStat = DiffStat(added: 142, removed: 38, files: 5)
        review.testEvidence = TestEvidence(passed: true, summary: "42 checks passed", date: now)
        terminalPixels(review, lines: [
            ("claude · navigation", .accent),
            ("", .normal),
            ("  ✓ Navigation refresh complete", .success),
            ("", .normal),
            ("  5 files changed  ·  +142 −38", .normal),
            ("  42 checks passed", .success),
            ("", .normal),
            ("  Ready for your review.", .muted),
        ])

        var serverSpec = LaunchSpec(label: "atlas-web", kind: .server, cwd: "/workspace/atlas", command: "pnpm dev")
        serverSpec.port = 5173
        let server = TerminalSession(spec: serverSpec, resume: false)
        server.ports = [5173]
        server.git = GitInfo(project: "atlas", branch: "main", root: "/workspace/atlas", isWorktree: false, mainRoot: "/workspace/atlas")
        return [builder, waiting, review, server]
    }

    private func sample(_ label: String, kind: SessionKind, branch: String, state: AgentState) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: kind, cwd: "/workspace/atlas")
        spec.baseBranch = "main"
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "visual fixture", force: state)
        session.git = GitInfo(project: "atlas", branch: branch, root: "/workspace/atlas", isWorktree: true, mainRoot: "/workspace/atlas")
        return session
    }

    private enum TerminalTone { case normal, muted, accent, success, attention }

    /// Inert text stands in for terminal pixels while the native production tile stays intact.
    private func terminalPixels(_ session: TerminalSession, lines: [(String, TerminalTone)]) {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 18, height: 18)
        text.translatesAutoresizingMaskIntoConstraints = false
        let content = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        for (line, tone) in lines {
            let color: NSColor
            switch tone {
            case .normal: color = Theme.terminalForeground
            case .muted: color = Ink.muted
            case .accent: color = Ink.accent
            case .success: color = NSColor(Palette.running)
            case .attention: color = NSColor(Palette.attention)
            }
            content.append(NSAttributedString(string: line + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]))
        }
        text.textStorage?.setAttributedString(content)
        session.surface.addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: session.surface.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: session.surface.trailingAnchor),
            text.topAnchor.constraint(equalTo: session.surface.topAnchor),
            text.bottomAnchor.constraint(equalTo: session.surface.bottomAnchor),
        ])
    }

    private func captureWorkspace(store: SessionStore, output: URL, name: String = "workspace",
                                  inspector: InspectorTab? = .activity, captureNarrow: Bool = true) async throws {
        // The production controller uses autosaved geometry. Restore only its geometry keys.
        let defaults = UserDefaults.standard
        let prior = defaults.dictionaryRepresentation().filter { geometryKey($0.key) }
        defer {
            for key in defaults.dictionaryRepresentation().keys where geometryKey(key) {
                if let value = prior[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        let controller = MainWindowController(store: store)
        let window = try XCTUnwrap(controller.window)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1440, height: 900))
        defer {
            (window.contentViewController?.children.first as? NSSplitViewController)?.splitView.autosaveName = nil
            window.setFrameAutosaveName("")
            window.delegate = nil
            window.close()
        }
        for session in store.sessions { store.onSurfaceChange?(session) }
        store.onStatusChange?()
        // Let the main queue finish restoring the split view before opening Activity.
        await Task.yield()
        settle(window.contentView)
        if let inspector {
            let selected = try XCTUnwrap(store.selected)
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                controller.showInspector(for: selected, tab: inspector)
            }
            await Task.yield()
            XCTAssertEqual(store.inspectorTab, inspector)
            settle(window.contentView)
        }
        let content = try XCTUnwrap(window.contentView)
        settle(content.superview)
        try validateWorkspaceLayout(controller, inspectorShown: inspector != nil)
        // The theme frame includes the real toolbar and titlebar in this view-based capture.
        try write(content.superview ?? content, name: name, output: output)

        if captureNarrow {
            if inspector != nil {
                await NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    controller.toggleInspector()
                }
                await Task.yield()
                settle(content)
            }
            window.setContentSize(NSSize(width: 780, height: 600))
            settle(content.superview)
            try validateWorkspaceLayout(controller, inspectorShown: false)
            try write(content.superview ?? content, name: name + "-narrow", output: output)
        }
    }

    private func validateWorkspaceLayout(_ controller: MainWindowController, inspectorShown: Bool) throws {
        let split = try XCTUnwrap(controller.window?.contentViewController?.children.first as? NSSplitViewController)
        let inspector = try XCTUnwrap(split.splitViewItems.last)
        XCTAssertEqual(!inspector.isCollapsed, inspectorShown)
        let bounds = split.splitView.bounds.insetBy(dx: -1, dy: -1)
        for item in split.splitViewItems where !item.isCollapsed {
            let pane = item.viewController.view
            let frame = pane.convert(pane.bounds, to: split.splitView)
            XCTAssertFalse(pane.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.height, 0)
            XCTAssertTrue(bounds.contains(frame), "Visible pane escapes the workspace: \(frame)")
        }
        for tile in descendants(of: TileView.self, in: split.view) where !tile.isHidden {
            let frame = tile.frame
            XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
            XCTAssertGreaterThanOrEqual(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.height, 0)
            let parent = try XCTUnwrap(tile.superview)
            XCTAssertTrue(parent.bounds.insetBy(dx: -1, dy: -1).contains(frame),
                          "Visible terminal escapes its canvas: \(frame)")
        }
    }

    private func descendants<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        var matches: [T] = []
        for child in root.subviews {
            if let match = child as? T { matches.append(match) }
            matches.append(contentsOf: descendants(of: type, in: child))
        }
        return matches
    }

    private func geometryKey(_ key: String) -> Bool {
        key.contains("TakoMain") || key.contains("KuronamiWorkspace.v3")
    }

    /// Offscreen windows are never ordered front, made key, or activated.
    private func stage<Content: View>(_ view: Content, size: NSSize) -> (host: NSView, window: NSWindow) {
        // The panes' fill comes from their AppKit backing in the app; stand in for it here so a
        // capture isn't transparent.
        // Glass is composited by the window server, which an offscreen capture never reaches: it
        // came out as a blank white sheet. Captures draw floating surfaces solid.
        let host = NSHostingView(rootView: view.background(Tone.deep).environment(\.colorScheme, .dark)
            .environment(\.solidSurfaces, true))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.deep
        window.contentView = host
        return (host, window)
    }

    /// For a view that asks a service first: its answer comes while this waits.
    private func captureAnswered<Content: View>(_ view: Content, size: NSSize, name: String, output: URL) async throws {
        let (host, window) = stage(view, size: size)
        defer { window.close() }
        settle(host)
        try await Task.sleep(for: .milliseconds(300))
        settle(host)
        try write(host, name: name, output: output)
    }

    private func capture<Content: View>(_ view: Content, size: NSSize, name: String, output: URL) throws {
        let (host, window) = stage(view, size: size)
        defer { window.close() }
        settle(host)
        if name == "automation-changes" {
            XCTAssertTrue(hasPatch(host), "The review must show the actual file and change on first draw.")
        }
        try write(host, name: name, output: output)
    }

    private func hasPatch(_ view: NSView) -> Bool {
        if let diff = view as? NSTextView, diff.string.contains("web/answers.css"),
           diff.string.contains(".answer h1,") { return true }
        return view.subviews.contains(where: hasPatch)
    }

    /// The height a view asks for at `width`, capped at `max`.
    private func fittingHeight<Content: View>(_ view: Content, width: CGFloat, max: CGFloat) -> CGFloat {
        let probe = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        probe.frame = NSRect(x: 0, y: 0, width: width, height: max)
        settle(probe)
        let height = probe.fittingSize.height
        return height > 0 ? min(height, max) : max
    }

        private func settle(_ view: NSView?) {
        for _ in 0..<12 {
            view?.needsLayout = true
            view?.layoutSubtreeIfNeeded()
            view?.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
    }

    private func write(_ view: NSView, name: String, output: URL) throws {
        XCTAssertGreaterThan(view.bounds.width, 0, "\(name) has no width")
        XCTAssertGreaterThan(view.bounds.height, 0, "\(name) has no height")
        // Always 2x, whatever display the test runs on, so captures are sharp in the README.
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                                   pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                                  "\(name) has no bitmap")
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(view.bounds.width))
        XCTAssertGreaterThanOrEqual(image.pixelsHigh, Int(view.bounds.height))
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1_000, "\(name) capture is unexpectedly empty")
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
    }

    /// Sandtrout Link: Settings with a friend paired and one nearby mid-pairing, and the dock's panel
    /// with an answer waiting for approval and the conversation so far.
    private func captureLink(_ output: URL) throws {
        let link = SandtroutLink(directory: nil)
        link.setEnabled(true)
        link.setName("Ann")
        link.addPeer(name: "Alex", key: LinkIdentity.generate().publicKey)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        link.showPreview(nearby: [SandtroutLink.Nearby(name: "Sam", fingerprint: "5a3e00c1d2e3f405", endpoint: endpoint)],
                         pairing: SandtroutLink.Pairing(name: "Sam", fingerprint: "5a3e00c1d2e3f405", code: "482913", phase: .comparing, incoming: true))
        try capture(LinkSettings(link: link), size: NSSize(width: 560, height: 560), name: "link-settings", output: output)

        let alex = link.peers[0]
        link.showPreview(nearby: [], pairing: nil)
        link.inbox = [
            LinkInboxItem(id: "q-1", peerName: "Alex", kind: .ask, text: "Is the auth refactor on main yet? I want to rebase the billing branch.",
                          requestID: "r-1", incoming: true),
        ]
        link.approvals = [LinkApproval(id: "m-2", peer: alex, message: LinkMessage(kind: .answer, id: "m-2",
            text: "Not yet: @api is on the last two files of the auth refactor, tests green so far. Expect it on main in about an hour.",
            requestID: "q-1"))]
        try capture(LinkPanel(link: link, send: { _, _ in nil }, deny: { _ in }), size: NSSize(width: 380, height: 330),
                    name: "link-panel", output: output)
    }
}

/// The server's service, as far as its boards need it.
@MainActor
private final class BoardLine: BrainConnection {
    let isFull: Bool
    let tell: @MainActor (BrainLinkEvent) -> Void

    init(isFull: Bool, _ tell: @escaping @MainActor (BrainLinkEvent) -> Void) { (self.isFull, self.tell) = (isFull, tell) }

    func close() {}

    func write(_ line: Data) {
        guard let asked = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = asked["id"] as? Int else { return }
        let api = "11111111-1111-4111-8111-111111111111", web = "22222222-2222-4222-8222-222222222222", group = "33333333-3333-4333-8333-333333333333"
        let now = Int(Date().timeIntervalSince1970)
        func agent(_ id: String, _ label: String) -> String {
            #"{"id":"\#(id)","label":"\#(label)","kind":"claude","cwd":"/srv/atlas","project":"/srv/atlas","tmux":"tako-\#(label)","state":"idle","created_at":5,"depth":0}"#
        }
        func note(_ number: Int, _ board: String, _ kind: String, _ author: String, _ text: String) -> String {
            #"{"id":"n\#(number)","board":"\#(board)","number":\#(number),"kind":"\#(kind)","author":"\#(author)","author_id":null,"text":"\#(text)","at":\#(now - 3600 + number * 60)}"#
        }
        let notes = isFull ? [
            note(1, "group:" + group, "note", "web", "The cart page reads its prices from /api/cart, not from the page itself."),
            note(2, "group:" + group, "decision", "mac", "Prices are kept in cents everywhere."),
            note(3, "project:/srv/atlas", "note", "docs", "The README names every script now."),
            note(4, "project:/srv/atlas", "decision", "mac", "No new packages without asking.")].joined(separator: ",") : ""
        let claims = isFull ? #"{"id":"c1","project":"/srv/atlas","path":"src/checkout/**","agent":"\#(api)","label":"api","at":\#(now - 600),"until":\#(now + 3000)}"# : ""
        let history = isFull ? """
        {"id":"p1","at":\(now - 900),"sender":{"kind":"client","label":"mac"},"text":"Check the checkout together, and write down what you decide.","to_group":true,
         "targets":[{"message":"m1","label":"api","state":"read"},{"message":"m2","label":"web","state":"queued"}]},
        {"id":"m3","at":\(now - 600),"sender":{"kind":"agent","label":"api"},"text":"I take the server side. Can you do the page?","to_group":false,"targets":[{"message":"m3","label":"web","state":"read"}]}
        """ : ""
        let result: String
        switch asked["method"] as? String {
        case "hello": result = #"{"protocol":1,"server_version":"0.1.0","capabilities":["agents","board"],"epoch":"e1","head":0}"#
        case "snapshot":
            result = #"{"epoch":"e1","seq":1,"agents":[\#(agent(api, "api")),\#(agent(web, "web"))],"groups":[{"id":"\#(group)","name":"checkout","lead":null,"members":["\#(api)","\#(web)"],"paused":false,"created_at":5}],"notes":[\#(notes)],"claims":[\#(claims)],"messages":[],"approvals":[]}"#
        case "subscribe": result = #"{"head":1}"#
        case "group.history": result = #"{"history":[\#(history)]}"#
        case "board.read": result = #"{"board":"","notes":[\#(notes)],"claims":[\#(claims)]}"#
        default: result = "{}"
        }
        let text = #"{"id":\#(id),"result":\#(result)}"#.replacingOccurrences(of: "\n", with: " ")
        // As over a real line: after whoever asked waits for it.
        Task { @MainActor in if let line = BrainLine(Data(text.utf8)) { tell(.lines([line])) } }
    }
}

/// The app reads its logos from its bundle, and one built only for these captures has none: then
/// every agent is a letter and Naib is missing. They come from the repository instead.
private enum MarkFiles {
    static func find() { _ = exchanged }

    private static let exchanged: Void = {
        guard let own = class_getInstanceMethod(Bundle.self, #selector(Bundle.url(forResource:withExtension:subdirectory:))),
              let ours = class_getInstanceMethod(Bundle.self, #selector(Bundle.snapshotURL(forResource:withExtension:subdirectory:)))
        else { return XCTFail("The captures can't look for the logos") }
        method_exchangeImplementations(own, ours)
    }()

    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/Mark")
}

private extension Bundle {
    @objc func snapshotURL(forResource name: String?, withExtension type: String?, subdirectory: String?) -> URL? {
        // Exchanged: this calls the system's own.
        if let found = snapshotURL(forResource: name, withExtension: type, subdirectory: subdirectory) { return found }
        guard subdirectory == "Mark", let name, let type else { return nil }
        let file = MarkFiles.folder.appendingPathComponent(name + "." + type)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
}

/// A service with Naib, a group at work and one that is done.
private final class SwarmLine: BrainConnection {
    let tell: @MainActor (BrainLinkEvent) -> Void

    init(_ tell: @escaping @MainActor (BrainLinkEvent) -> Void) { self.tell = tell }

    func close() {}

    func write(_ line: Data) {
        guard let asked = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = asked["id"] as? Int else { return }
        let result: String
        switch asked["method"] as? String {
        case "hello": result = #"{"protocol":1,"server_version":"0.1.0","capabilities":["agents","organizer"],"epoch":"e1","head":0}"#
        case "snapshot": result = Self.snapshot
        case "subscribe": result = #"{"head":1}"#
        default: result = "{}"
        }
        let text = #"{"id":\#(id),"result":\#(result)}"#.replacingOccurrences(of: "\n", with: " ")
        // As over a real line: after whoever asked waits for it.
        Task { @MainActor in if let line = BrainLine(Data(text.utf8)) { tell(.lines([line])) } }
    }

    private static func uuid(_ digit: Int) -> String { "\(digit)1111111-1111-4111-8111-111111111111" }

    private static func agent(_ number: Int, _ label: String, _ kind: String, _ state: String, _ more: String = "") -> String {
        #"{"id":"\#(uuid(number))","label":"\#(label)","kind":"\#(kind)","cwd":"/srv/atlas","project":"/srv/atlas","tmux":"tako-\#(label)","state":"\#(state)","created_at":\#(number),"depth":0\#(more)}"#
    }

    private static func group(_ number: Int, _ name: String, _ members: [Int]) -> String {
        #"{"id":"\#(uuid(number))","name":"\#(name)","lead":"\#(uuid(members[0]))","members":[\#(members.map { "\"" + uuid($0) + "\"" }.joined(separator: ","))],"paused":false,"created_at":\#(number)}"#
    }

    private static var snapshot: String {
        let now = Int(Date().timeIntervalSince1970), naib = uuid(9)
        func line(_ id: String, _ ago: Int, _ text: String) -> String {
            #"{"id":"\#(id)","sender":{"kind":"client","label":"mac"},"target":"\#(naib)","target_label":"naib","text":"\#(text)","state":"read","created_at":\#(now - ago)}"#
        }
        let agents = [
            agent(9, "naib", "claude", "idle", #","organizer":true"#),
            agent(1, "checkout-lead", "claude", "working", #","activity":"Joining the summary step to the form""#),
            agent(2, "prices", "codex", "needs_you", #","reason":"May I add a column to orders?""#),
            agent(3, "price-tests", "claude", "working", #","activity":"Running 41 tests""#),
            agent(4, "docs-lead", "claude", "idle", #","last_reply":"The guide is written.""#),
            agent(5, "docs-links", "agy", "idle", #","last_reply":"All 212 links work.""#)]
        let messages = [line("m1", 1_900, "Please get the new checkout ready, and update the guide while you are at it."), line("m2", 300, "How far is the checkout?")]
        let replies = [
            #"{"id":"r1","text":"Two rings are on it. Checkout has three makers, docs has two.","at":\#(now - 1_800)}"#,
            #"{"id":"r2","text":"The form and the summary step are joined. @prices needs a yes from you before it changes the database.","at":\#(now - 240)}"#]
        let request = #"{"id":"a1","kind":"permission","agent":"\#(uuid(2))","agent_label":"prices","tool":"Bash","summary":"pnpm db:migrate","detail":{"command":"pnpm db:migrate"},"is_cut":false,"can_always":false,"lasting_rule":null,"state":"pending","created_at":\#(now - 200)}"#
        return #"{"epoch":"e1","seq":1,"agents":[\#(agents.joined(separator: ","))],"groups":[\#(group(7, "checkout", [1, 2, 3])),\#(group(8, "docs", [4, 5]))],"messages":[\#(messages.joined(separator: ","))],"replies":[\#(replies.joined(separator: ","))],"approvals":[\#(request)]}"#
    }
}

/// Made-up swarms, the same every time.
enum SwarmSamples {
    static let empty = SwarmSnapshot(pools: [], agents: [:])

    /// Two groups, one with a question for the owner, and one agent in no group.
    static let small: SwarmSnapshot = {
        let web = [
            agent("web-lead", .claude, .working, "Combining the screens", "web", lead: true), agent("web-settings", .claude, .working, "Rewording errors", "web"),
            agent("web-sidebar", .claude, .working, "Fixing row spacing", "web"), agent("web-menus", .codex, .asks, "Keep the old menu?", "web"),
            agent("web-tables", .claude, .done, "Tables are ready", "web"), agent("web-charts", .agy, .failed, "The build failed", "web"),
        ]
        let checkout = [
            agent("price-bug", .claude, .working, "Reading the cart", "checkout", lead: true), agent("price-tests", .codex, .working, "Writing a test", "checkout"),
            agent("price-review", .claude, .resting, "", "checkout"),
        ]
        return snapshot([("web", true, web), ("checkout", true, checkout), ("atlas", false, [agent("install-test", .claude, .resting, "", "project:atlas")])])
    }()

    /// 60 groups with 1,000 agents: a few very large, most small, and every state somewhere.
    static let large: SwarmSnapshot = {
        let sizes = [120, 80, 60, 40] + Array(repeating: 13, count: 28) + Array(repeating: 12, count: 28)
        let kinds: [SessionKind] = [.claude, .codex, .agy]
        let groups = sizes.enumerated().map { group, size -> (String, Bool, [SwarmAgent]) in
            let name = "group-\(group + 1)"
            let agents = (0..<size).map { index -> SwarmAgent in
                let state = largeState(group: group, index: index)
                return agent("\(name)-\(index + 1)", kinds[(group + index) % kinds.count], state,
                             state == .working ? "Working on part \(index + 1)" : "", name, lead: index == 0)
            }
            return (name, true, agents)
        }
        return snapshot(groups)
    }()

    /// Every tenth group is finished; a question is rare, as in real use.
    private static func largeState(group: Int, index: Int) -> SwarmState {
        if group % 10 == 9 { return .done }
        switch (group * 7 + index) % 97 {
        case 0: return .asks
        case 1: return .failed
        case 2..<45: return .working
        case 45..<75: return .done
        default: return .resting
        }
    }

    /// `pool`: the pool's id. A group's is its own; a project's is "project:<name>".
    private static func agent(_ name: String, _ kind: SessionKind, _ state: SwarmState, _ doing: String, _ pool: String, lead: Bool = false) -> SwarmAgent {
        SwarmAgent(id: name, label: name, kind: kind, state: state, doing: doing, isLead: lead, poolID: pool)
    }

    private static func snapshot(_ groups: [(String, Bool, [SwarmAgent])]) -> SwarmSnapshot {
        let pools = groups.map { name, isGroup, agents in
            SwarmPool(id: (isGroup ? "" : "project:") + name, name: name, agentIDs: agents.map(\.id), isGroup: isGroup, isPaused: false)
        }
        let agents = groups.flatMap(\.2)
        return SwarmSnapshot(pools: pools, agents: Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) }))
    }
}
