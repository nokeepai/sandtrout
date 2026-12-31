import Foundation
import Network

/// Settings and launch menus check the registered SSH host pin and local key pair
/// without connecting to the VM or reading any private key.
/// Until the answer is yes, cloud controls lead to Settings › Your server instead of starting anything.
@MainActor
final class CloudAvailability: ObservableObject {
    static let shared = CloudAvailability()

    @Published private(set) var hasKey = false
    @Published private(set) var isReady = false
    /// It has been looked up at least once: before that, "not set up" would be a guess.
    @Published private(set) var isKnown = false
    private let lookup: @Sendable () -> Bool
    private let sshKey: @Sendable () -> Bool
    private var asked = 0
    private var monitor: NWPathMonitor?
    @Published private(set) var online = false
    var canMove: Bool { isReady && online }

    func watchConnection() {
        guard monitor == nil else { return }
        let path = NWPathMonitor()
        monitor = path
        path.pathUpdateHandler = { [weak self] update in
            let connected = update.status == .satisfied
            Task { @MainActor in
                self?.online = connected
                if connected { await self?.refresh() }
            }
        }
        path.start(queue: .main)
    }

    init(lookup: @escaping @Sendable () -> Bool = { DedicatedHost.configured() != nil },
         sshKey: @escaping @Sendable () -> Bool = { CloudSetupFacts.publicKey(for: BoxSSHKey()) != nil }) {
        self.lookup = lookup
        self.sshKey = sshKey
    }

    func refresh() async {
        let lookup = lookup, sshKey = sshKey
        asked += 1
        let ask = asked
        let (host, ssh) = await Task.detached { (lookup(), sshKey()) }.value
        // Overtaken by a later look, which may have seen the configuration change since.
        guard ask == asked else { return }
        if hasKey != host { hasKey = host }
        if isReady != (host && ssh) { isReady = host && ssh }
        if !isKnown { isKnown = true }
    }
}
