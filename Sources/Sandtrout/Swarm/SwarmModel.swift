import Foundation

/// Where an agent stands on the map. Whoever draws it also gives it a word or a symbol: never
/// colour alone.
enum SwarmState: CaseIterable, Sendable { case asks, working, done, resting, failed }

struct SwarmAgent: Equatable, Identifiable, Sendable {
    /// Its session's `id.uuidString`.
    let id: String
    let label: String
    let kind: SessionKind
    let state: SwarmState
    /// One line: what it asks, does, or did last. May be empty.
    let doing: String
    let isLead: Bool
    let poolID: String
}

/// A group, or the agents of one project that are in no group.
struct SwarmPool: Equatable, Identifiable, Sendable {
    /// The group's `id.uuidString`, or "project:<name>". Which it is, `isGroup` says: nobody reads ids.
    let id: String
    let name: String
    /// In the order the sidebar has.
    let agentIDs: [String]
    let isGroup: Bool
    let isPaused: Bool
}

/// Naib and the owner are in neither: they are places of their own.
struct SwarmSnapshot: Equatable, Sendable {
    let pools: [SwarmPool]
    let agents: [String: SwarmAgent]

    static let empty = SwarmSnapshot(pools: [], agents: [:])
}

enum SwarmPlace: Hashable, Sendable { case naib, owner, agent(String), pool(String) }

/// A real message on its way. `count`: how many between the same two places share this light.
struct SwarmFlight: Equatable, Identifiable, Sendable {
    let id: String
    let from: SwarmPlace
    let to: SwarmPlace
    let text: String
    let count: Int
}

// MARK: - From facts to a snapshot

/// One agent as the store has it, before it has a place on the map.
struct SwarmSeat: Equatable, Sendable {
    let id: String
    let label: String
    let kind: SessionKind
    let state: SwarmState
    let doing: String
    let project: String
    /// A helper's agent, and the group it was started into.
    var startedBy: String?
    var group: String?
    /// It works in the owner's Chrome for this agent, which has the row; its questions show there.
    var speaksFor: String?
}

struct SwarmGroupSeat: Equatable, Sendable {
    let id: String
    let name: String
    let members: [String]
    var lead: String?
    var isPaused = false
}

extension SwarmSnapshot {
    /// One pass over the agents, whatever their number. Pools and agents keep the order they came in.
    static func make(_ seats: [SwarmSeat], groups: [SwarmGroupSeat]) -> SwarmSnapshot {
        let known = Set(seats.map(\.id))
        let shown = seats.filter { $0.speaksFor.map(known.contains) != true }
        let homes = homes(of: shown, groups: groups)
        let asking = Dictionary(seats.filter { $0.speaksFor != nil && $0.state == .asks }.map { ($0.speaksFor ?? "", $0.doing) }, uniquingKeysWith: { first, _ in first })
        let leads = Dictionary(groups.compactMap { group in group.lead.map { (group.id, $0) } }, uniquingKeysWith: { first, _ in first })
        var agents: [String: SwarmAgent] = [:], members: [String: [String]] = [:], projects: [String] = []
        for seat in shown {
            let pool = homes[seat.id] ?? projectID(seat.project)
            if members[pool] == nil, pool.hasPrefix(project) { projects.append(pool) }
            members[pool, default: []].append(seat.id)
            let asks = asking[seat.id]
            agents[seat.id] = SwarmAgent(id: seat.id, label: seat.label, kind: seat.kind, state: asks == nil ? seat.state : .asks,
                                         doing: asks ?? seat.doing, isLead: leads[pool] == seat.id, poolID: pool)
        }
        let grouped = groups.compactMap { group -> SwarmPool? in
            guard let inside = members[group.id] else { return nil }
            // The owner's own order first, then the helpers.
            let order = Dictionary(group.members.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            let sorted = inside.enumerated().sorted { (order[$0.element] ?? .max, $0.offset) < (order[$1.element] ?? .max, $1.offset) }.map(\.element)
            return SwarmPool(id: group.id, name: group.name, agentIDs: sorted, isGroup: true, isPaused: group.isPaused)
        }
        let loose = projects.map { SwarmPool(id: $0, name: String($0.dropFirst(project.count)), agentIDs: members[$0] ?? [], isGroup: false, isPaused: false) }
        return SwarmSnapshot(pools: grouped + loose, agents: agents)
    }

    private static let project = "project:"
    private static func projectID(_ name: String) -> String { project + name }

    /// The pool of each agent that is not simply in its own project's. A helper is where its group
    /// is, else where the agent that started it is.
    private static func homes(of seats: [SwarmSeat], groups: [SwarmGroupSeat]) -> [String: String] {
        let real = Set(groups.map(\.id)), byID = Dictionary(seats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var homes: [String: String] = [:]
        for group in groups { for member in group.members where homes[member] == nil { homes[member] = group.id } }
        for seat in seats where homes[seat.id] == nil {
            if let own = seat.group, real.contains(own) { homes[seat.id] = own }
        }
        for seat in seats where homes[seat.id] == nil && seat.startedBy != nil {
            // Bounded: records that name each other must not hang the page.
            var top = seat
            for _ in 0..<8 {
                guard homes[top.id] == nil, let above = top.startedBy.flatMap({ byID[$0] }) else { break }
                top = above
            }
            if top.id != seat.id { homes[seat.id] = homes[top.id] ?? projectID(top.project) }
        }
        return homes
    }
}

// MARK: - Messages on their way

/// A message, or a post to a whole group: one, however many copies the service made of it.
struct SwarmPost: Equatable, Sendable {
    let key: String
    let from: SwarmPlace
    let to: SwarmPlace
    let text: String
}

/// Which lights are in the air. It is told of every message that has left its queue, and lets each
/// fly once. No clock of its own: `now` comes from whoever asks.
struct SwarmTraffic {
    /// The owner can't follow more at once.
    static let most = 16
    /// How long a light counts as in the air: a further message between the same two joins it. No
    /// longer than the map draws it, or the one that joins would never be seen.
    static let flight: TimeInterval = 1.2
    /// After a connection the service first tells what happened meanwhile. That is no news.
    static let settling: TimeInterval = 2

    private static let mostRemembered = 5_000

    private var seen: Set<String> = []
    private var liveSince: Date?
    private var lights: [(flight: SwarmFlight, at: Date)] = []

    var flights: [SwarmFlight] { lights.map(\.flight) }

    /// `poolOf`: where an agent is, for when there is too much going on to show each one.
    mutating func take(_ posts: [SwarmPost], isLive: Bool, now: Date, poolOf: (String) -> String?) {
        lights.removeAll { now.timeIntervalSince($0.at) >= Self.flight }
        let fresh = posts.filter { !seen.contains($0.key) }
        // Also those that aren't told of now: a group that comes back brings its old posts again.
        if seen.count > Self.mostRemembered { seen = [] }
        seen.formUnion(posts.map(\.key))
        guard isLive else { liveSince = nil; return }
        let since = liveSince ?? now
        liveSince = since
        guard now.timeIntervalSince(since) >= Self.settling else { return }
        for post in fresh where post.from != post.to { fly(post, now, poolOf) }
    }

    private mutating func fly(_ post: SwarmPost, _ now: Date, _ poolOf: (String) -> String?) {
        if join(post.from, post.to, post.text) { return }
        if lights.count < Self.most { return add(post.from, post.to, post, now) }
        // Full: it joins one between the same two pools, or isn't drawn. It is never drawn wrongly.
        let from = Self.pool(post.from, poolOf), to = Self.pool(post.to, poolOf)
        if from != to { _ = join(from, to, post.text) }
    }

    private mutating func join(_ from: SwarmPlace, _ to: SwarmPlace, _ text: String) -> Bool {
        guard let index = lights.firstIndex(where: { $0.flight.from == from && $0.flight.to == to }) else { return false }
        let old = lights[index].flight
        lights[index].flight = SwarmFlight(id: old.id, from: from, to: to, text: text, count: old.count + 1)
        return true
    }

    private mutating func add(_ from: SwarmPlace, _ to: SwarmPlace, _ post: SwarmPost, _ now: Date) {
        lights.append((SwarmFlight(id: post.key, from: from, to: to, text: post.text, count: 1), now))
    }

    private static func pool(_ place: SwarmPlace, _ poolOf: (String) -> String?) -> SwarmPlace {
        if case .agent(let id) = place, let pool = poolOf(id) { return .pool(pool) }
        return place
    }
}
