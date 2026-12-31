import Foundation

/// `ht doctor`'s look at the way to the owner's server and back: ssh there, and from there through
/// the tunnel to Sandtrout's listener on this Mac, which is what hooks, messages and tools need.
enum ServerLinkCheck {
    enum Finding: Equatable, Sendable {
        /// The whole way works.
        case works
        /// ssh works, but what the server's port leads to isn't Sandtrout. `code`: what curl got, "000" for nothing.
        case noAnswer(code: String)
        /// ssh to the server fails.
        case unreachable(String)
        case noListener
    }

    /// Asks Sandtrout's own listener from the server, with no token: it answers 401, and nothing else on
    /// that port would be likely to. Prints only the number.
    static let probe = "curl -s -o /dev/null -m 5 -w '%{http_code}' -X POST http://127.0.0.1:\(ControlLink.boxPort)/mcp || true"

    static func finding(probe output: String) -> Finding {
        let code = output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(3)
        return code == "401" ? .works : .noAnswer(code: code.isEmpty ? "000" : String(code))
    }

    static func line(_ finding: Finding, wantsLink: Bool, linkProblem: String?) -> String {
        switch finding {
        case .works:
            return "✓ cloud: your server answers, and makers there reach Sandtrout on this Mac (tested now)"
        case .noListener:
            return "! cloud: " + LinkProblem.noListener
        case .unreachable(let why):
            return "! cloud: this Mac can't reach your server: \(why). Makers there go on working, but Sandtrout can't hear them"
        case .noAnswer(let code):
            // No agent is open, so no tunnel is either: that is how it should be.
            guard wantsLink || linkProblem != nil else {
                return "✓ cloud: your server answers over ssh (tested now). The way back to Sandtrout opens with the first maker there"
            }
            let why = linkProblem ?? (code == "000" ? "nothing answers on the server's port \(ControlLink.boxPort)"
                : "something other than Sandtrout answers on the server's port \(ControlLink.boxPort)")
            return "! cloud: your server answers over ssh, but makers there can't reach Sandtrout: \(why)"
        }
    }

    /// At most 20 seconds. Starts no agent and leaves nothing behind on the server.
    @MainActor
    static func run(provider: BoxProvider = DedicatedProvider(), directory: URL = CloudSessions.directory) async -> String? {
        guard let host = DedicatedHost.configured(in: directory) else { return nil }
        let sessions = CloudSessions.active
        let wantsLink = sessions?.cloudIDs.isEmpty == false, problem = sessions?.serverLinkProblem
        guard Bridge.port != nil else { return line(.noListener, wantsLink: wantsLink, linkProblem: problem) }
        if let output = await sessions?.openServerLink?.ask(probe, within: 8) {
            return line(finding(probe: output), wantsLink: wantsLink, linkProblem: problem)
        }
        do {
            let result = try await provider.run(host.id, command: probe, env: [:], stdin: nil, timeoutSeconds: 15)
            guard result.succeeded else { return line(.unreachable("the server took too long"), wantsLink: wantsLink, linkProblem: problem) }
            return line(finding(probe: result.stdout), wantsLink: wantsLink, linkProblem: problem)
        } catch {
            return line(.unreachable(LinkProblem.withoutAddresses("\(error)")), wantsLink: wantsLink, linkProblem: problem)
        }
    }
}
