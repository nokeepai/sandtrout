import Foundation

/// What a project's `.sandtrout.json` runs by itself beside each new agent in a worktree. The file comes
/// with the repository and agents can edit it, so the user allows its commands once per project,
/// and again when they change. Kept in Sandtrout's own settings by repository root, like `ProjectAccounts`.
struct ProjectCommands: Equatable, Sendable {
    let root: String
    let setup: String?
    let dev: String

    /// Nil when the project names no dev server: `setup` runs only before one.
    init?(_ config: ProjectConfig, root: String) {
        guard let dev = config.dev else { return nil }
        self.root = root
        self.setup = config.setup
        self.dev = dev
    }

    func line(port: Int) -> String {
        let command = dev.replacingOccurrences(of: "$PORT", with: String(port))
        return setup.map { "\($0) && \(command)" } ?? command
    }

    // MARK: - The user's yes

    static let key = "allowedProjectCommands"
    /// Tests swap in their own suite.
    nonisolated(unsafe) static var defaults = UserDefaults.standard

    /// Compared whole, so any change to either command is a new question.
    private var parts: [String] { [setup ?? "", dev] }

    /// Repository root → every pair of commands allowed there: branches may differ.
    private static var saved: [String: [[String]]] {
        get { defaults.dictionary(forKey: key) as? [String: [[String]]] ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    var isAllowed: Bool { Self.saved[root]?.contains(parts) == true }

    func allow() {
        guard !isAllowed else { return }
        Self.saved[root, default: []].append(parts)
    }
}

extension SessionStore {
    /// Runs `start` once the user has allowed these commands: at once when they did before. Agents
    /// started together share one question. A no starts nothing, and the next agent asks again.
    func whenAllowed(_ commands: ProjectCommands, start: @escaping @MainActor () -> Void) {
        if commands.isAllowed { return start() }
        let place = abbreviateHome(commands.root)
        let shown = [commands.setup, commands.dev].compactMap { $0 }.joined(separator: "\n")
        askUserForEach("Run this project's commands beside its makers?",
                       "\(place) asks Sandtrout to run this on your Mac beside each new maker in a worktree:\n\n\(shown)\n\n"
                           + "Sandtrout asks again if the commands change.",
                       key: "project|\(commands.root)|\(commands.setup ?? "")|\(commands.dev)", call: nil,
                       declined: "the user didn't allow the project's commands") { refusal in
            guard refusal == nil else { return }
            commands.allow()
            start()
        }
    }
}
