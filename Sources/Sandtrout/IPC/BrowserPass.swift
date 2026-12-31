import CryptoKit
import Foundation

/// What lets an agent of the service on the server use its browser on this Mac, and nothing else: it
/// opens `/browser`, for that agent alone, until Sandtrout ends. It isn't the hook token of the older
/// server agents, which also opens Sandtrout's own tools. The service asks for it at each call
/// (`BrowserOffer`), so it may change with every start of Sandtrout.
enum BrowserPass {
    /// Only ever in memory.
    private static let secret = SymmetricKey(size: .bits256)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var guests: Set<UUID> = []

    /// Exactly these agents may come in from now on. Read from the listener's threads.
    static func admit(only agents: Set<UUID>) { lock.withLock { guests = agents } }

    /// `session` as a request names it: a UUID in any case.
    static func admits(_ session: String) -> Bool {
        UUID(uuidString: session).map { id in lock.withLock { guests.contains(id) } } ?? false
    }

    static func token(for agent: UUID) -> String { token(for: agent, secret: secret) }

    static func token(for agent: UUID, secret: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("browser:\(agent.uuidString)".utf8), using: secret).map { String(format: "%02x", $0) }.joined()
    }
}
