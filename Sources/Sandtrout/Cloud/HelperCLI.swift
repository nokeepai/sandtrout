import Foundation

/// Whether the owner's server can run a helper of another kind than the agent that asks: its CLI is
/// there, and the account it would use is signed in. Asked before the owner is, so nobody says yes
/// to a helper that then sits at a sign-in.
struct HelperCLI: Equatable, Sendable {
    enum SignIn: String, Sendable {
        case ready, missing
        /// agy keeps its sign-in where no file tells; its card shows the question if it has one.
        case unknown
    }

    var isInstalled: Bool
    var signIn: SignIn

    /// Why no helper of `kind` can start, or nil when one can.
    func refusal(_ kind: SessionKind) -> String? {
        if !isInstalled { return "\(kind.displayName) isn't installed on the user's server. Start a helper of your own kind, or tell the user" }
        guard signIn == .missing else { return nil }
        return "\(kind.displayName) isn't signed in on the user's server, so its helper couldn't work. The user can sign it in under "
            + "Settings › Accounts; until then start a helper of your own kind"
    }

    /// Looks at files only: `codex login status` answers for another account than the helper's.
    /// Nil when the account's name could mean something to the shell.
    static func script(_ kind: SessionKind, account: String) -> String? {
        guard CloudTransport.isSafePathPart(account) else { return nil }
        let home = BoxSignIn(kind: kind, account: account, way: .box)
        let file: String?
        switch kind {
        case .codex: file = (home.codexHome ?? ".codex") + "/auth.json"
        case .claude: file = (home.claudeHome ?? ".claude") + "/.credentials.json"
        default: file = nil
        }
        let look = file.map { "[ -s \"$HOME/\($0)\" ] && echo 'signin ready' || echo 'signin missing'" } ?? "echo 'signin unknown'"
        return """
        PATH="$HOME/.local/bin:$HOME/.local/node/bin:/usr/local/bin:$PATH"
        # Sandtrout's own wrappers are there for every kind, installed or not.
        PATH=$(printf '%s' "$PATH" | tr ':' '\\n' | grep -v '/[.]tako/bin/*$' | tr '\\n' ':')
        command -v \(kind.rawValue) >/dev/null 2>&1 && echo 'cli yes' || echo 'cli no'
        \(look)
        """
    }

    static func parse(_ output: String) -> HelperCLI? {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains("cli yes") || lines.contains("cli no") else { return nil }
        let signIn = lines.lazy.compactMap { $0.hasPrefix("signin ") ? SignIn(rawValue: String($0.dropFirst(7))) : nil }.first
        return HelperCLI(isInstalled: lines.contains("cli yes"), signIn: signIn ?? .unknown)
    }
}

extension CloudSessions {
    /// Nil when the server can't be asked now.
    func helperCLI(_ kind: SessionKind, account: AgentAccount, near parent: UUID) async -> HelperCLI? {
        guard let (link, _) = openLink(of: parent), let script = HelperCLI.script(kind, account: account.id),
              let output = await link.ask(script, within: 10), var found = HelperCLI.parse(output) else { return nil }
        // Sent from the Mac with each start, so no file on the server says so.
        if case .shared? = CloudSignIns.shared.grants[account], kind == .codex || CloudSignIns.shared.claudeTokens.contains(account.key) { found.signIn = .ready }
        return found
    }
}
