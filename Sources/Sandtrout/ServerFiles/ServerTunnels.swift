import Foundation

/// Tunnels to the ports of the brain's agents. The rules are those of every other tunnel
/// (`CloudPorts`): on this Mac's own address only, opened when the owner asks, back after a dropped
/// link. Only the way there is its own, as these agents have no `ControlLink`.
@MainActor
final class ServerTunnels {
    static let shared = ServerTunnels()
    /// The name its ports go by, apart from the same server's agents of the other kind.
    nonisolated static let box = "brain"

    /// The connection, as far as the tunnels see it.
    struct Wire {
        var start: () -> Void
        var stop: () -> Void
        var forward: @MainActor (PortForward.Action, PortForward) async -> Bool
        var problem: () -> String?
    }

    private struct Agent {
        weak var session: TerminalSession?
        var ports: Set<UInt16>
    }

    /// A dev server that restarts is away for a moment, and so is one of a server that comes back:
    /// its tunnel stays.
    private static let staysFor: TimeInterval = 60

    private let wire: Wire
    private let ports: CloudPorts
    private let now: () -> Date
    private let wait: TimeInterval
    /// What the brain says each agent listens on.
    private var reported: [UUID: Agent] = [:]
    /// Ports of clicked links that the brain gives to nobody (yet): the agent's whose link it was.
    private var claimed: [UInt16: Agent] = [:]
    /// Whose each open port was last. The brain takes one off an agent as soon as its server restarts.
    private var keepers: [UInt16: Agent] = [:]
    private var seen: [UInt16: (at: Date, ipv6Only: Bool)] = [:]
    private var isUp = false
    private var opening = 0

    private convenience init() {
        let wire = ServerWire()
        self.init(wire: .init(start: wire.start, stop: wire.stop, forward: wire.forward, problem: { wire.problem }))
        wire.heard = { [weak self] in self?.heard($0) }
        wire.dropped = { [weak self] in self?.dropped() }
    }

    init(wire: Wire, isFree: @escaping (UInt16) -> Bool = LocalPorts.isFree, isShared: @escaping (UInt16) -> Bool = LocalPorts.isShared,
         wait: TimeInterval = 20, now: @escaping () -> Date = Date.init) {
        self.wire = wire
        self.wait = wait
        self.now = now
        ports = CloudPorts(isReserved: CloudSessions.isPortReserved, isFree: isFree, isShared: isShared) { _, action, forward in
            await wire.forward(action, forward)
        }
    }

    func report(_ list: [Int], of session: TerminalSession) {
        let ports = Set(list.compactMap { BoxListener.port(Substring(String($0))) })
        if let known = reported[session.id], known.session === session, known.ports == ports { return }
        reported[session.id] = Agent(session: session, ports: ports)
        if isUp { refresh() } else { showReported() }
    }

    /// From a card or the list.
    func open(_ port: BoxPort) async -> Int? {
        guard let remote = UInt16(exactly: port.remote), let session = owner(of: remote) else { return nil }
        switch await open(remote, for: session) {
        case .success(let local): return local
        case .failure(let problem):
            session.record(.note, "Port \(remote) of the server didn't open. " + problem.words(remote))
            return nil
        }
    }

    func open(_ remote: UInt16, for session: TerminalSession) async -> Result<Int, ServerPorts.Problem> {
        opening += 1
        defer {
            opening -= 1
            rest()
        }
        if owner(of: remote) == nil { claimed[remote] = Agent(session: session, ports: [remote]) }
        if isUp { refresh() }
        wire.start()
        if let problem = await untilSeen(remote) { return .failure(problem) }
        guard let local = await ports.open(remote, box: Self.box) else { return .failure(.refused) }
        keepers[remote] = Agent(session: owner(of: remote) ?? session, ports: [remote])
        return .success(local)
    }

    /// For the page of an agent's browser: only what an agent listens on, and a number that is on
    /// nobody's card. The service takes a moment to tell whose a server is that just started.
    func browse(_ remote: UInt16) async -> Int? {
        opening += 1
        defer {
            opening -= 1
            rest()
        }
        wire.start()
        guard await untilSeen(remote) == nil else { return nil }
        for _ in 0..<50 where owner(of: remote) == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let session = owner(of: remote) else { return nil }
        refresh()
        guard let local = await ports.browse(remote, box: Self.box) else { return nil }
        keepers[remote] = Agent(session: session, ports: [remote])
        return local
    }

    /// No agent has a browser any more.
    func stopBrowsing() {
        ports.stopBrowsing(box: Self.box)
        rest()
    }

    func close(_ remote: UInt16) {
        ports.close(remote, box: Self.box)
        rest()
    }

    /// A server that just started shows up at one of the next words.
    private func untilSeen(_ remote: UInt16) async -> ServerPorts.Problem? {
        let end = Date().addingTimeInterval(wait)
        var upSince: Date?
        while Date() < end {
            if isUp, seen[remote] != nil { return nil }
            upSince = isUp ? upSince ?? Date() : nil
            if let upSince, Date().timeIntervalSince(upSince) > wait / 3 { return .nothingListens }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return isUp ? .nothingListens : .unreachable(wire.problem())
    }

    func heard(_ listeners: [BoxListener]) {
        let now = now()
        // While the link was down nobody looked: what was open gets its time from here.
        if !isUp { for port in seen.keys { seen[port]?.at = now } }
        isUp = true
        for port in Set(listeners.map(\.port)) {
            seen[port] = (now, listeners.filter { $0.port == port }.allSatisfy(\.ipv6Only))
        }
        seen = seen.filter { now.timeIntervalSince($0.value.at) < Self.staysFor }
        refresh()
        rest()
    }

    func dropped() {
        isUp = false
        let open = ports.inUse(box: Self.box)
        seen = seen.filter { open.contains($0.key) }
        ports.dropped(box: Self.box)
        showReported()
    }

    private func owner(of port: UInt16) -> TerminalSession? {
        reported.values.first { $0.ports.contains(port) && $0.session != nil }?.session ?? claimed[port]?.session ?? keepers[port]?.session
    }

    private func refresh() {
        reported = reported.filter { $0.value.session != nil }
        // The brain knows better whose it is.
        claimed = claimed.filter { port, agent in agent.session != nil && !reported.values.contains { $0.ports.contains(port) } }
        let open = ports.inUse(box: Self.box)
        keepers = Dictionary(uniqueKeysWithValues: open.compactMap { port in owner(of: port).map { (port, Agent(session: $0, ports: [port])) } })
        var all: [UUID: (session: TerminalSession, ports: Set<UInt16>)] = [:]
        for agent in Array(reported.values) + Array(claimed.values) + Array(keepers.values) {
            guard let session = agent.session else { continue }
            all[session.id, default: (session, [])].ports.formUnion(agent.ports)
        }
        let listeners = all.values.flatMap { agent in
            agent.ports.sorted().compactMap { port in seen[port].map { BoxListener(owner: agent.session.id.uuidString, port: port, ipv6Only: $0.ipv6Only) } }
        }
        let agents = all.values.map { Self.agent($0.session) }.sorted { $0.id.uuidString < $1.id.uuidString }
        ports.look(listeners, box: Self.box, agents: agents)
    }

    private static func agent(_ session: TerminalSession) -> CloudPorts.Agent {
        let root = session.git?.mainRoot ?? session.spec.cwd
        return .init(id: session.id, names: [session.id.uuidString], project: CloudProject(root: root, name: (root as NSString).lastPathComponent),
                     show: { [weak session] open, onBox in
                         guard let session else { return }
                         if session.ports != open { session.ports = open }
                         if session.boxPorts != onBox { session.boxPorts = onBox }
                     })
    }

    /// Without a connection every port of the agents is one that isn't open here.
    private func showReported() {
        for agent in reported.values { agent.session.map { Self.agent($0).show([], agent.ports.sorted().map { BoxPort(box: Self.box, remote: Int($0)) }) } }
    }

    /// Nobody needs the connection any more.
    private func rest() {
        guard opening == 0, ports.inUse(box: Self.box).isEmpty else { return }
        claimed = [:]
        wire.stop()
    }
}
