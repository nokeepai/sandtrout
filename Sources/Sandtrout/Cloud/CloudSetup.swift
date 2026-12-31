import Foundation

/// What Settings › Your server found on this Mac. Presence only: no secret is read to draw the screen.
struct CloudSetupFacts: Equatable, Sendable {
    var hostAddress: String?
    var invalidHostFile: String?
    var publicKey: String?
    var sshKey = BoxSSHKey.State.missing
    var hasClaudeToken = false
    var usesClaudeToken = CloudSettings.usesClaudeToken
    /// The user agreed that cloud agents may use this Mac's Codex sign-in (CloudSignIns).
    var sharesCodex = false
    var hasGitHubCLI = false
    var hasHost: Bool { hostAddress != nil }
    var isReady: Bool { hasHost && sshKey == .ready && publicKey != nil }

    /// Copy only the algorithm and public key, never arbitrary contents of a .pub file.
    static func publicKey(for key: BoxSSHKey) -> String? {
        guard let line = key.publicKey, DedicatedHost.validKey(line) else { return nil }
        return BoxText.hostKey(line)
    }

    static func gather(sshKey: BoxSSHKey, directory: URL) -> CloudSetupFacts {
        var facts = CloudSetupFacts()
        facts.hostAddress = DedicatedHost.configured(in: directory)?.address
        let path = directory.appendingPathComponent("host.pub").path
        if !facts.hasHost && FileManager.default.fileExists(atPath: path) {
            facts.invalidHostFile = abbreviateHome(path)
        }
        facts.sshKey = sshKey.state
        facts.publicKey = Self.publicKey(for: sshKey)
        facts.hasClaudeToken = Vault.has(Vault.claudeTokenService)
        if case .shared? = SignInGrants()[AgentAccount(id: AgentAccount.defaultID, kind: .codex, name: "Default")] { facts.sharesCodex = true }
        facts.hasGitHubCLI = Vault.githubCLI != nil
        return facts
    }
}

/// One line of the screen: what it is, whether it's there, and what it means either way.
struct CloudSetupRow: Equatable {
    enum Item: CaseIterable { case sshKey, host, claude, codex, agy }
    enum State: Equatable {
        case done
        case missing
        case optional
        case onHost

        var word: String {
            switch self {
            case .done: return "Done"
            case .missing: return "Missing"
            case .optional: return "Not set"
            case .onHost: return "On the VM"
            }
        }
    }

    var item: Item
    var state: State
    var title: String
    var detail: String

    static func row(_ item: Item, _ facts: CloudSetupFacts) -> CloudSetupRow {
        let path = abbreviateHome(CloudTransport.keyPath)
        switch item {
        case .host:
            if let path = facts.invalidHostFile {
                return CloudSetupRow(item: item, state: .missing, title: "Dedicated host",
                                     detail: "Sandtrout can’t read \(path). Verify the pin from a trusted VM console and repair the file before reconnecting.")
            }
            let message = facts.hostAddress.map { "Sandtrout connects to \($0) as user and verifies its saved SSH host key." }
                ?? "From your trusted VM console, copy the address and host public key together. The SSH account must be user with home /home/user."
            return CloudSetupRow(item: item, state: facts.hasHost ? .done : .missing, title: "Dedicated host", detail: message)
        case .sshKey:
            let detail: String
            switch facts.sshKey {
            case .ready where facts.publicKey == nil: detail = "\(path).pub must contain a valid Ed25519 public key. Check the file and reopen Settings."
            case .ready: detail = "Install this Mac’s public key in /home/user/.ssh/authorized_keys on your personal VM."
            case .missing: detail = "Sandtrout will create a key for this Mac at \(path). The private key stays here."
            case .noPublicKey: detail = "Sandtrout can recover the missing public key from \(path)."
            case .noPrivateKey: detail = "Only \(path).pub exists. Move it aside before creating a new key pair."
            }
            let ready = facts.sshKey == .ready && facts.publicKey != nil
            return CloudSetupRow(item: item, state: ready ? .done : .missing, title: "SSH key", detail: detail)
        case .claude where !facts.usesClaudeToken:
            return CloudSetupRow(item: item, state: .onHost, title: "Claude",
                                 detail: "Sign in on your VM from the first cloud maker’s card.")
        case .claude:
            return CloudSetupRow(item: item, state: facts.hasClaudeToken ? .done : .optional, title: "Claude", detail: facts.hasClaudeToken
                ? "Sandtrout stores your token in Keychain and shares it with cloud makers at launch. Code on your VM can use it."
                : "Sign in on your VM or share a Claude subscription token. Code on your VM can use a shared token.")
        case .codex:
            return CloudSetupRow(item: item, state: facts.sharesCodex ? .done : .onHost, title: "Codex", detail: facts.sharesCodex
                ? "Your Mac renews a short-lived token that code on the VM can use. Turn off sharing in Accounts."
                : "Your first cloud Codex asks whether to use this Mac’s sign-in. You can also sign in directly on the VM.")
        case .agy:
            return CloudSetupRow(item: item, state: .onHost, title: "agy",
                                 detail: "Install agy on the VM and sign in from its maker card. Your Mac’s sign-in stays in Keychain.")
        }
    }
}

/// Connecting to a VM checks SSH and pins the host. Opening Settings alone makes no SSH connection.
@MainActor
final class CloudSetup: ObservableObject {
    /// Outlives the window, so a sign-in begun in a pane can be finished after closing Settings.
    static let shared = CloudSetup()

    /// What happened with the last thing the user did on a row.
    enum Notice: Equatable {
        case working(String)
        case good(String)
        case failed(String)

        var text: String {
            switch self {
            case .working(let text), .good(let text), .failed(let text): return text
            }
        }
    }

    /// Nil until the first look.
    @Published private(set) var facts: CloudSetupFacts?
    @Published private(set) var notices: [CloudSetupRow.Item: Notice] = [:]
    /// Cloud projects that the VM can't read without this Mac's GitHub sign-in. GitHub is
    /// asked again after ten minutes, or for other projects: the screen refreshes much more often.
    @Published private(set) var privateProjects: [String] = []
    private var lookedAt: (projects: Set<String>, at: Date)?
    /// The pane with `claude setup-token` was opened from here.
    @Published private(set) var connectingClaude = false

    private let availability: CloudAvailability
    private let sshKey: BoxSSHKey
    private let directory: URL
    private let now: @Sendable () -> Date
    private let findPrivate: @Sendable (Set<String>) -> [String]
    private var looks = 0
    private var isPreview = false

    init(availability: CloudAvailability? = nil, sshKey: BoxSSHKey = BoxSSHKey(), directory: URL = CloudSessions.directory,
         now: @escaping @Sendable () -> Date = { Date() },
         findPrivate: @escaping @Sendable (Set<String>) -> [String] = { TestHost.isActive ? [] : GitHubAccess.privateProjects($0) }) {
        self.findPrivate = findPrivate
        self.availability = availability ?? .shared
        self.sshKey = sshKey
        self.directory = directory
        self.now = now
    }

    /// Shows `facts` and never looks, for pictures of the screen.
    convenience init(preview facts: CloudSetupFacts) {
        self.init(availability: CloudAvailability(lookup: { false }, sshKey: { false }))
        self.facts = facts
        isPreview = true
    }

    func row(_ item: CloudSetupRow.Item) -> CloudSetupRow { .row(item, facts ?? CloudSetupFacts()) }
    func isBusy(_ item: CloudSetupRow.Item) -> Bool { if case .working = notices[item] { return true } else { return false } }

    func refresh() async {
        guard !isPreview else { return }
        looks += 1
        let look = looks
        let sshKey = sshKey, directory = directory
        let found = await Task.detached { CloudSetupFacts.gather(sshKey: sshKey, directory: directory) }.value
        if look == looks, facts != found {
            if !isBusy(.host), facts?.hostAddress != found.hostAddress || facts?.publicKey != found.publicKey {
                notices[.host] = nil
            }
            facts = found
        }
        await availability.refresh()
        await lookAtProjects()
    }

    private func lookAtProjects() async {
        let roots = CloudSettings.cloudRoots
        if let lookedAt, lookedAt.projects == roots, now().timeIntervalSince(lookedAt.at) < 600 { return }
        lookedAt = (roots, now())
        let found = await Task.detached { [findPrivate] in findPrivate(roots) }.value
        if roots == lookedAt?.projects { privateProjects = found }
    }

    // MARK: - Dedicated host

    func registerHost(_ text: String) async -> Bool {
        guard !isBusy(.host), facts?.hasHost == false, facts?.invalidHostFile == nil else { return false }
        guard facts?.publicKey != nil else {
            notices[.host] = .failed("Set up this Mac’s SSH key first.")
            return false
        }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else {
            notices[.host] = .failed("Paste the address and host public key first.")
            return false
        }
        notices[.host] = .working("Verifying SSH access…")
        let saved: Bool
        do {
            _ = try await DedicatedHost.register(line, in: directory, key: sshKey)
            saved = true
        } catch {
            notices[.host] = .failed(Self.words(error, hiding: line))
            saved = false
        }
        await refresh()
        if saved { notices[.host] = .good("SSH verified. Host key saved.") }
        return saved
    }

    func testConnection() async {
        guard !isBusy(.host), facts?.isReady == true else { return }
        notices[.host] = .working("Checking SSH access…")
        let provider = DedicatedProvider(directory: directory, key: sshKey)
        do {
            let target = try await Task.detached { try provider.target() }.value
            try await provider.verify(target)
            notices[.host] = .good("SSH verified. Your VM is ready.")
        } catch {
            notices[.host] = .failed(Self.words(error))
        }
        await refresh()
    }

    // MARK: - SSH key

    func makeSSHKey() async {
        guard !isBusy(.sshKey) else { return }
        notices[.sshKey] = .working("Making the key…")
        let sshKey = sshKey
        do {
            try await Task.detached { try sshKey.make() }.value
            notices[.sshKey] = nil
        } catch {
            notices[.sshKey] = .failed(Self.words(error))
        }
        await refresh()
    }

    // MARK: - Claude

    /// This screen is for the default account; the others have theirs in Accounts.
    private static let claude = AgentAccount(id: AgentAccount.defaultID, kind: .claude, name: "Default")

    func connectClaude(openPane: () -> Void) {
        openPane()
        connectingClaude = true
        notices[.claude] = nil
    }

    func cancelClaude() {
        connectingClaude = false
        notices[.claude] = nil
    }

    func saveClaudeToken(_ text: String) async -> Bool {
        guard !isBusy(.claude) else { return false }
        let token = Self.unwrapped(text)
        guard Vault.isPlainToken(token) else {
            notices[.claude] = .failed("That isn't a token: it has characters a token never has. Copy only the token, all of it. Nothing was saved.")
            return false
        }
        if !token.hasPrefix("sk-ant-oat") {
            notices[.claude] = .failed("Use the subscription token from claude setup-token. Nothing was saved.")
            return false
        }
        notices[.claude] = .working("Saving…")
        guard await store(token, Vault.claudeTokenService, for: .claude) else { return false }
        connectingClaude = false
        await CloudSignIns.shared.share(Self.claude)
        notices[.claude] = .good("Saved. Claude uses it the next time a cloud maker starts; only then does it show whether it works. You can close the pane that shows it.")
        await refresh()
        return true
    }

    /// A long token that a narrow pane broke over several lines, in one piece again: only when
    /// every part but the last is equally long, as a wrapped line is. Anything else stays as it
    /// was pasted, and is refused.
    nonisolated static func unwrapped(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count > 1, let width = parts.first?.count, width >= 20, let last = parts.last, last.count <= width,
              parts.dropLast().allSatisfy({ $0.count == width }) else { return text }
        return parts.joined()
    }

    // MARK: - Keychain

    func remove(_ item: CloudSetupRow.Item) async {
        guard item == .claude, !isBusy(item) else { return }
        let service = Vault.claudeTokenService
        notices[item] = .working("Removing…")
        do {
            try await Task.detached { try Vault.remove(service) }.value
            await CloudSignIns.shared.tokenRemoved(Self.claude)
            notices[item] = nil
        } catch {
            notices[item] = .failed(Self.words(error))
        }
        await refresh()
    }

    private func store(_ value: String, _ service: String, for item: CloudSetupRow.Item) async -> Bool {
        do {
            try await Task.detached { try Vault.save(value, service: service) }.value
            return true
        } catch {
            notices[item] = .failed(Self.words(error, hiding: value))
            await refresh()
            return false
        }
    }

    /// An error in words, without the secret should an answer repeat it.
    private static func words(_ error: Error, hiding secret: String? = nil) -> String {
        let text = BoxText.printable("\(error)")
        return secret.map { text.replacingOccurrences(of: $0, with: "…") } ?? text
    }
}
