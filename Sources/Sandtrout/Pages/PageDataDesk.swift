import Combine
import Foundation

/// The last values by name. A page may ask as often as it likes: a source is only asked again after
/// its shortest interval, and while it doesn't answer the last values stay, with their age.
@MainActor
final class PageDataDesk: ObservableObject {
    static let shared = PageDataDesk(sources: .shared)

    struct Answer: Equatable, Sendable {
        var data: BrainJSON?
        var at: Date?
        var isExample = false
        /// Why there is nothing newer.
        var problem: String?

        /// What the page gets.
        func json(_ name: String, now: Date) -> BrainJSON {
            .object(["name": .string(name), "example": .bool(isExample), "data": data ?? .null,
                     "at": at.map { .int(Int($0.timeIntervalSince1970)) } ?? .null,
                     "age_seconds": at.map { .int(max(0, Int(now.timeIntervalSince($0)))) } ?? .null,
                     "problem": problem.map(BrainJSON.string) ?? .null])
        }
    }

    private struct Kept {
        /// What it was fetched with. After a change of the source the old values are another thing's.
        let found: DataSources.Found?
        var answer: Answer
        var triedAt: Date
    }

    private struct Running {
        let found: DataSources.Found?
        let task: Task<Answer, Never>
    }

    typealias Run = @MainActor (_ action: String, _ fields: [String: BrainJSON]) async throws -> BrainJSON

    /// Changes with every new answer, so that the bar above a page follows.
    @Published private(set) var answers: [String: Answer] = [:]
    private var kept: [String: Kept] = [:]
    private var running: [String: Running] = [:]
    private let sources: DataSources
    private let get: DataFetch.Get
    private let run: Run
    private let now: () -> Date

    init(sources: DataSources, get: @escaping DataFetch.Get = DataLink.get, run: @escaping Run = PagePatience.run,
         now: @escaping () -> Date = { Date() }) {
        (self.sources, self.get, self.run, self.now) = (sources, get, run, now)
    }

    private static let changed = Answer(problem: "the source was changed")

    /// Nil: nobody gives that name.
    func answer(_ name: String) async -> Answer? {
        let found = sources.find(name)
        guard found != nil || OwnData.names.contains(name) else { return nil }
        let last = kept[name].flatMap { $0.found == found ? $0 : nil }
        if let last, now().timeIntervalSince(last.triedAt) < Double(found?.read.seconds ?? 60) { return last.answer }
        if let running = running[name], running.found == found {
            let answer = await running.task.value
            return sources.find(name) == found ? answer : Self.changed
        }
        let began = now(), task = Task { await fetch(name, found, last: last?.answer) }
        running[name] = Running(found: found, task: task)
        let answer = await task.value
        // The owner may have changed or removed the source meanwhile. Then this was the old one's.
        guard sources.find(name) == found else { return Self.changed }
        running[name] = nil
        kept[name] = Kept(found: found, answer: answer, triedAt: began)
        answers[name] = answer
        return answer
    }

    private func fetch(_ name: String, _ found: DataSources.Found?, last: Answer?) async -> Answer {
        let result: Result<BrainJSON, PageProblem>
        if let found {
            let service = found.source.keyService
            // The Keychain may ask the owner, so never on the main thread.
            let (has, key) = await Task.detached { () -> (Bool, String?) in
                let has = Vault.has(service)
                return (has, has ? Vault.read(service) : nil)
            }.value
            // Made-up numbers only while no key was given. A source that fails says so instead.
            guard has else { return Answer(data: found.read.sample, isExample: true) }
            result = await DataFetch.fetch(found.read, of: found.source, key: key, get: get).mapError { PageProblem($0.words) }
        } else {
            result = await own(name)
        }
        switch result {
        case .success(let data): return Answer(data: data, at: now())
        case .failure(let problem):
            let real = last?.isExample == true ? nil : last
            return Answer(data: real?.data, at: real?.at, problem: problem.why)
        }
    }

    // MARK: - Without a key

    private func own(_ name: String) async -> Result<BrainJSON, PageProblem> {
        do {
            let json = name == OwnData.load ? try await run("server.load", [:])["load"].flatMap(Self.load) : try await schedules()
            return json.map(Result.success) ?? .failure(PageProblem("the service's answer made no sense"))
        } catch { return .failure(PageProblem(BrainWords.clean(error.localizedDescription))) }
    }

    /// The totals. Which agent uses what stays out.
    static func load(_ json: BrainJSON) -> BrainJSON? {
        DataFetch.keep(["at", "processor_percent", "processors", "memory_used", "memory_total", "disk_used", "disk_total"], of: json)
    }

    private static let mostSchedules = 10

    /// Each schedule's name, state and the last line of its last run.
    private func schedules() async throws -> BrainJSON? {
        guard let all = try await run("schedule.list", [:])["schedules"]?.list else { return nil }
        var shown: [BrainJSON] = []
        for job in all.prefix(Self.mostSchedules) {
            guard let name = job["name"]?.text else { continue }
            // One that was removed in between leaves out its result, not the others.
            let result = job["last_run"]?.fields == nil ? nil : try? await run("schedule.result", ["name": .string(name)])
            shown.append(Self.schedule(name, job, result))
        }
        return .object(["schedules": .array(shown)])
    }

    static func schedule(_ name: String, _ job: BrainJSON, _ result: BrainJSON?) -> BrainJSON {
        let last = result?["run"] ?? job["last_run"]
        let lines = (result?["log"]?.text ?? "").split(whereSeparator: \.isNewline).map { BrainWords.clean(String($0)).trimmingCharacters(in: .whitespaces) }
        let line = lines.last { !$0.isEmpty }.map { $0.count > 200 ? String($0.prefix(200)) + "…" : $0 }
        let shownName = String(BrainWords.clean(name).prefix(DataFetch.longestText))
        let state: String? = last?["state"]?.text.map { String($0.prefix(30)) }
        let ended: Double? = last?["finished_at"]?.number ?? last?["started_at"]?.number
        let safeLine: String? = line.flatMap { SecretScan.reason($0) == nil ? $0 : nil }
        var fields: [String: BrainJSON] = ["name": .string(shownName), "enabled": .bool(job["enabled"]?.flag ?? false)]
        fields["state"] = state.map(BrainJSON.string) ?? .null
        fields["finished_at"] = ended.map { BrainJSON.double($0.rounded()) } ?? .null
        fields["line"] = safeLine.map(BrainJSON.string) ?? .null
        return .object(fields)
    }
}

/// The service holds a question until the connection is back. Nobody at a page should wait that long
/// without a word.
@MainActor
enum PagePatience {
    static let seconds = 20
    static let gaveUp = "Your server didn't answer in time. It may still do it once it is connected, so look before you try again."

    static func run(_ action: String, _ fields: [String: BrainJSON]) async throws -> BrainJSON {
        try await run { try await BrainService.shared.run(action, fields) }
    }

    static func run(wait: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(seconds)) },
                    _ ask: @escaping @MainActor () async throws -> BrainJSON) async throws -> BrainJSON {
        let asked = Task { () -> Result<BrainJSON, Error> in
            do { return .success(try await ask()) } catch { return .failure(error) }
        }
        guard let answer = await Patience.value(of: asked, orAfter: wait) else { throw PageProblem(gaveUp) }
        return try answer.get()
    }
}

/// The end of Sandtrout's bar above a page: how old its numbers are, and whether they are real.
enum PageNews {
    static func line(_ page: AgentPage, answers: [String: PageDataDesk.Answer], now: Date) -> (text: String, needsLook: Bool) {
        let shown = page.data.compactMap { answers[$0] }
        let examples = shown.filter(\.isExample).count
        if examples > 0 { return (examples == shown.count ? "Example numbers, none of them real" : "Partly example numbers, marked on the page", true) }
        let oldest = shown.compactMap(\.at).min()
        if let problem = shown.compactMap(\.problem).first {
            return ((BrainWords.ago(oldest, now: now).map { "Numbers from " + $0 } ?? "No numbers") + ": " + problem, true)
        }
        if let ago = BrainWords.ago(oldest, now: now) { return ("Updated " + ago, false) }
        return (BrainWords.ago(page.updatedAt, now: now).map { "Changed " + $0 } ?? "", false)
    }
}
