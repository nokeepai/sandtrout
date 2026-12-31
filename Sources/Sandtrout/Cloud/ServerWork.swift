import Foundation

/// What a server agent's checkout held when it was last read. Kept while the server can't be
/// reached, with its age, so that an old number is never taken for today's.
struct ServerWork: Equatable {
    var facts: WorkFacts
    var readAt: Date
    /// Whether the way to its server is open now.
    var isLinked = true
    /// False: there is nothing to count its changes against.
    var hasRepository = true

    /// Twice the pace of `ServerWorkWatch`: older than this, a number says how old it is.
    static let currentFor: TimeInterval = 240
    static let unread = "changes not read yet"

    /// Nil while the numbers can pass for now's.
    func age(now: Date = Date()) -> String? {
        let read = "read " + Silence.ago(readAt, now: now)
        if !isLinked { return read + ", no link to the server now" }
        return now.timeIntervalSince(readAt) > Self.currentFor ? read : nil
    }

    /// "+40 −2 · 3 files · 1 uncommitted · 2 unpushed (read 12 min ago)".
    func text(now: Date = Date()) -> String {
        let parts = [filesText, count(facts.uncommitted, "uncommitted"), count(facts.unpushed, "unpushed")].compactMap { $0 }
        let said = parts.isEmpty ? "no changes" : parts.joined(separator: " · ")
        return said + (age(now: now).map { " (\($0))" } ?? "")
    }

    /// Nil when there are none.
    var filesText: String? {
        guard hasRepository else { return "no Git repository" }
        guard let files = facts.changedFiles else { return "changed files unknown" }
        guard files > 0 else { return nil }
        return facts.stat?.text ?? "\(files) file\(files == 1 ? "" : "s"), lines not counted"
    }

    private func count(_ number: Int?, _ word: String) -> String? { number.flatMap { $0 > 0 ? "\($0) \(word)" : nil } }
}

extension WorkFacts {
    /// All of them, also when `files` is cut short.
    var changedFiles: Int? { files.map { fileCount ?? $0.count } }
    var stat: DiffStat? {
        guard let changedFiles, let added, let removed else { return nil }
        return DiffStat(added: added, removed: removed, files: changedFiles)
    }
}

extension TerminalSession {
    /// Nil for an agent on this Mac, and until it was read once. An agent nobody can hear has no
    /// current numbers, whatever the link says.
    var workOnServer: ServerWork? {
        guard spec.isCloud, var work = serverWork else { return nil }
        if silence != nil { work.isLinked = false }
        return work
    }

    /// Files it left uncommitted on the server, while that can be known.
    var uncommittedNow: Int? { workOnServer.flatMap { $0.isLinked ? $0.facts.uncommitted : nil } }

    /// Nil for an agent on this Mac.
    func serverWorkText(now: Date = Date()) -> String? {
        spec.isCloud ? workOnServer?.text(now: now) ?? ServerWork.unread : nil
    }
}

/// Which server agent's work is read next. sshd takes few commands at a time and there can be 20
/// agents, so each server gets one after the other, with a pause between.
@MainActor
final class ServerWorkWatch {
    struct Candidate: Equatable {
        var id: UUID
        var server: String
        var isWorking: Bool
        /// It was read before, by this Sandtrout.
        var isKnown: Bool
    }

    /// How often a working agent is read, and how soon a reading that failed is tried again.
    static let interval: TimeInterval = 120
    static let pause: TimeInterval = 1

    private var last: [String: Task<Void, Never>] = [:]
    private var waiting: [UUID: Task<WorkFacts?, Never>] = [:]
    private var inLine: [String: Int] = [:]
    private var freeSince: [String: Date] = [:]
    /// Turns that ended and whose work wasn't read since.
    private var ended: [UUID: Date] = [:]
    private var asked: [UUID: Date] = [:]

    func turnEnded(_ id: UUID, at now: Date = Date()) { ended[id] = now }

    func forget(_ id: UUID) {
        ended[id] = nil
        asked[id] = nil
    }

    /// At most one per server: a finished turn first, then one never read, then who works.
    func due(_ candidates: [Candidate], now: Date = Date()) -> [Candidate] {
        Dictionary(grouping: candidates, by: \.server).compactMap { server, agents in
            guard inLine[server, default: 0] == 0,
                  freeSince[server].map({ now.timeIntervalSince($0) >= Self.pause }) ?? true else { return nil }
            let ranked = agents.compactMap { agent in rank(agent, now: now).map { (agent, $0, asked[agent.id] ?? .distantPast) } }
            return ranked.min { ($0.1, $0.2) < ($1.1, $1.2) }?.0
        }
    }

    private func rank(_ agent: Candidate, now: Date) -> Int? {
        let asked = asked[agent.id] ?? .distantPast
        if let end = ended[agent.id], asked < end { return 0 }
        guard now.timeIntervalSince(asked) >= Self.interval else { return nil }
        if ended[agent.id] != nil { return 0 }
        if !agent.isKnown { return 1 }
        return agent.isWorking ? 2 : nil
    }

    /// Asks once whoever is before it has its answer. Asking again for an agent still in line
    /// joins that. `took` hears each answer once, and whether it is the first since a turn ended.
    func read(_ id: UUID, on server: String, ask: @escaping @MainActor () async -> WorkFacts?,
              took: @escaping @MainActor (WorkFacts, _ turnEnded: Bool) -> Void) async -> WorkFacts? {
        if let joined = waiting[id] { return await joined.value }
        let before = last[server]
        inLine[server, default: 0] += 1
        let task = Task { @MainActor () -> WorkFacts? in
            await before?.value
            self.waiting[id] = nil
            let start = Date()
            self.asked[id] = start
            let facts = await ask()
            self.inLine[server, default: 1] -= 1
            self.freeSince[server] = Date()
            guard let facts else { return nil }
            let isFirst = self.ended[id].map { $0 <= start } ?? false
            if isFirst { self.ended[id] = nil }
            took(facts, isFirst)
            return facts
        }
        waiting[id] = task
        last[server] = Task { _ = await task.value }
        return await task.value
    }
}

extension CloudSessions {
    /// Nil while the box can't be asked: it stopped, or the link is down.
    func workFacts(for spec: LaunchSpec) async -> WorkFacts? {
        guard openLink(of: spec.id) != nil, let server = boxID(of: spec.id) else { return nil }
        return await workWatch.read(spec.id, on: server, ask: { [weak self] in
            // Looked up again: the link may have dropped while it stood in line.
            guard let (link, plan) = self?.openLink(of: spec.id),
                  let script = BoxWorkFacts.script(project: plan.projectName, folder: CloudTransport.worktreeFolder(for: spec) ?? plan.remoteDir,
                                                   base: spec.baseBranch),
                  let output = await link.ask(script, within: 15) else { return nil }
            return BoxWorkFacts.parse(output)
        }, took: { facts, turnEnded in
            guard let store = TerminalSessionFactory.store, let session = store.sessions.first(where: { $0.id == spec.id }) else { return }
            store.serverWorkRead(session, facts, turnEnded: turnEnded)
        })
    }

    /// A server agent's turn ended: what it left is read as soon as its server is free.
    func turnEnded(_ session: TerminalSession) {
        workWatch.turnEnded(session.id)
        guard let store = session.store else { return }
        // After the callers of this moment, who may ask for the same reading.
        Task { [weak self] in self?.readDueWork(store.sessions) }
    }

    /// Every process poll, and after each reading: the next agent whose work is due.
    func readDueWork(_ sessions: [TerminalSession]) {
        let candidates = sessions.compactMap { session -> ServerWorkWatch.Candidate? in
            guard session.spec.isCloud, openLink(of: session.id) != nil, let server = boxID(of: session.id) else { return nil }
            switch session.state {
            // Its checkout may not be there yet, or nobody works in it any more.
            case .starting, .exited: return nil
            default: break
            }
            return .init(id: session.id, server: server, isWorking: session.state == .working || session.pendingWork() != nil,
                         isKnown: session.serverWork != nil)
        }
        for next in workWatch.due(candidates) {
            guard let session = sessions.first(where: { $0.id == next.id }) else { continue }
            Task { [weak self] in
                _ = await self?.workFacts(for: session.spec)
                try? await Task.sleep(for: .seconds(ServerWorkWatch.pause + 0.1))
                if let store = session.store { self?.readDueWork(store.sessions) }
            }
        }
    }
}
