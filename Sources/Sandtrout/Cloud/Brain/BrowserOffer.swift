import Foundation

/// Tells the service which of its agents may use the browser on this Mac, and the way there: the
/// connection's own tunnel. The service keeps it in memory and forgets it with the connection, so it
/// is told again after every connect, and whenever an agent comes or goes.
@MainActor
final class BrowserOffer {
    static let capability = "browser"

    struct Doors {
        var isOn: () -> Bool
        var admit: (Set<UUID>) -> Void
        var token: (UUID) -> String
        /// The tools, those that only look, and what agents are told of them.
        var about: () -> [String: BrainJSON]
    }

    private enum Offer: Equatable {
        case off
        case on(port: Int, agents: Set<UUID>)
    }

    private let service: BrainService
    private let doors: Doors
    private var told: (connection: Int, offer: Offer)?

    init(_ service: BrainService, doors: Doors) { (self.service, self.doors) = (service, doors) }

    /// Called after every event, so it says something only when it differs.
    func serviceChanged() {
        guard let connection = service.connectionNumber else {
            // Without the connection there is no way here, and no pass is good.
            if told != nil { doors.admit([]) }
            return told = nil
        }
        guard service.session.isLive, service.session.capabilities.contains(Self.capability), let offer = offer(),
              told?.connection != connection || told?.offer != offer else { return }
        let isFirst = told?.connection != connection
        told = (connection, offer)
        switch offer {
        case .off:
            doors.admit([])
            service.tell("browser.offer", ["state": .string("off")])
        case .on(let port, let agents):
            // Before the service hands out the first pass.
            doors.admit(agents)
            service.tell("browser.offer", fields(port, agents, isFirst: isFirst))
        }
    }

    /// Nil while there is nothing to say: the server gave no tunnel, or not yet.
    private func offer() -> Offer? {
        guard doors.isOn() else { return .off }
        // An id that is no UUID has no session here.
        let agents = service.session.state.agents.values.filter(\.isOpen).compactMap { UUID(uuidString: $0.id) }
        return service.tunnelPort.map { .on(port: $0, agents: Set(agents)) }
    }

    private func fields(_ port: Int, _ agents: Set<UUID>, isFirst: Bool) -> [String: BrainJSON] {
        let ids = service.session.state.agents.keys
        let passes = ids.compactMap { id in UUID(uuidString: id).flatMap { agents.contains($0) ? (id, $0) : nil } }.sorted { $0.0 < $1.0 }.map { id, uuid in
            BrainJSON.object(["agent": .string(id), "session": .string(uuid.uuidString), "token": .string(doors.token(uuid))])
        }
        let offer: [String: BrainJSON] = ["state": .string("on"), "port": .int(port), "agents": .array(passes)]
        // The tools don't change while Sandtrout runs.
        return isFirst ? offer.merging(doors.about()) { mine, _ in mine } : offer
    }
}
