import AppKit

/// Keeps every card's changed files current, one question at a time.
@MainActor
final class BrainWorkWatch {
    /// How often the numbers of all are asked for, while somebody works or a reading is owed, and Sandtrout is in front.
    static let interval: TimeInterval = 120

    private var plan = BrainWorkPlan()
    private var reading: Task<Void, Never>?
    private var clock: Task<Void, Never>?

    nonisolated init() {}
    deinit {
        reading?.cancel()
        clock?.cancel()
    }

    func follow(_ agents: [BrainAgent], in store: SessionStore) {
        plan.follow(agents)
        guard store.brain?.session.isLive == true else { return }
        read(for: store)
        if clock == nil { clock = Task { [weak self, weak store] in await Self.tick(self, store) } }
    }

    private static func tick(_ first: BrainWorkWatch?, _ store: SessionStore?) async {
        weak var watch = first
        weak var store = store
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled, let watch, let store else { return }
            if NSApp?.isActive == true { await watch.askNumbers(for: store) }
        }
    }

    func askNumbers(for store: SessionStore, now: Date = Date()) async {
        guard plan.wantsNumbers, reading == nil, let brain = store.brain else { return }
        guard case .gave(let json) = await brain.read(.work), let work = json["work"]?.fields else { return }
        // The names of the files are from before, but as many, with as many lines.
        for agent in plan.compare(work) { store.brainSession(agent)?.serverWork?.readAt = now }
        read(for: store)
    }

    private func read(for store: SessionStore) {
        guard reading == nil, !plan.due.isEmpty else { return }
        reading = Task { [weak self, weak store] in
            while !Task.isCancelled, let next = self?.plan.next(), let brain = store?.brain {
                let answer = await brain.read(.changes(agent: next.agent, uncommittedOnly: false, patch: false, paths: []))
                guard !Task.isCancelled, let self, let store else { return }
                switch answer {
                case .gave(let json):
                    self.plan.wasRead(next.agent)
                    store.brainWorkRead(json["changes"], of: next.agent, turnEnded: next.turnEnded)
                case .refused: self.plan.wasRefused(next)
                case .unreachable:
                    self.plan.again(next)
                    self.reading = nil
                    return
                }
            }
            self?.reading = nil
        }
    }
}

extension SessionStore {
    fileprivate func brainWorkRead(_ json: BrainJSON?, of agent: String, turnEnded: Bool) {
        guard let session = brainSession(agent) else { return }
        guard let changes = BrainChanges(json) else {
            // Null is an answer too: there is no repository.
            if json == .null { session.serverWork = ServerWork(facts: WorkFacts(folder: session.spec.cwd), readAt: Date(), hasRepository: false) }
            return
        }
        serverWorkRead(session, changes.facts, turnEnded: turnEnded)
    }
}

extension BrainChanges {
    /// As every other server agent's work is kept.
    var facts: WorkFacts {
        WorkFacts(branch: branch, folder: folder, files: files.map(\.path), isOnBox: true, unpushed: unpushed, uncommitted: uncommitted,
                  fileCount: fileCount, added: added, removed: removed, checkout: folder)
    }
}

/// What the service says of an agent's work beyond its state. Nil and empty mean that nobody said.
struct BrainFacts: Equatable {
    var waitsFor: [String] = []
    /// Its last words are about earlier work.
    var isReplyOld = false
    var lastReplyAt: Date?
    /// How it said its present work ended.
    var result: BrainResult?
    /// The program doesn't tell what its work costs.
    var hidesCost = false
    var limits: [BrainUsage.Limit] = []
    var limitsAt: Date?

    init(_ record: BrainAgent) {
        waitsFor = (record.waitsFor ?? []).map(BrainWords.clean)
        isReplyOld = record.isReplyOld
        lastReplyAt = record.lastReplyAt
        result = record.isResultOld ? nil : record.result
        hidesCost = record.usage?.costUSD == nil && record.usage?.at != nil
        limits = record.usage?.limits ?? []
        limitsAt = record.usage?.at
    }

    /// The fullest window from which on it is worth a mark on the card, unless it has reset since.
    func tightLimit(now: Date = Date()) -> BrainUsage.Limit? {
        limits.filter { $0.usedPercent >= 90 && $0.isCurrent(now: now) }.max { $0.usedPercent < $1.usedPercent }
    }
}

extension BrainUsage.Limit {
    var name: String { window == "5h" ? "5 hours" : window == "week" ? "Week" : BrainWords.clean(window) }
    func isCurrent(now: Date = Date()) -> Bool { resetsAt.map { $0 > now } ?? true }

    /// "92% used · resets 3:45 PM". One that has reset since says so: what was used after it, nobody read.
    func words(now: Date = Date()) -> String {
        guard isCurrent(now: now) else { return "has reset since" }
        return "\(percentText(usedPercent)) used" + (resetsAt.map { " · resets " + LimitStop.when($0, now: now) } ?? "")
    }
}

extension BrainUsage {
    var rateLimits: RateLimits? {
        guard let limits, !limits.isEmpty else { return nil }
        let short = limits.first { $0.window == "5h" }, week = limits.first { $0.window == "week" }
        return RateLimits(fiveHourPercent: short?.usedPercent, fiveHourResets: short?.resetsAt,
                          sevenDayPercent: week?.usedPercent, sevenDayResets: week?.resetsAt, readAt: at)
    }
}

extension TaskProgress {
    init(_ todos: [BrainTodo]) {
        self.init(subjects: Dictionary(todos.map { ($0.id, BrainWords.clean($0.text)) }) { $1 },
                  completed: Set(todos.filter(\.isDone).map(\.id)), order: todos.map(\.id))
    }
}

extension BrainAgent {
    /// Why it failed, with the reset of the limit it ran into where that is known.
    func failure(now: Date = Date()) -> String {
        let said = lastError.map(BrainWords.clean)
        guard stopKind == "limit" else { return said ?? "it failed and gave no reason" }
        let full = (usage?.limits ?? []).filter { $0.usedPercent >= 95 && $0.isCurrent(now: now) }.max { ($0.resetsAt ?? .distantPast) < ($1.resetsAt ?? .distantPast) }
        let stop = LimitStop(scope: full.map { $0.window == "week" ? .weekly : .session } ?? .unknown, resetsAt: full?.resetsAt, words: said)
        return stop.text(now: now)
    }
}
