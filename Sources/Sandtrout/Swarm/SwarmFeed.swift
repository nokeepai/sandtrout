import Combine
import Foundation

/// What the swarm page shows, live: the agents and groups of the store, and the messages the
/// service on the server says are on their way. It only reads. An agent that changes is read again
/// alone, and nothing is published unless the picture differs.
@MainActor
final class SwarmFeed: ObservableObject {
    @Published private(set) var snapshot = SwarmSnapshot.empty
    @Published private(set) var flights: [SwarmFlight] = []

    /// Changes come in bursts, and are announced before they are made: one look after each burst.
    private static let pause = 0.15

    private let store: SessionStore
    private var seats: [UUID: SwarmSeat] = [:]
    private var sessions: [String: TerminalSession] = [:]
    private var changed: Set<UUID> = []
    private var following: [UUID: AnyCancellable] = [:]
    private var sources: [AnyCancellable] = []
    private weak var service: BrainService?
    private var traffic = SwarmTraffic()
    private var isDue = false, isLanding = false

    init(store: SessionStore) {
        self.store = store
        store.objectWillChange.sink { [weak self] _ in self?.look() }.store(in: &sources)
        refresh()
    }

    /// The agent behind a mark. Nil once it is closed.
    func session(_ agentID: String) -> TerminalSession? { sessions[agentID] }

    /// The group behind a pool. Nil for a project's pool, and once the group is gone.
    func group(_ poolID: String) -> SessionGroup? { store.groups.first { $0.id.uuidString == poolID } }

    private func look() {
        guard !isDue else { return }
        isDue = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pause) { [weak self] in
            self?.isDue = false
            self?.refresh()
        }
    }

    private func refresh() {
        followService()
        let agents = store.sessions.filter { $0.kind.isAgent && !$0.isNaib }
        followSessions(agents)
        for session in agents where seats[session.id] == nil || changed.contains(session.id) { seats[session.id] = SwarmSeat(session) }
        changed = []
        let groups = store.groups.map {
            SwarmGroupSeat(id: $0.id.uuidString, name: $0.name, members: $0.members.map(\.uuidString), lead: $0.lead?.uuidString, isPaused: $0.isPaused == true)
        }
        let next = SwarmSnapshot.make(agents.compactMap { seats[$0.id] }, groups: groups)
        if next != snapshot { snapshot = next }
        followMessages()
    }

    // MARK: - What it listens to

    /// The service may come after the page.
    private func followService() {
        guard let brain = store.brain, brain !== service else { return }
        service = brain
        brain.objectWillChange.sink { [weak self] _ in self?.look() }.store(in: &sources)
    }

    private func followSessions(_ agents: [TerminalSession]) {
        let now = Set(agents.map(\.id))
        for id in following.keys where !now.contains(id) { (following[id], seats[id]) = (nil, nil) }
        for session in agents where following[session.id] == nil {
            let id = session.id
            following[id] = session.objectWillChange.sink { [weak self] _ in
                self?.changed.insert(id)
                self?.look()
            }
        }
        sessions = Dictionary(agents.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { $1 })
    }

    // MARK: - Messages

    private func followMessages() {
        guard let service, service.isOn else { return show([]) }
        let state = service.session.state, places = SwarmPlaces(store.sessions, state)
        traffic.take(places.posts(in: state, pools: Set(snapshot.pools.map(\.id))), isLive: service.session.isLive, now: Date()) { snapshot.agents[$0]?.poolID }
        show(traffic.flights)
        guard !traffic.flights.isEmpty, !isLanding else { return }
        // Once per light, so that a map opened later doesn't let an old one fly.
        isLanding = true
        DispatchQueue.main.asyncAfter(deadline: .now() + SwarmTraffic.flight) { [weak self] in
            self?.isLanding = false
            self?.look()
        }
    }

    private func show(_ next: [SwarmFlight]) { if next != flights { flights = next } }
}

/// Who is who in the service's messages.
struct SwarmPlaces {
    private var byServerID: [String: SwarmPlace] = [:]
    private var byLabel: [String: SwarmPlace] = [:]

    @MainActor init(_ sessions: [TerminalSession], _ state: BrainState) {
        for session in sessions where session.kind.isAgent {
            let place: SwarmPlace = session.isNaib ? .naib : .agent(session.id.uuidString)
            if let id = session.spec.brain?.agent { byServerID[id] = place }
            byLabel[session.label] = place
        }
        for agent in state.agents.values where agent.isOrganizer { byServerID[agent.id] = .naib }
    }

    /// Messages that have left their queue, oldest first. One that waits hasn't gone anywhere yet,
    /// and one that was refused or taken back never did.
    func posts(in state: BrainState, pools: Set<String>) -> [SwarmPost] {
        var known: Set<String> = []
        return state.messages.values.filter { [.sending, .delivered, .read].contains($0.state) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            .compactMap { message -> SwarmPost? in
                let key = message.post ?? message.id
                guard !known.contains(key), let from = sender(of: message), let to = target(of: message, pools) else { return nil }
                known.insert(key)
                return SwarmPost(key: key, from: from, to: to, text: BrainWords.clean(SwarmSeat.line(message.text)))
            }
    }

    /// Nil when it can't be said, as for Sandtrout's own notes: then nothing flies.
    private func sender(of message: BrainMessage) -> SwarmPlace? {
        if let id = message.senderID { return byServerID[id] }
        if message.isFromAgent { return byLabel[message.sender] }
        // An older service has an agent's words as the window's own.
        return message.isFromOwner && !message.text.hasPrefix(agentMessagePrefix) ? .owner : nil
    }

    private func target(of message: BrainMessage, _ pools: Set<String>) -> SwarmPlace? {
        guard message.post != nil, let group = message.group else { return message.targetID.flatMap { byServerID[$0] } }
        guard let id = UUID(uuidString: group)?.uuidString, pools.contains(id) else { return nil }
        return .pool(id)
    }
}

// MARK: - One agent

extension SwarmSeat {
    /// The words and states of its row in the sidebar.
    @MainActor init(_ session: TerminalSession) {
        let (state, doing) = Self.standing(session)
        self.init(id: session.id.uuidString, label: session.label, kind: session.kind, state: state, doing: Self.line(doing),
                  project: session.git?.project ?? "Scratch",
                  startedBy: session.spec.isSubagent ? session.spec.delegatedBy?.session.uuidString : nil,
                  group: session.spec.isSubagent ? session.spec.group?.uuidString : nil,
                  speaksFor: session.spec.chromeHelperFor?.uuidString)
    }

    @MainActor private static func standing(_ session: TerminalSession) -> (SwarmState, String) {
        if let asks = question(session) { return (.asks, asks) }
        if session.silence != nil, session.state != .exited(0) { return (.resting, "Can't be heard") }
        if session.isAsleep { return (.resting, "Asleep") }
        if session.resumeAt != nil { return (.resting, "Goes on when its limit resets") }
        switch session.state {
        case .needsInput: return (.working, "With Naib")
        case .starting: return (.working, "Starting")
        case .working, .running: return (.working, session.activity ?? session.agentStatus ?? "Working")
        case .failed(let why): return (.failed, why)
        case .exited(let code): return code == 0 ? (.resting, "Ended") : (.failed, "Ended with exit code \(code)")
        case .idle: return resting(session)
        }
    }

    @MainActor private static func resting(_ session: TerminalSession) -> (SwarmState, String) {
        let word = session.statusWord
        if let pending = session.pendingWork() {
            let isAtWork = !session.runningSubagents.isEmpty || session.store?.ownJob(session) != nil
            return (isAtWork ? .working : .resting, pending.detail)
        }
        return word == "Done" ? (.done, session.agentStatus ?? session.summary ?? word) : (.resting, word)
    }

    /// What it wants from the owner, or nil. Also a question at the end of its last words.
    @MainActor private static func question(_ session: TerminalSession) -> String? {
        if session.signInNeeded { return "Needs you to sign in" }
        if session.limitStop != nil, session.resumeAt == nil { return "Stopped at its usage limit" }
        guard session.needsUserAttention, !session.waitingOnNaib else { return session.askedInReply }
        if session.pendingPlan != nil { return "Has a plan for you to read" }
        return session.pendingQuestion?.items.first?.question ?? session.pendingRequest ?? session.state.detail ?? "Has a question"
    }

    /// The first line that says something, short enough for a mark on the map.
    static func line(_ text: String) -> String {
        let first = text.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return first.count > 160 ? String(first.prefix(160)) + "…" : first
    }
}
