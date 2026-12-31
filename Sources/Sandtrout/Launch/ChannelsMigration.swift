import Foundation

/// Claude channels only load servers from the user's own Claude config, where turning channels on
/// registers the app's MCP server by name. The wrapper asks for the name in use now
/// (`server:sandtrout`), so users who had channels on under an older one are re-registered once, at launch.
enum ChannelsMigration {
    /// The name the server was last registered under.
    static let registeredKey = "channelsServer"

    /// An older app opened after this one registers its own name again and says so; then it is redone.
    static func isDone(_ defaults: UserDefaults, server: String = OurNames.mcpServer) -> Bool {
        let asSandtrout = defaults.bool(forKey: OutsideNames.channelsRegisteredBefore)
        return server == OutsideNames.serverBefore ? asSandtrout : !asSandtrout && defaults.string(forKey: registeredKey) == server
    }

    /// An older app that finds its mark gone registers itself, should the user go back to it.
    static func markDone(_ defaults: UserDefaults, server: String = OurNames.mcpServer) {
        defaults.set(server == OutsideNames.serverBefore, forKey: OutsideNames.channelsRegisteredBefore)
        defaults.set(server, forKey: registeredKey)
    }

    /// Taking the name out first makes a retry after a half-finished run succeed instead of failing
    /// on "already exists". Removals that find nothing fail harmlessly; only the add decides.
    static func command(htPath: String, server: String = OurNames.mcpServer) -> String {
        removals(server: server) + "claude mcp add --scope user \(server) \(shellQuote(htPath)) mcp"
    }

    /// Every name it may be registered under. Always succeeds.
    static func removeCommand(server: String = OurNames.mcpServer) -> String { removals(server: server) + "true" }

    private static func removals(server: String) -> String {
        (OutsideNames.olderServers(than: server).reversed() + [server])
            .map { "claude mcp remove --scope user \($0) >/dev/null 2>&1; " }.joined()
    }

    /// Runs off the main thread through a login shell, as turning channels on does. It is only marked
    /// done on success, so a failure (no `claude` on PATH yet) is retried next launch.
    /// A copy running on its own data ($HT_HOME: a dev build, a soak or smoke run) never touches
    /// Claude's config: it is the whole Mac's, and a soak build once pointed the user's `sandtrout`
    /// server at its throwaway ~/.sandtrout-mem/bin/ht, breaking channels for the real app.
    @MainActor @discardableResult
    static func runIfNeeded(defaults: UserDefaults = .standard,
                            channelsEnabled: Bool = SessionStore.channelsEnabled,
                            isolated: Bool = !(ProcessInfo.processInfo.environment["HT_HOME"] ?? "").isEmpty,
                            htPath: String = AgentIntegration.htPath,
                            server: String = OurNames.mcpServer,
                            run: @escaping @Sendable (String) -> String? = { runProcess("/bin/zsh", ["-lic", $0], timeout: 30) }) async -> Bool {
        guard channelsEnabled, !isolated, !isDone(defaults, server: server) else { return false }
        let command = command(htPath: htPath, server: server)
        let output = await Task.detached(priority: .utility) { run(command) }.value
        guard output != nil else {
            NSLog("sandtrout: couldn't re-register the channels server as %@; will retry next launch", server)
            return false
        }
        markDone(defaults, server: server)
        NSLog("sandtrout: re-registered the channels server as %@ in Claude's user config", server)
        return true
    }
}
