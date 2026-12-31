import Foundation

/// The one way to open a port of an agent's server on this Mac, whichever kind of agent it is.
@MainActor
enum ServerPorts {
    enum Problem: Error, Equatable {
        case nothingListens, unreachable(String?), refused

        func words(_ port: UInt16) -> String {
            switch self {
            case .nothingListens: "Nothing on the server answers there now. Is the maker's dev server running?"
            case .unreachable(let why): "Your server can't be reached" + (why.map { ": " + $0 } ?? ".")
            case .refused: "Sandtrout couldn't open it on this Mac. Up to \(PortForwarder.limit) ports of a server can be open at once."
            }
        }
    }

    /// Which ports the server says this agent listens on: the brain's records come in here.
    static func report(_ ports: [Int], of session: TerminalSession) { ServerTunnels.shared.report(ports, of: session) }

    static func open(_ port: UInt16, for session: TerminalSession, _ place: ServerPlace) async -> Result<DevServer, Problem> {
        guard let box = place.box else { return await ServerTunnels.shared.open(port, for: session).map(DevServer.init(port:)) }
        guard let ports = CloudSessions.active?.ports else { return .failure(.unreachable(nil)) }
        // The link looks at the server every few seconds: a dev server that just started may not be known.
        for _ in 0..<20 where !ports.listens(port, box: box) { try? await Task.sleep(for: .seconds(1)) }
        guard ports.listens(port, box: box) else {
            return .failure(CloudSessions.active?.isLinked(session.id) == true ? .nothingListens : .unreachable(CloudSessions.active?.serverLinkProblem))
        }
        return await ports.open(port, box: box).map { .success(DevServer(port: $0)) } ?? .failure(.refused)
    }
}
