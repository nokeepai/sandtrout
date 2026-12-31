import XCTest
@testable import Sandtrout

/// The tasks on the owner's server: how the list is read, what each row says, and what a sentence makes.
@MainActor
final class ServerSchedulesTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000) // Friday 15 January 2027, 08:00 UTC
    private static let clock = ScheduleClock(hour: 9, minute: 0, zone: "Europe/Berlin")

    private static func job(_ name: String, kind: String? = "claude", enabled: Bool = true, queued: Bool = false, state: String? = "succeeded", next: Double? = nil,
                            when: ScheduleWhen = .clock(clock), pausedByFailures: Bool = false, signedIn: Bool? = true) -> BrainJSON {
        let run: BrainJSON = state.map { .object(["id": .int(4), "started_at": .double(1_799_999_000), "finished_at": $0 == "running" ? .null : .double(1_799_999_060),
                                                  "state": .string($0), "exit_code": .null]) } ?? .null
        var job: [String: BrainJSON] = [
            "name": .string(name), "cwd": .string("work/harbor"), "timeout_seconds": .int(600), "enabled": .bool(enabled), "queued": .bool(queued),
            "next_at": next.map(BrainJSON.double) ?? .null, "last_run": run, "every_minutes": .int(1_440), "when": .null, "mode": .null, "control_id": .string("c1"),
            "failures": .int(pausedByFailures ? 3 : 0), "paused_by_failures": .bool(pausedByFailures),
            "kind": kind.map(BrainJSON.string) ?? .null, "brief": kind == nil ? .null : .string("Check the checkout"), "project": kind == nil ? .null : .string("/home/u/work/harbor"),
            "version": .string("v1")
        ]
        switch when {
        case .clock: job["when"] = when.json
        case .every(let minutes): job["every_minutes"] = .int(minutes)
        }
        if let signedIn { job["signed_in"] = .bool(signedIn) }
        return .object(job)
    }

    private static func list(_ jobs: [BrainJSON]) -> BrainJSON { .object(["text": .string(""), "schedules": .array(jobs), "worker_online": .bool(true)]) }

    private func schedule(_ json: BrainJSON) throws -> ServerSchedule { try XCTUnwrap(ServerSchedule(json)) }

    private func status(_ json: BrainJSON) throws -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        return try schedule(json).statusText(now: Self.now, calendar: calendar, locale: Locale(identifier: "en_GB"))
    }

    /// Answers like the service, and writes down what it was asked.
    private final class Server {
        var jobs: [BrainJSON] = []
        var asked: [(action: String, fields: [String: BrainJSON])] = []
        var refusal: String?
        var folder: Result<String, BrainStartRefusal> = .success("/home/u/work/harbor")
        var isSilent = false
        var changes: [String] { asked.map(\.action).filter { $0 != "schedule.list" } }

        @MainActor func run(_ action: String, _ fields: [String: BrainJSON]) async throws -> BrainJSON {
            asked.append((action, fields))
            if isSilent { try? await Task.sleep(for: .seconds(600)) }
            if let refusal, action != "schedule.list" { throw ActionProblem(refusal) }
            if action == "schedule.ask", let name = fields["name"]?.text { jobs.append(ServerSchedulesTests.job(name, kind: fields["kind"]?.text, state: nil)) }
            if action == "schedule.delete" { jobs.removeAll { $0["name"] == fields["name"] } }
            if action == "schedule.result" { return .object(["run": .null, "log": .string("one\u{1b}[31m\ntwo\n")]) }
            return ServerSchedulesTests.list(jobs)
        }
    }

    private func model(_ server: Server, projects: [ScheduleProject] = [.init(name: "harbor", folder: "/home/u/work/harbor"), .init(name: "sandtrout", folder: "/Users/u/sandtrout")],
                       here: String? = nil) async -> ServerSchedulesModel {
        let model = ServerSchedulesModel(.init(run: server.run, folder: { _ in server.folder }, projects: { projects }, here: { here },
                                               wait: { try? await Task.sleep(for: .milliseconds(server.isSilent ? 20 : 5_000)) }))
        await model.loadProjects()
        await model.reload()
        return model
    }

    // MARK: - Reading

    func testWhatARowSays() throws {
        XCTAssertEqual(try schedule(Self.job("check-checkout")).title, "Check checkout")
        XCTAssertEqual(try status(Self.job("a", next: 1_800_090_000)), "Last run worked · next tomorrow 09:00")
        XCTAssertEqual(try status(Self.job("a", state: nil, next: 1_800_007_200)), "Hasn’t run yet · next today 10:00")
        XCTAssertEqual(try status(Self.job("a", state: "failed", next: 1_800_262_800)), "Last run failed · next Monday 09:00")
        XCTAssertEqual(try status(Self.job("a", state: "timed_out")), "Last run took longer than 10 min and was stopped")
        XCTAssertEqual(try status(Self.job("a", enabled: false)), "Paused · last run worked")
        XCTAssertEqual(try status(Self.job("a", enabled: false, state: "failed", pausedByFailures: true)), "Needs you: paused after 3 runs in a row went wrong")
        XCTAssertEqual(try status(Self.job("a", kind: "codex", signedIn: false)), "Needs you: Codex isn’t signed in on your server")
        XCTAssertEqual(try status(Self.job("a", enabled: false, state: nil, signedIn: false)), "Paused")
        XCTAssertEqual(try status(Self.job("a", queued: true)), "Starts in a moment")
        XCTAssertEqual(try status(Self.job("a", state: "running")), "Running for 16m")
        XCTAssertEqual(try schedule(Self.job("a", state: "failed")).tone, .bad)
        XCTAssertEqual(try schedule(Self.job("a")).when, .clock(Self.clock))
        XCTAssertEqual(try schedule(Self.job("a", when: .every(minutes: 60))).when, .every(minutes: 60))
    }

    func testAListOfAnotherVersion() throws {
        let odd = Self.list([Self.job("ok"), .object(["name": .string("half")]), Self.job("Not A Name"), Self.job("by-hand", kind: nil, signedIn: nil), Self.job("later", kind: "robot")])
        let read = try XCTUnwrap(ServerSchedule.list(odd))
        XCTAssertEqual(read.tasks.map(\.id), ["ok", "by-hand", "later"])
        XCTAssertEqual(read.tasks.map(\.isOurs), [true, false, false])
        XCTAssertNil(ServerSchedule.list(.object(["text": .string("hello")])))
    }

    func testNoNewsKeepsTheListAndAnswersNothing() async {
        let server = Server()
        server.jobs = [Self.job("a")]
        let model = await model(server)
        XCTAssertTrue(model.canChange)
        server.isSilent = true
        await model.reload()
        XCTAssertEqual(model.schedules.map(\.id), ["a"])
        XCTAssertEqual(model.problem, "Your server didn’t answer in time.")
        await model.setOn(false, model.schedules[0])
        XCTAssertEqual(server.changes, [])
    }

    func testTheWindowOpensWhereTheTasksAre() {
        XCTAssertEqual(SchedulePlaces.first(hasVM: true, status: .noServer), .vm)
        XCTAssertEqual(SchedulePlaces.first(hasVM: false, status: .noServer), .server)
        XCTAssertEqual(SchedulePlaces.first(hasVM: true, status: .connected(version: nil)), .server)
        XCTAssertEqual(SchedulePlaces.first(hasVM: true, status: .connecting), .server)
    }

    // MARK: - Making

    /// The task's own goal: the sentence is enough, no folder, for both agents.
    func testEveryMorningAtNineWithClaudeAndCodex() async {
        for (end, kind) in [("", "claude"), (" with Codex", "codex")] {
            let server = Server(), model = await model(server)
            model.request.words = "Check harbor's checkout every morning at 9" + end
            XCTAssertNil(model.reading.missing)
            await model.make()
            XCTAssertNil(model.makingProblem)
            let fields = server.asked.first { $0.action == "schedule.ask" }?.fields
            XCTAssertEqual(fields, ["name": .string("check-checkout"), "kind": .string(kind), "brief": .string("Check harbor's checkout"), "stop_after": .int(10),
                                    "project": .string("/home/u/work/harbor"), "when": .object(["at": .string("09:00"), "days": .array(ScheduleClock.week.map(BrainJSON.string)),
                                                                                                "zone": .string(ScheduleClock.zoneHere)])])
            XCTAssertEqual(model.schedules.map(\.id), ["check-checkout"])
            XCTAssertEqual(model.request, ScheduleRequest())
        }
    }

    func testWhichProject() async {
        let model = await model(Server())
        model.request.words = "Look at the orders every day at 9"
        XCTAssertEqual(model.reading.missing, "Which project? Choose one below.")
        model.request.project = model.projects[1]
        XCTAssertEqual(model.reading.plan?.project.name, "sandtrout")
        model.request = ScheduleRequest(words: "Compare sandtrout with harbor every day at 9")
        XCTAssertEqual(model.reading.missing, "Which of these projects should it work in? Choose one below.")
        let besideAnAgent = await self.model(Server(), here: "sandtrout")
        besideAnAgent.request.words = "Look at the orders every day at 9"
        XCTAssertEqual(besideAnAgent.reading.plan?.project.name, "sandtrout")
        besideAnAgent.request.words = "Look at harbor every day at 9"
        XCTAssertEqual(besideAnAgent.reading.plan?.project.name, "harbor")
        let without = await self.model(Server(), projects: [])
        without.request.words = "Look at example.com every day at 9"
        XCTAssertEqual(without.reading.plan?.project, .home)
        let mac = [SandtroutProject(root: "/Users/u/harbor", github: "u/harbor"), SandtroutProject(root: "/Users/u/site", github: "u/site"), SandtroutProject(root: "/Users/u/plain", github: nil)]
        XCTAssertEqual(ScheduleProject.each(server: ["/home/u/work/harbor", "/home/u/work/harbor"], mac: mac).map(\.folder), ["/home/u/work/harbor", "/Users/u/site"])
    }

    func testNothingIsMadeUntilTheSentenceIsWhole() async {
        let server = Server(), model = await model(server, here: "sandtrout")
        for (words, says) in [("Look at the orders", "How often?"), ("every morning at 9", "What should the maker do?"), ("Look at the orders tomorrow at 9", "Sandtrout can repeat"),
                              ("Look at the orders every day at 9, stop after 3 hours", "from 1 to 60 minutes")] {
            model.request.words = words
            XCTAssertTrue(model.reading.missing?.contains(says) == true, model.reading.missing ?? "nothing missing")
            await model.make()
        }
        XCTAssertEqual(server.changes, [])
    }

    func testAFailureKeepsTheWordsAndSaysWhy() async {
        let server = Server(), words = "Check harbor every day at 9"
        server.refusal = "your server said no: codex isn't signed in on this server"
        let model = await model(server)
        model.request.words = words
        await model.make()
        XCTAssertEqual(model.makingProblem, "Your server said no: codex isn't signed in on this server.")
        XCTAssertEqual(model.request.words, words)
        server.folder = .failure(.init("harbor isn't a folder on your server."))
        await model.make()
        XCTAssertEqual(model.makingProblem, "harbor isn't a folder on your server.")
        XCTAssertEqual(server.changes, ["schedule.ask"])
        XCTAssertNil(model.making)
    }

    func testASecondClickMakesNoTwin() async {
        let server = Server()
        server.jobs = [Self.job("check-checkout", when: .clock(ScheduleClock(hour: 9, minute: 0)))]
        let model = await model(server)
        model.request.words = "Check the checkout every day at 9"
        model.request.project = model.projects[0]
        await model.make()
        XCTAssertEqual(model.makingProblem, "You have this task already: Check checkout. No second one was made.")
        XCTAssertEqual(server.changes, [])
    }

    func testAUsedNameGetsANumber() async {
        let server = Server()
        server.jobs = [Self.job("check-checkout", kind: nil)]
        let model = await model(server)
        model.request.words = "Check harbor's checkout every hour"
        await model.make()
        XCTAssertEqual(model.schedules.map(\.id), ["check-checkout", "check-checkout-2"])
    }

    // MARK: - Changing

    func testClicksNameTheVersionThatWasSeen() async throws {
        let server = Server()
        server.jobs = [Self.job("a")]
        let model = await model(server), schedule = try XCTUnwrap(model.schedules.first)
        await model.setOn(false, schedule)
        await model.setOn(true, schedule)
        await model.runNow(schedule)
        await model.delete(schedule)
        let asked = server.asked.filter { $0.action != "schedule.list" }
        XCTAssertEqual(asked.map(\.action), ["schedule.pause", "schedule.resume", "schedule.run_now", "schedule.delete"])
        XCTAssertEqual(asked.map { $0.fields["version"]?.text }, [nil, "v1", "v1", nil])
        XCTAssertEqual(model.schedules, [])
    }

    func testAnOlderServiceIsNamedAsSuch() async throws {
        let server = Server()
        server.jobs = [Self.job("a")]
        let model = await model(server)
        server.refusal = "your server said no: no action schedule.delete. There are: group.list, group.rename"
        await model.delete(try XCTUnwrap(model.schedules.first))
        XCTAssertEqual(model.notice, "A: The service on your server is older than this Sandtrout and can’t do that yet. Update it.")
        XCTAssertEqual(model.schedules.map(\.id), ["a"])
    }

    func testAnEditSendsOnlyWhatChanged() async throws {
        let server = Server()
        server.jobs = [Self.job("a")]
        let model = await model(server), schedule = try XCTUnwrap(model.schedules.first)
        let same = await model.save(schedule, brief: "Check the checkout", when: schedule.when, kind: .claude, stopAfter: 10)
        XCTAssertNil(same)
        XCTAssertEqual(server.changes, [])
        let why = await model.save(schedule, brief: "Check the checkout", when: .every(minutes: 60), kind: .codex, stopAfter: 10)
        XCTAssertNil(why)
        XCTAssertEqual(server.asked.first { $0.action == "schedule.change" }?.fields,
                       ["name": .string("a"), "version": .string("v1"), "when": .object(["every_minutes": .int(60)]), "kind": .string("codex")])
        server.refusal = "your server said no: a is at version v2 by now; look at it again"
        let refused = await model.save(schedule, brief: "New", when: schedule.when, kind: .claude, stopAfter: 10)
        XCTAssertEqual(refused, "Your server said no: a is at version v2 by now; look at it again.")
    }

    func testTheEditFieldReadsItsOwnWords() {
        for when in [ScheduleWhen.clock(Self.clock), .clock(ScheduleClock(hour: 21, minute: 5, days: ["mon", "wed", "sun"], zone: "Europe/Berlin")),
                     .clock(ScheduleClock(hour: 0, minute: 0, days: ["fri"], zone: "Europe/Berlin")), .every(minutes: 1), .every(minutes: 90), .every(minutes: 120),
                     .every(minutes: 2_880), .every(minutes: 10_080), .every(minutes: 20_160)] {
            XCTAssertEqual(ScheduleWords(when.words, zone: "Europe/Berlin").when, when, when.words)
        }
        let tokyo = ScheduleWhen.clock(ScheduleClock(hour: 9, minute: 0, zone: "Asia/Tokyo"))
        XCTAssertEqual(ScheduleEditView.time(tokyo.words, now: tokyo, zone: "Europe/Berlin").when, tokyo)
        XCTAssertNil(ScheduleEditView.time("every day at 9 check orders", now: tokyo, zone: "Europe/Berlin").when)
        XCTAssertNil(ScheduleEditView.time("", now: tokyo, zone: "Europe/Berlin").when)
    }

    func testTheResultIsPlainText() async throws {
        let server = Server()
        server.jobs = [Self.job("a")]
        let model = await model(server)
        let result = try await model.result(of: try XCTUnwrap(model.schedules.first))
        XCTAssertFalse(result.text.contains("\u{1b}"))
        XCTAssertTrue(result.text.hasSuffix("\ntwo"))
        XCTAssertNil(result.run)
    }

    // MARK: - The older list

    func testATimeOfDayOutlivesAnotherEditOnTheVM() throws {
        let task = try schedule(Self.job("a")).task
        XCTAssertEqual(task.when, Self.clock)
        var timing = ScheduleTiming(task)
        timing.timeout = "20"
        let sent = { try JSONDecoder().decode(BrainJSON.self, from: JSONEncoder().encode($0 as ScheduleUpdate)) }
        XCTAssertEqual(try sent(timing.update(for: task))["when"], ScheduleWhen.clock(Self.clock).json)
        timing.everyMinutes = "60"
        XCTAssertEqual(try sent(timing.update(for: task))["when"], .null)
        let plain = try schedule(Self.job("a", when: .every(minutes: 60))).task
        XCTAssertNil(try sent(ScheduleTiming(plain).update(for: plain))["when"])
    }
}
