import Combine
import Foundation

/// The tasks on the owner's server. It asks the service while the window is open and never otherwise;
/// everything runs there, and this only shows it and passes the owner's clicks on.
@MainActor
final class ServerSchedulesModel: ObservableObject {
    /// The ways out of this Mac, so that tests have none.
    struct Doors {
        var run: @MainActor (_ action: String, _ fields: [String: BrainJSON]) async throws -> BrainJSON
        /// The project's folder on the server, copied there first when it isn't there yet.
        var folder: @MainActor (ScheduleProject) async -> Result<String, BrainStartRefusal>
        var projects: @MainActor () async -> [ScheduleProject]
        /// The project of the agent the owner looks at, by its name.
        var here: @MainActor () async -> String? = { nil }
        /// How long one answer may take: a question asked just before the link drops stays open until it is back.
        var wait: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(45)) }
    }

    enum Panel: Identifiable {
        case result(ServerSchedule), edit(ServerSchedule), signIn(SessionKind)

        var id: String {
            switch self {
            case .result(let schedule): return "result:" + schedule.id
            case .edit(let schedule): return "edit:" + schedule.id
            case .signIn(let kind): return "sign-in:" + kind.rawValue
            }
        }
    }

    @Published private(set) var schedules: [ServerSchedule] = []
    /// Nil until the server answered once.
    @Published private(set) var readAt: Date?
    @Published private(set) var isLoading = false
    /// Why there is no news. The list stays, with its age.
    @Published private(set) var problem: String?
    @Published private(set) var workerIsOnline = true
    @Published private(set) var busy: Set<String> = []
    /// What came of the last click, when it needs saying.
    @Published var notice: String?
    @Published var request = ScheduleRequest()
    @Published private(set) var projects: [ScheduleProject] = []
    @Published private(set) var here: String?
    /// What a new task waits for, in words. Nil: none is being made.
    @Published private(set) var making: String?
    @Published var makingProblem: String?
    @Published var panel: Panel?
    /// Every list that was read, for the watch that tells about failed runs.
    var onRead: (([ServerSchedule]) -> Void)?

    private let doors: Doors
    /// Goes up with every read and every change, so an answer that was overtaken is dropped.
    private var asked = 0
    /// The list without an answer yet. No other is asked meanwhile: the service's link holds only so many.
    private var open: Task<Result<BrainJSON, Error>, Never>?
    /// A task to show once the list has it: its notification was clicked.
    private var opening: String?

    init(_ doors: Doors) { self.doors = doors }

    var canChange: Bool { readAt != nil && problem == nil }
    var reading: ScheduleRequest.Reading { request.read(projects: projects, here: here) }

    nonisolated static let noAnswer = "Your server didn’t answer in time. It may still have been done: look at the list before you try again."

    // MARK: - Reading

    func keepFresh() async {
        while !Task.isCancelled {
            await reload()
            // Tells soon that a run began or ended, and that the server is back.
            let isSoon = problem != nil || schedules.contains { $0.task.isBusy }
            try? await Task.sleep(for: .seconds(isSoon ? 5 : 30))
        }
    }

    func loadProjects() async {
        projects = await doors.projects()
        here = await doors.here()
    }

    func reload(now: () -> Date = { Date() }) async {
        asked += 1
        let ask = asked
        isLoading = true
        defer { if ask == asked { isLoading = false } }
        let question = open ?? Task { [doors] in await Self.result { try await doors.run("schedule.list", [:]) } }
        open = question
        let answer = await Patience.value(of: question, orAfter: doors.wait)
        if answer != nil, open == question { open = nil }
        guard ask == asked, !Task.isCancelled else { return }
        switch answer {
        case .success(let json):
            guard let list = ServerSchedule.list(json) else { return problem = "Your server’s answer made no sense. Sandtrout and its service may be of different versions." }
            (schedules, workerIsOnline, readAt, problem) = (list.tasks, list.workerIsOnline, now(), nil)
            onRead?(list.tasks)
            openRequested()
        case .failure(let error): problem = Self.sentence(error)
        case nil: problem = "Your server didn’t answer in time."
        }
    }

    /// Shows what a task's last run said, as soon as the list has it. A form that is open stays.
    func show(_ name: String) {
        opening = name
        openRequested()
    }

    private func openRequested() {
        guard let name = opening, let schedule = schedules.first(where: { $0.id == name }) else { return }
        opening = nil
        if panel == nil { panel = .result(schedule) }
    }

    struct RunResult: Equatable {
        let run: ScheduledTask.Run?
        let text: String
    }

    func result(of schedule: ServerSchedule) async throws -> RunResult {
        let json = try await ask("schedule.result", ["name": .string(schedule.id)])
        let run = json["run"].flatMap { try? JSONEncoder().encode($0) }.flatMap { try? ScheduleClient.decode(ScheduledTask.Run.self, from: $0) }
        return RunResult(run: run, text: Self.printable(json["log"]?.text ?? ""))
    }

    /// Line breaks stay; whatever else the server wrote goes through the usual filter.
    private static func printable(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { BrainWords.clean(String($0)) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Changing

    func setOn(_ on: Bool, _ schedule: ServerSchedule) async {
        await change(schedule, on ? "schedule.resume" : "schedule.pause", on ? ["version": .string(schedule.version)] : [:])
    }

    func runNow(_ schedule: ServerSchedule) async { await change(schedule, "schedule.run_now", ["version": .string(schedule.version)]) }

    func delete(_ schedule: ServerSchedule) async { await change(schedule, "schedule.delete", [:]) }

    private func change(_ schedule: ServerSchedule, _ action: String, _ fields: [String: BrainJSON]) async {
        guard canChange, busy.insert(schedule.id).inserted else { return }
        defer { busy.remove(schedule.id) }
        notice = nil
        do { _ = try await ask(action, fields.merging(["name": .string(schedule.id)]) { $1 }) } catch { notice = "\(schedule.title): " + Self.sentence(error) }
        await readAgain()
    }

    /// Nil when it was saved, or why not.
    func save(_ schedule: ServerSchedule, brief: String, when: ScheduleWhen, kind: SessionKind, stopAfter: Int) async -> String? {
        guard canChange, busy.insert(schedule.id).inserted else { return "Another change to this task isn’t done yet." }
        defer { busy.remove(schedule.id) }
        // Only what changed: the server may know better about the rest.
        var fields: [String: BrainJSON] = [:]
        if brief != schedule.brief { fields["brief"] = .string(brief) }
        if when != schedule.when { fields["when"] = when.json }
        if kind != schedule.kind { fields["kind"] = .string(kind.rawValue) }
        if stopAfter != schedule.stopAfter { fields["stop_after"] = .int(stopAfter) }
        guard !fields.isEmpty else { return nil }
        (fields["name"], fields["version"]) = (.string(schedule.id), .string(schedule.version))
        var why: String?
        do { _ = try await ask("schedule.change", fields) } catch { why = Self.sentence(error) }
        await readAgain()
        return why
    }

    /// Makes the task the owner wrote. It is on at once: this click was the yes. The words stay when it fails.
    func make() async {
        guard making == nil, let plan = reading.plan else { return }
        defer { making = nil }
        (makingProblem, notice) = (nil, nil)
        making = "Looking for \(plan.project.name) on your server…"
        let folder: String
        switch await doors.folder(plan.project) {
        case .success(let path): folder = path
        case .failure(let refusal): return makingProblem = refusal.why
        }
        making = "Turning it on…"
        // Another window may have used the name since.
        await readAgain()
        if let problem { return makingProblem = problem }
        // An earlier click whose answer never came may have made it.
        if let twin = twin(of: plan, in: folder) { return makingProblem = "You have this task already: \(twin.title). No second one was made." }
        let name = ScheduleWords.name(for: plan.brief, project: plan.project.name, taken: Set(schedules.map(\.id)))
        do {
            _ = try await ask("schedule.ask", ["name": .string(name), "kind": .string(plan.kind.rawValue), "brief": .string(plan.brief), "when": plan.when.json,
                                               "stop_after": .int(plan.stopAfter), "project": .string(folder)])
            request = ScheduleRequest()
        } catch { makingProblem = Self.sentence(error) }
        await readAgain()
    }

    private func twin(of plan: ScheduleRequest.Plan, in folder: String) -> ServerSchedule? {
        schedules.first { $0.brief == plan.brief && $0.when == plan.when && $0.kind == plan.kind && $0.project == folder }
    }

    /// A list asked for before the change doesn't show it.
    private func readAgain() async {
        open = nil
        await reload()
    }

    private struct NoAnswer: LocalizedError { var errorDescription: String? { ServerSchedulesModel.noAnswer } }

    private func ask(_ action: String, _ fields: [String: BrainJSON]) async throws -> BrainJSON {
        let question = Task { [doors] in await Self.result { try await doors.run(action, fields) } }
        guard let answer = await Patience.value(of: question, orAfter: doors.wait) else { throw NoAnswer() }
        return try answer.get()
    }

    private static func result(_ work: @MainActor () async throws -> BrainJSON) async -> Result<BrainJSON, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    /// The reasons are parts of a sentence elsewhere. Here each stands alone.
    static func sentence(_ error: Error) -> String {
        let text = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        // Its own words list every action it knows.
        if text.contains("said no: no action ") { return "The service on your server is older than this Sandtrout and can’t do that yet. Update it." }
        return text.prefix(1).uppercased() + text.dropFirst() + (text.last.map { ".!?".contains($0) } == true ? "" : ".")
    }
}
