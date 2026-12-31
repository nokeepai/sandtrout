import Foundation

/// Which failed runs are news. A run is told once; one that ended before Sandtrout started is history.
struct ScheduleFailures {
    let since: Date
    /// The newest failed run told about, by task. Run numbers only go up.
    private var told: [String: Int] = [:]

    init(since: Date) { self.since = since }

    /// A stopped or interrupted run is no news: the owner or a restart ended it.
    mutating func news(in tasks: [ScheduledTask]) -> [ScheduledTask] {
        tasks.filter { task in
            guard let run = task.lastRun, [.failed, .timedOut].contains(run.state), run.id > told[task.name] ?? 0,
                  let finished = run.finishedAt, finished >= since else { return false }
            told[task.name] = run.id
            return task.seen != true
        }
    }
}

/// Looks at the task list now and then while its window is closed, so a task that fails every
/// time doesn't do so in silence. One for the jobs VM, one for the owner's server.
@MainActor
final class ScheduleWatch {
    static let pause: TimeInterval = 300
    private static let longestPause: TimeInterval = 3600
    private nonisolated static let reachedKey = "schedulesReached"

    var onFailure: ((ScheduledTask) -> Void)?
    private let list: @MainActor () async throws -> [ScheduledTask]
    private let isConfigured: () -> Bool
    private var failures: ScheduleFailures
    private var loop: Task<Void, Never>?
    private(set) var nextPause = ScheduleWatch.pause

    convenience init(client: ScheduleClient = .live, since: Date = Date(), isConfigured: @escaping () -> Bool = { ScheduleWatch.hasVM }) {
        self.init(since: since, isConfigured: isConfigured) { try await client.overview().jobs }
    }

    /// For the tasks on the owner's server, which another way leads to.
    init(since: Date = Date(), isConfigured: @escaping () -> Bool, list: @escaping @MainActor () async throws -> [ScheduledTask]) {
        self.list = list
        self.isConfigured = isConfigured
        failures = ScheduleFailures(since: since)
    }

    /// Paired with a server, or its task list was read once through an SSH alias made by hand.
    nonisolated static var hasVM: Bool {
        DedicatedHost.configured()?.host == DedicatedHost.workspace || UserDefaults.standard.bool(forKey: reachedKey)
    }

    static func rememberVM() { UserDefaults.standard.set(true, forKey: reachedKey) }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let pause = self?.nextPause else { return }
                do { try await Task.sleep(for: .seconds(pause)) } catch { return }
                await self?.poll()
            }
        }
    }

    /// A VM that can't be reached is asked less and less often, and nobody is told: the task
    /// list says so when it is opened.
    func poll() async {
        guard isConfigured() else { return }
        do {
            read(try await list())
            nextPause = Self.pause
        } catch { nextPause = min(nextPause * 2, Self.longestPause) }
    }

    /// Also given what the open window reads, so both tell of a run only once.
    func read(_ tasks: [ScheduledTask]) {
        for task in failures.news(in: tasks) { onFailure?(task) }
    }
}
