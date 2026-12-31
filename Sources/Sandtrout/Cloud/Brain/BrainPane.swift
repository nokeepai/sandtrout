import Foundation

/// The terminal of an agent the service owns: ssh to the server, onto the service's own tmux. It only
/// watches. The agent goes on without it, and closing it ends nothing.
enum BrainPane {
    /// The service's tmux server (`tmux_socket` in its settings).
    static let socket = "tako-brain"

    /// What runs in the pane: attached again whenever the link drops, or once the agent is resumed.
    /// Without a terminal there or a server it says so and waits.
    static func command(tmux: String?, provider: DedicatedProvider = DedicatedProvider()) -> String {
        guard let tmux, let host = try? provider.target(), let line = try? provider.sshLine(to: host, remote: attach(tmux)) else {
            return "/bin/sh -c " + shellQuote("echo '[sandtrout] This maker has no terminal on the server.'; exec tail -f /dev/null")
        }
        return "/bin/sh -c " + shellQuote(loop(line))
    }

    static func attach(_ tmux: String) -> String { "exec tmux -L \(socket) attach -t =\(tmux)" }

    /// Once connected and refused by tmux (1), there is no such terminal: the agent has ended. 255 is ssh's own.
    static func loop(_ ssh: String) -> String {
        """
        export TERM=xterm-256color; said=; while :; do \(ssh); code=$?; \
        \(CloudTransport.TerminalReset.command); stty sane 2>/dev/null; \
        if [ $code = 255 ]; then now='[sandtrout] No connection to your server. Trying again.'; \
        else now='[sandtrout] This maker has no terminal open on the server now.'; fi; \
        [ "$now" = "$said" ] || printf '%s\\n' "$now"; said=$now; sleep 3; done
        """
    }
}
