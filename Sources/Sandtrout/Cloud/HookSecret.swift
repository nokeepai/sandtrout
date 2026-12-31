import Combine
import CryptoKit
import Foundation
import Security

/// What the Keychain says about the hook secret.
enum HookSecretRead: Equatable {
    case found(Data)
    /// None was ever stored.
    case missing
    /// There is one, or may be, and Sandtrout didn't get it: denied, dismissed or locked.
    case refused(String)
}

/// Where a hook-token secret is kept between launches.
protocol HookSecretStore {
    func read() -> HookSecretRead
    /// False when the item couldn't be added (another Sandtrout added it first, or no Keychain).
    func add(_ data: Data) -> Bool
}

/// Why the secret can't be used now.
struct HookSecretRefusal: Error, Equatable {
    let why: String
    static let headline = "Sandtrout can't hear makers on your server."
    static let startRefusal = "Sandtrout couldn't read its key for makers on your server from the Keychain. Allow it, then try again"
    var detail: String {
        "The Keychain didn't give Sandtrout the key it knows them by (\(why)). They go on working, and their news waits on the server. "
            + "Choose Allow to be asked again, then Always Allow."
    }
}

/// The secret HookServer derives session tokens from. It is created once and kept in the
/// Keychain, so an agent left running on a cloud box keeps a valid token across a Sandtrout restart
/// (a token is fixed in the agent's environment when it starts). One per Sandtrout home folder, so
/// a test copy on its own HT_HOME never shares tokens with the real one.
enum HookSecret {
    static let service = OurNames.keychainPrefix + "hook-secret"

    /// A new secret would shut out every agent that runs on a server, so one is made only when the
    /// Keychain says there is none. After an update macOS may take Sandtrout for another app and ask the
    /// owner; a no there must not cost them their agents.
    static func load() -> Result<SymmetricKey, HookSecretRefusal> {
        let places = OutsideNames.hookSecretPlaces(service: service, support: ControlPaths.supportDirectory.path,
                                                   home: FileManager.default.homeDirectoryForCurrentUser.path)
        let stores = places.map { KeychainHookSecretStore(service: $0.service, account: $0.account) }
        return load(store: stores[0], older: Array(stores.dropFirst()))
    }

    /// `older`: where it was kept under the app's names before. One found there is used and kept in
    /// `store` too; a refusal there is a refusal, never a reason for a new secret.
    static func load(store: HookSecretStore, older: [HookSecretStore] = []) -> Result<SymmetricKey, HookSecretRefusal> {
        switch store.read() {
        case .found(let data): return .success(SymmetricKey(data: data))
        case .refused(let why): return .failure(HookSecretRefusal(why: why))
        case .missing: break
        }
        for old in older {
            switch old.read() {
            case .found(let data):
                // Not kept is no harm: the old one is found again next time.
                _ = store.add(data)
                return .success(SymmetricKey(data: data))
            case .refused(let why): return .failure(HookSecretRefusal(why: why))
            case .missing: continue
            }
        }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        if store.add(fresh) { return .success(SymmetricKey(data: fresh)) }
        // Lost a race with another copy of Sandtrout: use the one it stored.
        switch store.read() {
        case .found(let data): return .success(SymmetricKey(data: data))
        case .refused(let why): return .failure(HookSecretRefusal(why: why))
        case .missing:
            NSLog("Sandtrout: the hook secret couldn't be kept in the Keychain; cloud makers need a restart after Sandtrout restarts")
            return .success(SymmetricKey(data: fresh))
        }
    }
}

/// The secret once it is known. A refusal is remembered too: every event from a server would
/// otherwise raise the Keychain's question again. Only the owner's "try again" asks once more.
final class HookSecretKeeper: @unchecked Sendable {
    typealias Load = () -> Result<SymmetricKey, HookSecretRefusal>
    private let lock = NSLock()
    private let load: Load
    private var known: Result<SymmetricKey, HookSecretRefusal>?
    /// Told once per refusal, on the thread that asked.
    var onRefusal: (@Sendable (HookSecretRefusal) -> Void)?

    init(_ load: @escaping Load) { self.load = load }

    /// Off the main thread: the first call may wait for the owner's answer.
    func key() -> SymmetricKey? {
        lock.lock()
        if let known {
            lock.unlock()
            return try? known.get()
        }
        let found = load()
        known = found
        lock.unlock()
        if case .failure(let refusal) = found { onRefusal?(refusal) }
        return try? found.get()
    }

    /// Asks the Keychain again after a refusal. True when the secret is known now.
    func tryAgain() -> Bool {
        lock.withLock { if case .failure = known { known = nil } }
        return key() != nil
    }
}

/// That the secret was refused, for Settings › Your server, where it can be asked for again.
@MainActor
final class HookSecretNotice: ObservableObject {
    static let shared = HookSecretNotice()
    @Published var refusal: HookSecretRefusal?

    func tryAgain() {
        Task {
            // Refused again, `onRefusal` says so.
            guard await Task.detached(operation: { HookServer.remoteSecret.tryAgain() }).value else { return }
            refusal = nil
            CloudSessions.active?.fetchWaitingEvents()
        }
    }
}

struct KeychainHookSecretStore: HookSecretStore {
    var service: String
    /// See `OutsideNames.hookSecretPlaces`.
    var account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read() -> HookSecretRead {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecSuccess {
            guard let data = item as? Data, !data.isEmpty else { return .refused("it holds an empty key") }
            return .found(data)
        }
        if status == errSecItemNotFound { return .missing }
        return .refused(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")
    }

    func add(_ data: Data) -> Bool {
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Tako hook secret"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
