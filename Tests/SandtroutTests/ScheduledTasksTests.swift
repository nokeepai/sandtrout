import Foundation
import XCTest
@testable import Sandtrout

/// Scheduled tasks: what reaches the automation host's shell, how its answers are read, and that
/// an answer that comes late or a used name never undoes something.
final class ScheduledTasksTests: XCTestCase {
    private static func job(_ name: String, enabled: Bool = false, queued: Bool = false, run: String = "null") -> String {
        """
        {"name":"\(name)","cwd":"work/repo","every_minutes":60,"timeout_seconds":900,"enabled":\(enabled),\
        "queued":\(queued),"next_at":\(enabled ? "1800000000" : "null"),"last_run":\(run)}
        """
    }

    private static func list(_ jobs: String...) -> Data { Data("{\"jobs\":[\(jobs.joined(separator: ","))]}".utf8) }

    private func task(_ json: String) throws -> ScheduledTask {
        try ScheduleClient.decode(ScheduledTask.self, from: Data(json.utf8))
    }

    private func draft(_ change: (inout ScheduleDraft) -> Void = { _ in }) -> ScheduleDraft {
        var draft = ScheduleDraft(name: "seo", cwd: "work/repo", program: "/usr/bin/env",
                                  argumentLines: "python3\na b; rm -rf $HOME\n")
        change(&draft)
        return draft
    }

    @MainActor
    func testActivityCopiesOnlyTheUnsentTextAndNeedsAnExplicitVMFolder() throws {
        let model = ScheduledTasksModel(client: ScheduleClient { _, _ in
            XCTFail("Preparing a draft must not submit anything")
            throw ScheduleError.unexpectedReply
        })
        let text = "Keep the links intact.\nFocus on mobile."
        try model.prepareGoal(from: text)
        guard case .newTask(let draft)? = model.panel else { return XCTFail("Missing preview") }
        var seed = try XCTUnwrap(draft)
        XCTAssertEqual(seed, ScheduleDraft(timeoutMinutes: "60", mode: "goal", brief: text))
        XCTAssertNil(model.newDraft)
        seed.name = "mobile"
        XCTAssertThrowsError(try seed.definition())
        seed.cwd = "work/site"
        let job = try seed.definition()
        XCTAssertFalse(job.enabled)
        XCTAssertEqual(job.everyMinutes, 1_440)
        XCTAssertTrue(job.argv.isEmpty)
        XCTAssertEqual(job.automation?.brief, text)
        model.panel = nil
        XCTAssertNil(model.newDraft)
    }

    @MainActor
    func testActivityCannotReplaceAKeptDraftOrAnOpenPanel() throws {
        let model = ScheduledTasksModel()
        XCTAssertThrowsError(try model.prepareGoal(from: " \n "))
        XCTAssertNil(model.panel)
        model.newDraft = draft()
        XCTAssertThrowsError(try model.prepareGoal(from: "New goal"))
        XCTAssertEqual(model.newDraft, draft())
        XCTAssertNil(model.panel)
        model.newDraft = nil
        model.panel = .log("existing")
        XCTAssertThrowsError(try model.prepareGoal(from: "New goal"))
        XCTAssertEqual(model.panel?.id, "log:existing")
    }

    func testGoalTurnEstimateIncludesPlanningAndTheIndependentFinalCheck() {
        XCTAssertEqual(ScheduleDraft.maxGoalTurns("1"), 4)
        XCTAssertEqual(ScheduleDraft.maxGoalTurns("3"), 8)
        XCTAssertEqual(ScheduleDraft.maxGoalTurns("5"), 12)
        XCTAssertNil(ScheduleDraft.maxGoalTurns("0"))
        XCTAssertNil(ScheduleDraft.maxGoalTurns("6"))
        XCTAssertNil(ScheduleDraft.maxGoalTurns(String(Int.max)))
    }

    // MARK: - Commands

    func testSSHAsksNothingPinsTheHostAndForwardsNothing() throws {
        let arguments = try ScheduleClient.arguments(for: .run("seo"))
        for option in ["BatchMode=yes", "StrictHostKeyChecking=yes", "ClearAllForwardings=yes", "ForwardAgent=no",
                       "ForwardX11=no", "ControlPath=none", "PermitLocalCommand=no"] {
            let index = try XCTUnwrap(arguments.firstIndex(of: option), option)
            XCTAssertEqual(arguments[index - 1], "-o")
        }
        XCTAssertEqual(Array(arguments.suffix(2)), ["tako-automation", "/usr/local/bin/tako-schedule run seo"])
    }

    func testOnlyPlainNamesReachTheRemoteShell() {
        XCTAssertTrue(ScheduleCommand.isValidName("a" + String(repeating: "0", count: 47)))
        for name in ["", "Seo", "1seo", "-seo", "a b", "a;id", "a$(id)", "a\n", "é", "aé", "a" + String(repeating: "b", count: 48)] {
            XCTAssertFalse(ScheduleCommand.isValidName(name), name)
            XCTAssertThrowsError(try ScheduleCommand.logs(name).remoteLine(), name)
        }
    }

    // MARK: - Answers

    func testReadsATaskAndItsLastRun() throws {
        let run = #"{"id":7,"started_at":1799999000,"finished_at":1799999060,"state":"timed_out","exit_code":-9}"#
        let read = try task(Self.job("seo", enabled: true, run: run))
        XCTAssertEqual(read.nextAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(read.lastRun?.state, .timedOut)
        XCTAssertEqual(read.lastRun?.exitCode, -9)
        XCTAssertFalse(read.isBusy)
        XCTAssertEqual(read.intervalText, "Every hour")
        XCTAssertEqual(read.nextText(now: Date(timeIntervalSince1970: 1_800_000_000 - 720)), "In 12m")
        XCTAssertTrue(try task(Self.job("seo", queued: true)).isBusy)
    }

    func testReadsALogOfATaskThatNeverRan() throws {
        let log = try ScheduleClient.decode(ScheduleLog.self, from: Data(#"{"name":"seo","run":null,"log":""}"#.utf8))
        XCTAssertNil(log.run)
    }

    func testFailuresSayWhatHappened() {
        func error(_ result: ChildProcess.Result, _ command: ScheduleCommand = .list) -> ScheduleError? {
            do { _ = try ScheduleClient.output(of: result, for: command); return nil } catch { return error as? ScheduleError }
        }
        let refused = Data("Warning: a banner\n{\"error\": \"No job named seo\"}\n".utf8)
        XCTAssertEqual(error(.init(errors: refused, exitCode: 1)), .refused("No job named seo"))
        XCTAssertEqual(error(.init(errors: Data("Host key verification failed.\r\n".utf8), exitCode: 255)),
                       .unreachable("Host key verification failed."))
        XCTAssertEqual(error(.init(timedOut: true), .run("seo")), .timedOut(mayHaveChanged: true))
        XCTAssertEqual(error(.init(timedOut: true)), .timedOut(mayHaveChanged: false))
        XCTAssertNil(error(.init(output: Data("{}".utf8), exitCode: 0)))
        let older = Data("usage: tako-schedule [-h]\ntrout-schedule: error: argument action: invalid choice: 'copy' (choose from list, put)\n".utf8)
        XCTAssertEqual(error(.init(errors: older, exitCode: 2), .copy), .outdated("copy projects from Sandtrout"))
        XCTAssertEqual(ScheduleError.outdated("copy projects from Sandtrout").description,
                       "Update the scheduler on your server to copy projects from Sandtrout.")
    }

    // MARK: - The project and what the VM lacks

    private static let site = SandtroutProject(root: "/code/site", github: "Acme/site")
    private static let projects = Data(#"{"folders":["work/site","work/api"],"truncated":false}"#.utf8)

    private static func setup(codex: String = "ready", github: String = "ready", state: String = "null", folders: String = "") -> Data {
        Data("""
        {"folders":[\(folders)],"truncated":false,"codex":"\(codex)","github":"\(github)","folder_state":\(state)}
        """.utf8)
    }

    private func goal(_ change: (inout ScheduleDraft) -> Void = { _ in }) -> ScheduleDraft {
        draft { $0.mode = "goal"; $0.brief = "Load faster"; change(&$0) }
    }

    func testAProjectIsFoundByItsGitHubNameThenByItsFolderName() {
        var vm = ScheduleVM()
        XCTAssertEqual(vm.place(of: Self.site), .missing)
        vm.folders = [.init(path: "work/site", github: "other/site"), .init(path: "work/website", github: "acme/Site")]
        XCTAssertEqual(vm.place(of: Self.site), .ready("work/website"))
        vm.folders.removeLast()
        XCTAssertEqual(vm.place(of: Self.site), .taken("work/site"), "Another project must not pass for this one")
        // An older scheduler doesn't say where a folder came from.
        vm.folders = [.init(path: "work/site")]
        XCTAssertEqual(vm.place(of: Self.site), .ready("work/site"))
        XCTAssertEqual(vm.place(of: SandtroutProject(root: "/code/sit", github: nil)), .missing)
        vm.folders = [.init(path: "work/fork", github: "acme/site"), .init(path: "work/site", github: "acme/site")]
        XCTAssertEqual(vm.place(of: Self.site), .ready("work/site"))
    }

    func testOnlyAPlainGitHubAddressAndASafeNameLeaveTheMac() throws {
        XCTAssertEqual(Self.site.source, .init(url: "https://github.com/Acme/site.git", name: "site"))
        XCTAssertEqual(SandtroutProject(root: "/code/my site", github: "acme/web").source?.name, "web")
        XCTAssertNil(SandtroutProject(root: "/code/local", github: nil).source)
        for name in ["..", ".git", "-x", "a/b", "a b", "", "a\n"] { XCTAssertFalse(SandtroutProject.isFolderName(name), name) }
        XCTAssertEqual(try ScheduleCommand.setup.remoteLine(), "/usr/local/bin/tako-schedule setup")
        XCTAssertEqual(try ScheduleCommand.copy.remoteLine(), "/usr/local/bin/tako-schedule copy")
        XCTAssertTrue(ScheduleCommand.copy.changesHost)
        XCTAssertFalse(ScheduleCommand.setup.changesHost)
        XCTAssertGreaterThan(ScheduleCommand.copy.timeout, ScheduleCommand.list.timeout)
    }

    func testAMissingProjectMustBeCopiedBeforeATaskCanUseIt() throws {
        var task = goal()
        task.choose(Self.site, path: nil, check: nil)
        XCTAssertEqual(task.projectName, "site")
        XCTAssertThrowsError(try task.definition()) {
            XCTAssertEqual(($0 as? ScheduleDraft.Problem)?.message, "site isn’t on the VM yet. Copy it there first.")
        }
        task.choose(Self.site, path: "work/website", check: nil)
        XCTAssertEqual(try task.definition().cwd, "work/website")
        task.typeFolder("other/place")
        XCTAssertNil(task.project)
        XCTAssertEqual(task.projectName, "place")
    }

    @MainActor
    func testCopyingSendsTheProjectOnceAndAFailureSaysWhy() async throws {
        let refusal = "There is already a folder named site on the VM. Nothing was changed."
        for works in [true, false] {
            let sent = Sent()
            let model = ScheduledTasksModel(client: ScheduleClient { command, input in
                await sent.add(command)
                switch command {
                case .list: return Self.list()
                case .projects: return Data(#"{"folders":[],"truncated":false}"#.utf8)
                case .setup: return Self.setup()
                case .copy:
                    let json = try JSONSerialization.jsonObject(with: try XCTUnwrap(input)) as? NSDictionary
                    XCTAssertEqual(json, ["url": "https://github.com/Acme/site.git", "name": "site"])
                    guard works else { throw ScheduleError.refused(refusal) }
                    return Data(#"{"path":"work/site"}"#.utf8)
                default: throw ScheduleError.unexpectedReply
                }
            })
            await model.reload()
            await model.checkVM()
            XCTAssertEqual(model.vm?.place(of: Self.site), .missing)
            let path = await model.copy(Self.site)
            XCTAssertEqual(path, works ? "work/site" : nil)
            XCTAssertEqual(model.vm?.place(of: Self.site), works ? .ready("work/site") : .missing)
            XCTAssertEqual(model.copyProblem?.message, works ? nil : refusal)
            XCTAssertNil(model.copying)
            let copies = await sent.commands.filter { $0 == .copy }
            XCTAssertEqual(copies.count, 1)
        }
    }

    func testMissingSignInsAreNamedWithTheirFixAndUnknownOnesDoNotBlock() throws {
        func levels(_ draft: ScheduleDraft, _ vm: ScheduleVM) -> [ScheduleNeed.Level] { ScheduleNeed.all(for: draft, on: vm).map(\.level) }
        var vm = ScheduleVM()
        XCTAssertEqual(levels(goal(), vm), [.unknown, .unknown])
        (vm.codex, vm.github) = (.signedOut, .signedOut)
        let needs = ScheduleNeed.all(for: goal(), on: vm)
        XCTAssertEqual(needs.map(\.level), [.blocks, .warns])
        XCTAssertTrue(try XCTUnwrap(needs[0].fix).hasSuffix("-t tako-automation 'bash -lc \"codex login --device-auth\"'"))
        XCTAssertTrue(try XCTUnwrap(needs[1].fix).contains("gh auth login"))
        // A plain command needs neither to run.
        XCTAssertEqual(levels(draft(), vm), [.warns])
        XCTAssertEqual(levels(draft { $0.program = "codex"; $0.argumentLines = "exec\n-" }, vm), [.blocks, .warns])
        XCTAssertEqual(levels(draft { $0.program = "gh" }, vm), [.blocks])
        (vm.codex, vm.github) = (.notInstalled, .notInstalled)
        XCTAssertTrue(ScheduleNeed.all(for: goal(), on: vm).allSatisfy { $0.fix?.hasSuffix("< scripts/dedicated/tools/bootstrap.sh") == true })
        (vm.codex, vm.github) = (.ready, .ready)
        XCTAssertEqual(levels(goal(), vm), [])
    }

    func testAGoalNeedsAGitProjectAndOtherTasksDoNot() {
        var vm = ScheduleVM()
        (vm.codex, vm.github) = (.ready, .ready)
        let cases: [(ScheduleSetup.FolderState, Bool, Bool)] = [(.git, false, false), (.plain, true, false),
                                                                (.empty, true, false), (.missing, true, true), (.unknown, false, false)]
        for (state, goalBlocked, agentBlocked) in cases {
            vm.folderStates = ["work/repo": state]
            XCTAssertEqual(ScheduleNeed.all(for: goal(), on: vm).contains { $0.level == .blocks }, goalBlocked, state.rawValue)
            XCTAssertEqual(ScheduleNeed.all(for: goal { $0.mode = "agent" }, on: vm).contains { $0.level == .blocks }, agentBlocked, state.rawValue)
        }
        vm.folderStates = ["work/repo": .plain]
        XCTAssertTrue(ScheduleNeed.all(for: goal(), on: vm)[0].text.hasPrefix("repo isn’t a Git project."))
    }

    @MainActor
    func testATaskThatCannotRunIsNeverSent() async throws {
        for (reply, creates) in [(Self.setup(codex: "signed_out"), false), (Self.setup(state: "\"plain\""), false),
                                 (Self.setup(codex: "something new", github: "signed_out", state: "\"git\""), true)] {
            let sent = Sent()
            let model = ScheduledTasksModel(client: ScheduleClient { command, input in
                await sent.add(command)
                switch command {
                case .list: return Self.list()
                case .setup:
                    XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(input)) as? NSDictionary, ["cwd": "work/repo"])
                    return reply
                default: return Data(Self.job("seo").utf8)
                }
            })
            do {
                try await model.create(goal())
                XCTAssertTrue(creates)
            } catch { XCTAssertFalse(creates, "\(error)") }
            let commands = await sent.commands
            XCTAssertEqual(commands, creates ? [.list, .setup, .put] : [.list, .setup])
        }
    }

    @MainActor
    func testAnOlderSchedulerStillListsProjectsAndCreatesTasks() async throws {
        let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
            switch command {
            case .list: return Self.list()
            case .projects: return Self.projects
            case .put: return Data(Self.job("seo").utf8)
            default: throw ScheduleError.outdated("use this from Sandtrout")
            }
        }, projects: { [Self.site] })
        await model.reload()
        await model.loadProjects()
        await model.checkVM()
        let vm = try XCTUnwrap(model.vm)
        XCTAssertTrue(vm.isOutdated)
        XCTAssertNil(model.vmProblem)
        XCTAssertEqual(vm.place(of: Self.site), .ready("work/site"))
        XCTAssertEqual(model.otherFolders, ["work/api"])
        let needs = ScheduleNeed.all(for: goal { $0.cwd = "work/site" }, on: vm)
        XCTAssertEqual(needs.map(\.level), [.unknown])
        XCTAssertTrue(needs[0].text.contains("Update the scheduler on your server"))
        try await model.create(goal { $0.cwd = "work/site" })
        XCTAssertEqual(model.tasks.map(\.name), ["seo"])
    }

    // MARK: - Stopping a run

    private static let running = #"{"id":7,"started_at":1799999000,"finished_at":null,"state":"running","exit_code":null}"#

    private static func versioned(_ job: String, mode: String = "command") -> String {
        job.replacingOccurrences(of: "{\"name\"", with: "{\"control_id\":\"v1\",\"mode\":\"\(mode)\",\"name\"")
    }

    @MainActor
    func testStopIsForARunningCommandAndNamesItsVersion() async throws {
        XCTAssertTrue(try task(Self.versioned(Self.job("seo", run: Self.running))).canStop)
        XCTAssertFalse(try task(Self.versioned(Self.job("seo", run: Self.running), mode: "goal")).canStop)
        XCTAssertFalse(try task(Self.job("seo", run: Self.running)).canStop, "Without a version nothing can be stopped safely")
        XCTAssertFalse(try task(Self.versioned(Self.job("seo"))).canStop)
        let model = ScheduledTasksModel(client: ScheduleClient { command, input in
            if command == .manage("seo") {
                XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(input)) as? NSDictionary,
                               ["action": "stop", "control_id": "v1"])
            }
            let job = Self.versioned(Self.job("seo", run: Self.running))
            return command == .list ? Self.list(job) : Data(job.utf8)
        })
        await model.reload()
        await model.stop(try XCTUnwrap(model.tasks.first))
        XCTAssertNil(model.message)
        XCTAssertTrue(model.busy.isEmpty)
    }

    @MainActor
    func testAnOlderSchedulerThatCannotStopSaysToUpdateButAFinishedRunDoesNot() async throws {
        let ended = Self.running.replacingOccurrences(of: "running", with: "succeeded")
        for stillRuns in [true, false] {
            let refused = Sent()
            let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
                if command == .manage("seo") {
                    await refused.add(command)
                    throw ScheduleError.refused("This action is no longer available. Refresh the task list.")
                }
                let isOver = await !refused.commands.isEmpty && !stillRuns
                return Self.list(Self.versioned(Self.job("seo", run: isOver ? ended : Self.running)))
            })
            await model.reload()
            await model.stop(try XCTUnwrap(model.tasks.first))
            XCTAssertEqual(model.message, stillRuns ? "seo: Update the scheduler on your server to stop a running command from Sandtrout." : nil)
            XCTAssertEqual(model.tasks.first?.canStop, stillRuns)
        }
    }

    // MARK: - Telling about failed runs

    private func ran(_ id: Int, _ state: String, at finished: Int = 1_800_000_100, name: String = "seo") throws -> ScheduledTask {
        try task(Self.job(name, run: #"{"id":\#(id),"started_at":1799999000,"finished_at":\#(finished),"state":"\#(state)","exit_code":1}"#))
    }

    func testEachNewFailedRunIsToldOnceAndOldOnesNever() throws {
        var failures = ScheduleFailures(since: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(failures.news(in: [try ran(3, "failed", at: 1_799_999_990)]), [], "It failed before Sandtrout started")
        XCTAssertEqual(failures.news(in: [try ran(4, "failed")]).map(\.name), ["seo"])
        XCTAssertEqual(failures.news(in: [try ran(4, "failed")]), [])
        XCTAssertEqual(failures.news(in: [try ran(5, "succeeded")]), [])
        XCTAssertEqual(failures.news(in: [try ran(6, "interrupted")]), [], "The owner stopped it")
        XCTAssertEqual(failures.news(in: [try ran(7, "timed_out"), try ran(8, "failed", name: "docs")]).count, 2)
        XCTAssertEqual(failures.news(in: [try ran(4, "failed")]), [], "A late answer brings nothing back")
        var seen = try ran(9, "failed")
        seen.seen = true
        XCTAssertEqual(failures.news(in: [seen]), [])
    }

    @MainActor
    func testTheWatchAsksOnlyWithAVMAndLessOftenWhileItIsUnreachable() async throws {
        let sent = Sent()
        let client = ScheduleClient { command, _ in
            await sent.add(command)
            throw ScheduleError.unreachable("")
        }
        await ScheduleWatch(client: client, isConfigured: { false }).poll()
        let none = await sent.commands
        XCTAssertEqual(none, [])
        let watch = ScheduleWatch(client: client, isConfigured: { true })
        watch.onFailure = { _ in XCTFail("An unreachable VM is no failed run") }
        XCTAssertEqual(watch.nextPause, 300)
        for _ in 0..<6 { await watch.poll() }
        XCTAssertEqual(watch.nextPause, 3600)
    }

    @MainActor
    func testAFailureBecomesOneBannerThatOpensItsTask() async throws {
        let failed = try ran(4, "failed")
        let sink = RecordingNotificationSink()
        let notifier = AttentionNotifier(sink: sink)
        let run = #"{"id":4,"started_at":1799999000,"finished_at":1800000100,"state":"failed","exit_code":1}"#
        let client = ScheduleClient { _, _ in Self.list(Self.job("seo", run: run)) }
        let watch = ScheduleWatch(client: client, since: Date(timeIntervalSince1970: 1_800_000_000), isConfigured: { true })
        watch.onFailure = { notifier.postScheduleFailure($0) }
        await watch.poll()
        await watch.poll()
        watch.read([failed])
        XCTAssertEqual(sink.requests.map(\.content.title), ["seo failed"])
        XCTAssertEqual(sink.requests.first?.content.userInfo["schedule"] as? String, "seo")

        let model = ScheduledTasksModel(client: client)
        model.open("seo")
        XCTAssertNil(model.panel, "The list isn't here yet")
        await model.reload()
        XCTAssertEqual(model.panel?.id, "log:seo")
        model.panel = .newTask(nil)
        model.open("seo")
        XCTAssertEqual(model.panel?.id, "new", "An open form stays")
    }

    // MARK: - New tasks

    func testANewTaskIsOffAndKeepsEachLineAsOneArgument() throws {
        let data = try JSONEncoder().encode(draft { $0.stdin = "line 1\nline 2" }.definition())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["name", "every_minutes", "cwd", "argv", "timeout_seconds", "enabled", "stdin"])
        XCTAssertEqual(json["argv"] as? [String], ["/usr/bin/env", "python3", "a b; rm -rf $HOME"])
        XCTAssertEqual(json["enabled"] as? Bool, false)
        XCTAssertEqual(json["timeout_seconds"] as? Int, 900)
        XCTAssertEqual(json["stdin"] as? String, "line 1\nline 2")
    }

    func testTheFormRefusesWhatTheHostWould() {
        let wrong = [draft { $0.name = "Seo" }, draft { $0.cwd = "/tmp" }, draft { $0.cwd = "~/work" }, draft { $0.program = "\n" },
                     draft { $0.cwd = "work/../foo" }, draft { $0.program = "npm test" }, draft { $0.program = "" },
                     draft { $0.argumentLines = "a\n\nb" }, draft { $0.everyMinutes = "0" }, draft { $0.everyMinutes = "1.5" },
                     draft { $0.timeoutMinutes = "1441" }, draft { $0.stdin = String(repeating: "x", count: 65_536) }]
        for draft in wrong { XCTAssertThrowsError(try draft.definition(), "\(draft.name) \(draft.cwd) \(draft.everyMinutes)") }
        XCTAssertThrowsError(try draft().definition(existing: ["seo"]))
        XCTAssertNoThrow(try draft().definition(existing: ["other"]))
    }

    @MainActor
    func testANameTakenMeanwhileIsNotReplaced() async {
        let sent = Sent()
        let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
            await sent.add(command)
            return Self.list(Self.job("seo"))
        })
        do {
            try await model.create(draft())
            XCTFail("replaced a task")
        } catch { XCTAssertTrue(error is ScheduleDraft.Problem) }
        let commands = await sent.commands
        XCTAssertEqual(commands, [.list])
    }

    // MARK: - The window's state

    func testAgentIgnoresInactiveCommandFields() throws {
        var task = draft()
        task.mode = "agent"
        task.stdin = "inactive"
        XCTAssertThrowsError(try task.definition())
        task.brief = "Measure mobile speed"
        let agent = try task.definition()
        XCTAssertTrue(agent.argv.isEmpty)
        XCTAssertEqual(agent.stdin, "")
        XCTAssertEqual(agent.automation?.brief, task.brief)
        XCTAssertFalse(agent.enabled)
        task.mode = "climb"
        XCTAssertThrowsError(try task.definition())
    }

    func testGoalSendsOnlyItsBriefAndAttempts() throws {
        var goal = draft { $0.mode = "goal"; $0.stdin = "inactive" }
        XCTAssertThrowsError(try goal.definition())
        goal.brief = "Make answer pages load faster"
        for attempts in ["1", "5"] {
            goal.attempts = attempts
            XCTAssertNoThrow(try goal.definition())
        }
        for attempts in ["0", "6", "2.5", ""] {
            goal.attempts = attempts
            XCTAssertThrowsError(try goal.definition(), attempts)
        }
        goal.attempts = "4"
        let data = try JSONEncoder().encode(try goal.definition())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["argv"] as? [String], [])
        XCTAssertEqual(json["stdin"] as? String, "")
        XCTAssertEqual(json["enabled"] as? Bool, false)
        XCTAssertEqual(json["automation"] as? NSDictionary,
                       ["brief": "Make answer pages load faster", "goal": ["attempts": 4]] as NSDictionary)
    }

    func testMobileCheckRequiresOptInForThisExactProject() throws {
        let check = ScheduleClient.MobileCheck(folder: "work/site", base: String(repeating: "a", count: 40),
                                               paths: ["web/page.css"], token: String(repeating: "b", count: 64))
        var goal = draft { $0.mode = "goal"; $0.brief = "Reduce mobile load time" }
        goal.choose(check.folder, check: check)
        XCTAssertEqual(goal.availableCheck, check)
        XCTAssertNil(try goal.definition().automation?.goal?.mobile)
        goal.measureMobile = true
        XCTAssertEqual(try goal.definition().automation?.goal?.mobile, check.token)
        goal.mode = "agent"
        XCTAssertNil(try goal.definition().automation?.goal)
        goal.mode = "goal"
        goal.cwd = "work/site-2"
        XCTAssertNil(goal.availableCheck)
        XCTAssertThrowsError(try goal.definition())
        goal.choose(check.folder, check: check)
        XCTAssertFalse(goal.measureMobile)
        goal.choose(check.folder, check: .init(folder: check.folder, base: check.base, paths: check.paths, token: "bad"))
        XCTAssertNil(goal.availableCheck)
    }

    func testOnlyThreeImprovedMobilePairsClearingNoiseCanShowAGain() throws {
        typealias Measurement = AutomationThread.Evidence.MobileChange
        let before = [2000.0, 2200.0, 2400.0]
        // The median of paired gains is 10%. Comparing medians would give about 13.6%.
        let sample = Measurement(before: before, after: [1900, 1980, 1680], threshold: 0.05)
        let gain = try XCTUnwrap(sample.confirmedGain)
        XCTAssertTrue(abs(gain - 0.10) < 0.00001)
        XCTAssertEqual(sample.page(1), "Page 2")
        var labeled = sample
        labeled.pages = ["/guide", "/pricing", "/about"]
        XCTAssertEqual(labeled.page(1), "/pricing")
        XCTAssertNil(Measurement(before: before, after: [1900, 1980, 1680], threshold: 0.11).confirmedGain)
        XCTAssertNil(Measurement(before: before, after: [2001, 1980, 1680], threshold: 0.05).confirmedGain)
        XCTAssertNil(Measurement(before: before, after: [1900, 1980], threshold: 0.05).confirmedGain)
        XCTAssertNil(Measurement(before: before, after: [0, 1980, 1680], threshold: 0.05).confirmedGain)
        XCTAssertNil(Measurement(before: before, after: [1900, 1980, 1680], threshold: 0).confirmedGain)
    }

    func testOtherKindsOfTaskSendNoGoal() throws {
        XCTAssertEqual(ScheduleDraft().mode, "command")
        XCTAssertNil(try draft().definition().automation)
        let agent = draft { $0.mode = "agent"; $0.brief = "Check the docs" }
        XCTAssertNil(try agent.definition().automation?.goal)
    }

    func testGoalSuggestsALongerLimitButKeepsATypedOne() {
        var task = ScheduleDraft()
        task.mode = "goal"
        task.suggestTimeout(replacing: "command")
        XCTAssertEqual(task.timeoutMinutes, "60")
        task.mode = "agent"
        task.suggestTimeout(replacing: "goal")
        XCTAssertEqual(task.timeoutMinutes, "15")
        task.timeoutMinutes = "45"
        task.mode = "goal"
        task.suggestTimeout(replacing: "agent")
        XCTAssertEqual(task.timeoutMinutes, "45")
    }

    func testModesAreNamedAndOnlyCommandsHaveNoThread() throws {
        for (mode, name) in [("goal", "Goal"), ("agent", "Maker"), ("climb", "Climb"), ("command", "Command")] {
            let job = try task(Self.job("seo").replacingOccurrences(of: "{\"name\"", with: "{\"mode\":\"\(mode)\",\"name\""))
            XCTAssertEqual(job.modeName, name)
            XCTAssertEqual(job.isAutomation, mode != "command")
        }
        XCTAssertFalse(try task(Self.job("seo")).isAutomation)
    }

    @MainActor
    func testThreadScopesPinLiveDeliveryAndPreservePatch() async throws {
        let data = Data(#"""
        {"key":"k","revision":3,"online":true,"queued":false,"stopping":false,"truncated":false,
        "brief":"speed","events":[],"result":"review\n--- patch ---\n+line  \n",
        "history":[{"id":17,"started_at":123,"finished_at":null,"state":"running","exit_code":null}]}
        """#.utf8)
        let model = ScheduledTasksModel(client: ScheduleClient { command, input in
            if command == .thread("speed", nil) { return data }
            guard command == .direct("speed"), let input,
                  let json = try JSONSerialization.jsonObject(with: input) as? [String: Any],
                  json["run_id"] as? Int == 17, json["text"] as? String == "a; $(b)",
                  json["include_thread"] as? Bool == true,
                  json["revision"] as? Int == 3 else { throw ScheduleError.unexpectedReply }
            return Data(#"{"id":1}"#.utf8)
        })
        let snapshot = try await model.thread("speed", run: nil)
        XCTAssertEqual(snapshot.patch, "+line  \n")
        let now = AutomationRequest(snapshot, scope: .now, text: "a; $(b)")
        XCTAssertEqual(now.runId, 17)
        XCTAssertNil(AutomationRequest(snapshot, scope: .next, text: "later").runId)
        XCTAssertEqual(AutomationRequest(snapshot, scope: .stop, text: "").runId, 17)
        let legacy = try await model.direct("speed", now)
        XCTAssertEqual(legacy.id, 1)
        XCTAssertNil(legacy.thread)
        XCTAssertThrowsError(try ScheduleCommand.direct("a; echo").remoteLine())
        XCTAssertEqual(try ScheduleCommand.thread("speed", 3).remoteLine(), "/usr/local/bin/tako-schedule thread speed 3")
    }

    @MainActor
    func testReceiptIncludesTheThreadAndRefusesAnotherTasksSnapshot() async throws {
        let initial = try conversation(6, phase: "editing")
        let note = AutomationRequest(initial, scope: .now, text: "Keep the links")
        let expected = initial.key
        for key in [expected, "replacement"] {
            let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
                guard command == .direct("speed") else { throw ScheduleError.badName }
                return Data("""
                {"id":81,"thread":{"key":"\(key)","revision":1,"online":true,"queued":false,"stopping":false,
                "truncated":false,"brief":"Faster pages","history":[{"id":6,"started_at":1,"state":"running"}],
                "events":[{"id":81,"scope":"now","created":4,"text":"Keep the links","state":"pending","detail":""}],
                "result":""}}
                """.utf8)
            })
            do {
                let reply = try await model.direct("speed", note)
                XCTAssertEqual(key, expected)
                XCTAssertEqual(reply.thread?.receipt(reply.id), "Waiting for maker.")
            } catch ScheduleError.unexpectedReply {
                XCTAssertNotEqual(key, expected)
            }
        }
    }

    private func conversation(_ id: Int, phase: String, state: String = "running") throws -> AutomationThread {
        let data = Data("""
        {"key":"id","revision":2,"brief":"Current","run_brief":"Original","timeout_seconds":3600,
        "online":true,"queued":false,"stopping":false,"truncated":false,
        "history":[{"id":\(id),"started_at":12,"state":"\(state)",
        "goal":{"phase":"\(phase)","attempt":2,"limit":3}}],
        "events":[{"id":18,"created":14,"scope":"now","text":"Hi","state":"submitted","detail":""}],
        "result":"Report\\n--- patch ---\\ndiff --git a/one b/one\\n+line  \\n"}
        """.utf8)
        return try ScheduleClient.decode(AutomationThread.self, from: data)
    }

    func testGoalPhasesNeverClearAFailureOrTurnAnAgentAnswerIntoAPatch() throws {
        let measuring = #"{"id":8,"started_at":1,"state":"running","goal":{"phase":"measuring","attempt":0,"limit":3}}"#
        XCTAssertEqual(try task(Self.job("mobile", run: measuring)).lastRun?.stateText, "Measuring pages")
        let live = try conversation(1, phase: "comparing")
        XCTAssertEqual(live.run(nil)?.stateText, "Checking 2 of 3")
        XCTAssertEqual(live.timeoutSeconds, 3600)
        XCTAssertEqual(live.displayedBrief(nil), "Current")
        XCTAssertEqual(live.displayedBrief(1), "Original")
        XCTAssertEqual(live.receipt(18), "Codex accepted your message for this turn.")
        XCTAssertNil(live.receipt(17))
        let done = try conversation(1, phase: "review", state: "succeeded")
        XCTAssertEqual(done.run(1)?.stateText, "Patch ready")
        XCTAssertEqual(done.reviewPatch(mode: "goal", run: done.run(nil)), "diff --git a/one b/one\n+line  \n")
        XCTAssertNil(done.reviewPatch(mode: "agent", run: done.run(nil)))
        XCTAssertNil(done.reviewPatch(mode: "goal", run: live.run(nil)))
        for (phase, state) in [("review", "failed"), ("blocked", "succeeded"), ("unchanged", "succeeded"),
                               ("unknown", "succeeded"), ("review", "timed_out")] {
            let other = try conversation(2, phase: phase, state: state)
            XCTAssertNil(other.reviewPatch(mode: "goal", run: other.run(nil)))
            XCTAssertNotEqual(other.run(nil)?.stateText, "Patch ready")
        }
        for phase in ["review", "blocked", "unchanged"] {
            let run = #"{"id":8,"started_at":1,"state":"succeeded","goal":{"phase":"\#(phase)","attempt":1,"limit":2}}"#
            XCTAssertEqual(try task(Self.job("seo", run: run)).needsAttention, phase != "unchanged")
        }
    }

    @MainActor
    func testAnUnsentDraftIsTiedToItsTaskAndRunUntilExplicitlyMoved() throws {
        let live = try conversation(1, phase: "editing")
        var draft = AutomationDraft()
        draft.reset(live)
        draft.text = "Please preserve this."
        let model = ScheduledTasksModel()
        model.saveDraft(draft, for: live.key)
        XCTAssertNil(model.draft(for: "replacement"))
        XCTAssertEqual(model.draft(for: live.key)?.text, draft.text)
        XCTAssertTrue(draft.canSend(live))
        XCTAssertNil(AutomationRequest(live, scope: .now, text: draft.text).afterRun)
        XCTAssertEqual(AutomationRequest(live, scope: .next, text: draft.text).afterRun, 1)
        XCTAssertTrue(draft.needsDestination(try conversation(1, phase: "confirming")))
        XCTAssertFalse(draft.canSend(try conversation(1, phase: "confirming")))
        let ended = try conversation(1, phase: "review", state: "succeeded")
        XCTAssertFalse(draft.canSend(ended))
        let next = try conversation(2, phase: "planning")
        XCTAssertFalse(draft.canSend(next))
        draft.bind(to: next, scope: .next)
        XCTAssertTrue(draft.canSend(next))
        draft.uncertain = AutomationRequest(next, scope: .next, text: draft.text)
        XCTAssertFalse(draft.canSend(next))
        draft.reset(next)
        draft.text = String(repeating: "好", count: 1366)
        XCTAssertFalse(draft.canSend(next))
        XCTAssertFalse(draft.needsDestination(next))
        draft.reset(ended)
        model.saveDraft(draft, for: live.key)
        XCTAssertNil(model.draft(for: live.key))
    }

    @MainActor
    func testDraftAndFolderChoiceDoNotCreateAnAutomation() async throws {
        let model = ScheduledTasksModel(client: ScheduleClient { command, input in
            XCTAssertNil(input)
            if command == .projects { return Data(#"{"folders":["work/site","work/build two"],"truncated":false}"#.utf8) }
            XCTAssertEqual(command, .list)
            return Self.list(Self.job("seo"), Self.job("pages"))
        })
        model.newDraft = ScheduleDraft(name: "mobile", cwd: "work/site", mode: "goal", brief: "Preserve focus.")
        XCTAssertFalse(model.canChange)
        await model.reload()
        XCTAssertEqual(model.newDraft?.name, "mobile")
        XCTAssertEqual(model.tasks.count, 2)
        XCTAssertEqual(model.recentFolders.count, 1)
        XCTAssertEqual(try ScheduleCommand.projects.remoteLine(), "/usr/local/bin/tako-schedule projects")
        XCTAssertFalse(ScheduleCommand.projects.changesHost)
        let result = try await model.projects()
        XCTAssertEqual(result.folders, ["work/site", "work/build two"])
        XCTAssertFalse(result.truncated)
    }

    func testOnlyTheWorkersOwnVerifiedByteCountsCanShowAPercentage() throws {
        func record(_ method: String, before: Int, after: Int) throws -> AutomationThread.Evidence {
            let json = """
                {"base":"test","method":"\(method)","metric":"shrink","baseline":"quoted only",
                 "checks":[],"paths":[],"search":"","holdout":"","notes":["90% smaller!"],
                 "size_change":{"before":\(before),"after":\(after)}}
                """
            return try ScheduleClient.decode(AutomationThread.Evidence.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try record("bytes", before: 10, after: 5).measuredSaving?.reduction, 0.5)
        XCTAssertEqual(try record("gzip", before: 20, after: 18).measuredSaving?.reduction, 0.1)
        for method in ["review", "higher", "lower", "unknown"] {
            XCTAssertNil(try record(method, before: 10, after: 5).measuredSaving)
        }
        for (before, after) in [(0, 0), (5, -1), (5, 5), (5, 8)] {
            XCTAssertNil(try record("bytes", before: before, after: after).measuredSaving)
        }
    }

    func testRemovingASavedNoteOnlyNamesTheExactNoteAndTask() throws {
        var thread = try conversation(91, phase: "editing")
        thread.pendingNotes = [.init(id: 11, created: .now, scope: "next", text: "Leave the links intact",
                                     state: "pending", detail: "")]
        let note = try XCTUnwrap(thread.pendingNotes?.first)
        let request = AutomationRequest(thread, scope: .withdraw, text: "", note: note.id)
        let data = try JSONEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["scope"] as? String, "withdraw")
        XCTAssertEqual(json["note_id"] as? Int, 11)
        XCTAssertEqual(json["key"] as? String, thread.key)
        XCTAssertNil(json["run_id"])
        XCTAssertNil(json["question_id"])
        XCTAssertNil(json["after_run"])
        XCTAssertNil(AutomationRequest(thread, scope: .next, text: "Leave this", note: 11).noteId)
    }

    func testAQuestionAndClarificationsCanOnlyTargetTheChosenCompletedRun() throws {
        var thread = try conversation(3, phase: "unchanged", state: "succeeded")
        var draft = DiscussionDraft()
        draft.text = "Why did the narrower case fail?"
        XCTAssertNil(draft.request(thread, run: 3), "An older worker cannot answer.")
        thread.discussion = []
        let question = try XCTUnwrap(draft.request(thread, run: 3))
        XCTAssertEqual(question.scope, .question)
        XCTAssertEqual(question.runId, 3)
        XCTAssertNil(question.questionId)
        XCTAssertNil(draft.request(thread, run: 2))
        var running = try conversation(4, phase: "editing")
        running.discussion = []
        XCTAssertNil(draft.request(running, run: 4))
        thread.discussion = [.init(id: 10, created: .now, scope: "question", text: "Why?", state: "answering", detail: "")]
        XCTAssertNil(draft.request(thread, run: 3), "The owner must confirm a changed destination.")
        draft.bind(thread)
        let correction = try XCTUnwrap(draft.request(thread, run: 3))
        XCTAssertEqual(correction.scope, .clarify)
        XCTAssertEqual(correction.questionId, 10)
        let stop = AutomationRequest(thread, scope: .cancelQuestion, text: "", discussing: 3)
        let dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stop)) as? [String: Any]
        XCTAssertEqual(dict?["run_id"] as? Int, 3)
        XCTAssertEqual(dict?["question_id"] as? Int, 10)
        XCTAssertEqual(dict?["scope"] as? String, "cancel_question")
        thread.discussion = [.init(id: 10, created: .now, scope: "question", text: "Why?", state: "answered", detail: "Done")]
        XCTAssertNil(draft.request(thread, run: 3), "The answer finished, so Return cannot start another turn.")
        draft.bind(thread)
        XCTAssertEqual(draft.request(thread, run: 3)?.scope, .question)
        draft.text = String(repeating: "好", count: 700)
        XCTAssertNil(draft.request(thread, run: 3))
    }

    func testScheduleEditingKeepsSecondsAndSendsOnlyAllowedFields() throws {
        let data = #"{"name":"seo","mode":"goal","attempts":3,"control_id":"v1","cwd":"site","every_minutes":60,"timeout_seconds":90,"enabled":false,"queued":false}"#
        let job = try task(data)
        var edit = ScheduleTiming(job)
        XCTAssertTrue(edit.usesSeconds)
        edit.everyMinutes = "1440"
        edit.attempts = "4"
        let body = try JSONEncoder().encode(edit.update(for: job))
        let expected: NSDictionary = ["action": "schedule", "control_id": "v1", "every_minutes": 1440,
                                      "timeout_seconds": 90, "attempts": 4]
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? NSDictionary, expected)
        edit.attempts = "9"
        XCTAssertThrowsError(try edit.update(for: job))
        XCTAssertThrowsError(try ScheduleCommand.manage("a b").remoteLine())
        XCTAssertEqual(try ScheduleCommand.manage("speed").remoteLine(), "/usr/local/bin/tako-schedule manage speed")
        XCTAssertThrowsError(try edit.update(for: task(Self.job("older"))))
    }

    @MainActor
    func testOfflineWorkerKeepsPastResultsReadableWithoutEnablingRunNow() async throws {
        let model = ScheduledTasksModel(client: ScheduleClient { _, _ in
            Data("{\"worker_online\":false,\"jobs\":[\(Self.job("docs"))]}".utf8)
        })
        await model.reload()
        XCTAssertEqual(model.tasks.map(\.name), ["docs"])
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.canChange)
    }

    func testArgumentsAndExecutableRemainSeparate() throws {
        let command = ScheduleDraft(name: "seo", cwd: "work", program: "npm", argumentLines: "run\r\ntest:seo\r\n")
        XCTAssertEqual(try command.definition().argv, ["npm", "run", "test:seo"])
        XCTAssertEqual(try draft { $0.argumentLines = "" }.definition().argv, ["/usr/bin/env"])
    }

    func testAChangedScheduleOrNoteRequiresReviewBeforeRunWithNote() throws {
        var original = try conversation(8, phase: "review", state: "succeeded")
        original.controlId = "v1"
        var draft = AutomationDraft()
        draft.text = "One more try"
        draft.bind(to: original, scope: .ask)
        XCTAssertTrue(draft.canSend(original))
        let start = AutomationRequest(original, scope: .ask, text: draft.text)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(start)) as? [String: Any]
        XCTAssertEqual(encoded?["control_id"] as? String, "v1")
        var latest = original
        latest.controlId = "v2"
        XCTAssertTrue(draft.needsDestination(latest))
        XCTAssertFalse(draft.canSend(latest))
        draft.bind(to: latest, scope: .ask)
        XCTAssertTrue(draft.canSend(latest))
        XCTAssertEqual(AutomationRequest(latest, scope: .ask, text: draft.text).controlId, "v2")
        XCTAssertNil(AutomationRequest(latest, scope: .next, text: draft.text).controlId)
    }

    func testPatchExportKeepsTheWorkersDiffAndUsesASafeDefaultFilename() throws {
        let job = try conversation(27, phase: "review", state: "succeeded")
        let patch = try XCTUnwrap(job.reviewPatch(mode: "goal", run: job.run(nil)))
        let document = ReviewPatchDocument(patch)
        XCTAssertEqual(document.bytes, Data("diff --git a/one b/one\n+line  \n".utf8))
        XCTAssertEqual(ReviewPatchDocument("+📎\r\n-last").bytes, Data("+📎\r\n-last".utf8))
        XCTAssertEqual(ReviewPatchDocument.filename(task: "answer-css", run: 27), "answer-css-run-27.patch")
        XCTAssertEqual(ReviewPatchDocument.filename(task: "../../outside", run: 1), "sandtrout-run-1.patch")
        XCTAssertNil(job.reviewPatch(mode: "agent", run: job.run(nil)))
    }

    func testSeeingAResultOnlyChangesItsAttentionFilter() throws {
        let failure = #"{"id":65,"started_at":11,"finished_at":15,"state":"failed","exit_code":1}"#
        var item = try task(Self.job("review", run: failure))
        XCTAssertTrue(item.needsAttention)
        XCTAssertFalse(item.canMarkSeen, "An older worker cannot change this.")
        item.controlId = "review-65"
        XCTAssertFalse(item.canMarkSeen)
        item.seen = false
        XCTAssertTrue(item.canMarkSeen)
        XCTAssertTrue(item.needsAttention)
        item.seen = true
        XCTAssertFalse(item.needsAttention)
        XCTAssertTrue(item.canMarkSeen)
        XCTAssertEqual(item.lastRun?.state, .failed)
        XCTAssertFalse(item.enabled)
        XCTAssertFalse(item.isBusy)
    }

    func testFilterByFolderNameAndLastFailure() throws {
        let run = #"{"id":7,"started_at":1799999000,"finished_at":1799999060,"state":"interrupted","exit_code":null}"#
        let job = try task(Self.job("seo-report", run: run))
        XCTAssertTrue(job.matches(" SEO "))
        XCTAssertTrue(job.matches("repo"))
        XCTAssertTrue(job.matches(" "))
        XCTAssertFalse(job.matches("billing"))
        XCTAssertTrue(job.needsAttention)
        XCTAssertFalse(try task(Self.job("seo")).needsAttention)
    }

    @MainActor
    func testCreatingAGoalOpensItsPreviewAfterTheFormClosesWithoutStartingIt() async throws {
        let fresh = #"{"name":"seo","cwd":"work/repo","mode":"goal","control_id":"v1","every_minutes":1440,"timeout_seconds":3600,"enabled":false,"queued":false,"attempts":3}"#
        let sent = Sent()
        let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
            await sent.add(command)
            switch command {
            case .list: return Self.list()
            case .put: return Data(fresh.utf8)
            default: throw ScheduleError.unexpectedReply
            }
        })
        model.panel = .newTask(nil)
        try await model.create(draft { $0.mode = "goal"; $0.brief = "Keep the layout" })
        guard case .newTask? = model.panel else { return XCTFail("Replaced an open form") }
        model.panel = nil
        model.panelDismissed()
        guard case .automation(let opened)? = model.panel else { return XCTFail("No conversation") }
        XCTAssertEqual(opened.name, "seo")
        XCTAssertFalse(opened.enabled)
        model.panel = nil
        model.panelDismissed()
        XCTAssertNil(model.panel)
        let commands = await sent.commands
        XCTAssertEqual(commands, [.list, .setup, .put])
    }

    @MainActor
    func testFirstRunUsesOnlyTheVersionedPreviewAndSendsNoInstruction() async throws {
        let raw = #"{"name":"seo","cwd":"work/repo","mode":"goal","control_id":"v1","every_minutes":1440,"timeout_seconds":3600,"enabled":false,"queued":false,"attempts":3}"#
        let data = Data("""
        {"key":"k","revision":1,"brief":"Check mobile","online":true,"queued":false,"stopping":false,
        "truncated":false,"events":[],"history":[],"result":"","first_run":\(raw)}
        """.utf8)
        let sent = Sent()
        let model = ScheduledTasksModel(client: ScheduleClient { command, input in
            await sent.add(command)
            if command == .thread("seo", nil) { return data }
            guard command == .manage("seo"), let input else { throw ScheduleError.unexpectedReply }
            let expected: NSDictionary = ["action": "run", "control_id": "v1"]
            XCTAssertEqual(try JSONSerialization.jsonObject(with: input) as? NSDictionary, expected)
            return Data(raw.replacingOccurrences(of: "\"queued\":false", with: "\"queued\":true").utf8)
        })
        var preview = try await model.thread("seo", run: nil)
        let current = try XCTUnwrap(preview.firstTask(named: "seo", mode: "goal"))
        XCTAssertNil(preview.firstTask(named: "other", mode: "goal"))
        XCTAssertNil(preview.firstTask(named: "seo", mode: "agent"))
        XCTAssertTrue(preview.canStartFirst(current))
        try await model.startFirst(current, from: preview)
        var stale = current
        stale.controlId = "old"
        XCTAssertFalse(preview.canStartFirst(stale))
        preview.firstRun = nil
        XCTAssertFalse(preview.canStartFirst(current))
        do {
            try await model.startFirst(current, from: preview)
            XCTFail("Missing preview must never use an unversioned command")
        } catch { XCTAssertTrue(error is ScheduleError) }
        let commands = await sent.commands
        XCTAssertEqual(commands, [.thread("seo", nil), .manage("seo")])
    }

    @MainActor
    func testCreatingDoesNotRollBackAnotherTimer() async throws {
        let gate = Gate()
        let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
            switch command {
            case .list: return Self.list(Self.job("other"))
            case .put:
                await gate.wait()
                return Data(Self.job("seo").utf8)
            default: return Data(Self.job("other", enabled: true).utf8)
            }
        })
        await model.reload()
        let other = try XCTUnwrap(model.tasks.first)
        let definition = draft()
        let saving = Task { try await model.create(definition) }
        while await gate.waiting == 0 { await Task.yield() }
        await model.setEnabled(true, other)
        await gate.open()
        try await saving.value
        XCTAssertEqual(model.tasks.map(\.enabled), [true, false])
    }

    @MainActor
    func testAChangeShowsAndAFailureKeepsTheList() async throws {
        let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
            switch command {
            case .list: return Self.list(Self.job("seo"))
            case .enable: return Data(Self.job("seo", enabled: true).utf8)
            default: throw ScheduleError.refused("This job is already queued or running")
            }
        })
        await model.reload()
        let first = try XCTUnwrap(model.tasks.first)
        await model.setEnabled(true, first)
        XCTAssertEqual(model.tasks.map(\.enabled), [true])
        await model.run(first)
        XCTAssertEqual(model.message, "seo: This job is already queued or running")
        XCTAssertFalse(model.canChange)
        XCTAssertEqual(model.tasks.count, 1)
        XCTAssertTrue(model.busy.isEmpty)
        await model.reload()
        XCTAssertTrue(model.canChange)
    }

    @MainActor
    func testAReadOvertakenByAChangeIsDropped() async throws {
        let gate = Gate()
        let model = ScheduledTasksModel(client: ScheduleClient { command, _ in
            guard command == .list else { return Data(Self.job("seo", enabled: true).utf8) }
            await gate.wait()
            return Self.list(Self.job("seo"))
        })
        await gate.open()
        await model.reload()
        let first = try XCTUnwrap(model.tasks.first)
        await gate.close()
        let late = Task { await model.reload() }
        while await gate.waiting == 0 { await Task.yield() }
        await model.setEnabled(true, first)
        await gate.open()
        await late.value
        XCTAssertEqual(model.tasks.map(\.enabled), [true])
        XCTAssertFalse(model.isLoading)
    }
}

private actor Sent {
    private(set) var commands: [ScheduleCommand] = []
    func add(_ command: ScheduleCommand) { commands.append(command) }
}

/// Holds callers back until it is opened.
private actor Gate {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var waiting: Int { held.count }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func open() {
        isOpen = true
        held.forEach { $0.resume() }
        held = []
    }

    func close() { isOpen = false }
}
