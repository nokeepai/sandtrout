import Foundation

/// Checks the session a caller was traced to against the terminal it really runs in.
///
/// `ProcessInspector` learns a terminal's session from the first process in it whose environment
/// can be read, since `login` and the shell hide theirs. That process may be a program an agent
/// wrote, which can give itself any session's id. The terminal device can't be chosen like that:
/// Sandtrout opened it, and the kernel says which one a process Sandtrout started is on.
@MainActor
enum CallerTerminal {
    static func confirm(_ caller: CallerIdentity, on tty: dev_t?, in store: SessionStore) -> CallerIdentity {
        var holder: String?
        if let tty, let view = SurfacePtys.view(on: tty) {
            holder = store.sessions.first { $0.surface === view }?.id.uuidString
        }
        guard case .session(let id) = caller else { return unnamed(caller, holder: holder) }
        let claimed = store.session(forEnvironmentID: id)
        var hasTerminal = false
        if let view = claimed?.surface as? TerminalSurfaceView { hasTerminal = SurfacePtys.isKnown(view) }
        return settle(claimed: id, isAgent: claimed?.kind.isAgent ?? false, hasTerminal: hasTerminal, holder: holder)
    }

    /// No environment under its terminal could be read. The terminal is proof enough of whose it is.
    nonisolated static func unnamed(_ caller: CallerIdentity, holder: String?) -> CallerIdentity {
        guard caller == .detachedInside, let holder else { return caller }
        return .session(holder)
    }

    /// `holder`: the session whose terminal the caller is on. Without one, an agent whose own terminal
    /// isn't known either is believed, so a missed terminal doesn't cut it off from its tools. Nobody
    /// is believed to be the user, or an agent that is known to sit elsewhere.
    nonisolated static func settle(claimed: String, isAgent: Bool, hasTerminal: Bool, holder: String?) -> CallerIdentity {
        if let holder { return .session(holder) }
        return isAgent && !hasTerminal ? .session(claimed) : .detachedInside
    }
}
