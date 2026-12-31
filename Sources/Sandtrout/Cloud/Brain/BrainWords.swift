import Foundation

/// What the owner reads about the server service. Whatever the server wrote goes through the
/// printable filter here, and nowhere else is it put on screen.
enum BrainWords {
    static func clean(_ text: String) -> String { BoxText.printable(text) }

    static let title = "Server service"
    static let about = "Sandtrout's service on your server starts new makers and looks after their messages, rings and requests, also while this Mac sleeps. "
        + "Turned off, new makers start on the server the old way, and those of the service go on there without showing here. "
        + "Makers that already run the old way stay as they are."
    static let naibTitle = "Naib on the server"
    static let naibNotReady = "Naib stays on this Mac: the service on your server can't run it yet."
    static let naibReady = "On your server, Naib goes on while this Mac sleeps or Sandtrout is closed. You see what would move before anything does."
    static let naibAway = "Naib runs on your server. Turning this off brings it back to this Mac, with its memory and plan."
    static let naibMoving = "Naib is on its way."

    /// Longer text of an agent, with its lines.
    static func paragraphs(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { clean(String($0)) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func age(_ date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "less than a minute" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min" }
        if seconds < 48 * 3600 { return "\(Int(seconds / 3600)) h" }
        return "\(Int(seconds / 86_400)) days"
    }

    static func ago(_ date: Date?, now: Date) -> String? { age(date, now: now).map { $0 + " ago" } }

    // MARK: - The connection

    /// What to do on the server: Sandtrout can't do either from here.
    private static let install = "Run server/install.sh from Sandtrout's code there, then: systemctl --user enable --now trout-server"
    private static let start = "Start it there with: systemctl --user enable --now trout-server"

    static func status(_ status: BrainStatus, now: Date) -> String {
        switch status {
        case .off: return "Off."
        case .noServer: return "Connect to your server first, under Connect over SSH."
        case .connecting: return "Connecting…"
        case .notInstalled: return "The service isn't installed on your server. \(install)"
        case .notRunning: return "The service is installed on your server but isn't running. \(start)"
        case .connected(let version): return "Connected" + (version.map { ", version " + clean($0) } ?? "") + "."
        case .lost(let why, let heard):
            let last = ago(heard, now: now).map { "Last heard " + $0 + "." } ?? "Not heard since Sandtrout opened."
            let reason = clean(why).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return "Connection lost: \(reason). \(last) Trying again."
        case .refused(let why, _): return clean(why)
        }
    }

    /// Why nothing can be asked of it now, as the reason on a card.
    static func unreachable(_ status: BrainStatus) -> String {
        switch status {
        case .off: return "Sandtrout's service on your server is turned off in Settings › Your server."
        case .noServer: return "No server is set up. Connect one in Settings › Your server."
        case .connecting, .connected: return "Your server isn't connected yet. Try again in a moment."
        case .notInstalled: return "Sandtrout's service isn't installed on your server. \(install)"
        case .notRunning: return "Sandtrout's service on your server isn't running. \(start)"
        case .lost(let why, _): return "Your server can't be reached: " + clean(why).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) + "."
        case .refused(let why, _): return clean(why)
        }
    }

    static func wrongProtocol(server: Int?) -> String {
        let theirs = server.map { "version \($0)" } ?? "another version"
        return "The service speaks \(theirs) of the protocol and this Sandtrout speaks version \(BrainSession.protocolVersion). Update the older one."
    }

    static func refused(_ refusal: BrainRefusal) -> String {
        refusal.code == "unauthorized" ? "The server no longer accepts this Mac's sign-in to the service."
            : "The service refused the connection: \(clean(refusal.message))"
    }

    static let nameTaken = "The service already has a window named \(BrainInstall.window), and this Mac doesn't have its token. "
        + "If no other Mac uses it, run “trout-server client remove \(BrainInstall.window)” on the server and try again."

    // MARK: - Records

    static func agent(_ agent: BrainAgent, now: Date) -> String {
        let state: String
        switch agent.state {
        case .starting: state = "starting"
        case .idle: state = "idle"
        case .working: state = agent.isQuiet ? "says it works, but is quiet" : "working"
        case .needsYou: state = "needs you"
        case .failed: state = "failed"
        case .exited: state = "ended"
        case .unknown: state = "state unknown"
        }
        let since = age(agent.stateSince, now: now).map { " for " + $0 } ?? ""
        let heard = ago(agent.lastHeard, now: now).map { "heard " + $0 } ?? "not heard yet"
        return "\(clean(agent.kind)) · \(state)\(since) · \(heard)"
    }

    static func group(_ group: BrainGroup, agents: [String: BrainAgent], news: String?) -> String {
        // Naib leads from outside: a member for the service, and no maker of the ring for the owner.
        let count = group.members.filter { agents[$0]?.isOrganizer != true }.count
        var parts = ["\(count) maker\(count == 1 ? "" : "s")"]
        if let lead = group.lead {
            parts.append("led by " + (agents[lead].map { "@" + clean($0.label) } ?? "a maker this list doesn't have"))
        } else {
            let why = news == "lead_exited" ? "Its lead ended" : news == "lead_removed" ? "Its lead was removed" : nil
            parts.append((why.map { $0 + ": no lead" } ?? "no lead") + " until you name one")
        }
        if group.isPaused { parts.append("paused" + (group.pausedReason.map { ": " + clean($0) } ?? "")) }
        return parts.joined(separator: " · ")
    }

    static func message(_ message: BrainMessage) -> String {
        let state: String
        switch message.state {
        case .queued: state = "waiting"
        case .sending: state = "being typed"
        case .uncertain: state = "may not have arrived, look before you send it again"
        case .delivered: state = "delivered"
        case .read: state = "read"
        case .cancelled: state = "taken back"
        case .refused: state = "refused"
        case .unknown: state = "state unknown"
        }
        return state + (message.reason.map { ": " + clean($0) } ?? "")
    }

    static func settled(_ approval: BrainApproval) -> String {
        let how: String
        switch approval.state {
        case .allowed: how = "allowed"
        case .denied: how = "denied"
        case .expired: return "That request expired before your answer. The maker now asks in its own terminal."
        case .withdrawn: return "The maker no longer waits for that answer."
        case .pending, .unknown: return "That request was answered already."
        }
        return "Already \(how)" + (approval.answeredBy.map { " by " + clean($0) } ?? "") + ". Your answer changed nothing."
    }

    /// What the owner said yes to and didn't get. Nil while it runs, and when it worked.
    static func trouble(_ approval: BrainApproval) -> String? {
        let what = clean(approval.summary), why = approval.action?.outcomeText.map { " " + clean($0) } ?? ""
        switch (approval.state, approval.action?.outcome) {
        case (.withdrawn, _): return "You said yes, but it had changed meanwhile, so nothing was done: \(what)"
        case (.allowed, "failed"): return "You said yes, but it didn't work: \(what)\(why)"
        case (.allowed, "uncertain"): return "Not sure this worked: \(what)\(why)"
        default: return nil
        }
    }

    // MARK: - The whole request

    /// A field of an action, as a label.
    static func term(_ path: [String]) -> String {
        switch path.joined(separator: ".") {
        case "name": return "Name"
        case "brief": return "What it should do"
        case "when.at": return "Time of day"
        case "when.every_minutes": return "Every so many minutes"
        case "stop_after": return "Stop after (minutes)"
        case "value": return "New value"
        case "model": return "Model"
        case "effort": return "Effort"
        default: return path.joined(separator: " ").replacingOccurrences(of: "_", with: " ")
        }
    }

    /// Every line of it. A line break stays one, so that a second command can't hide behind the
    /// first; other invisible characters go, and `hidden` counts them.
    static func detail(_ json: BrainJSON) -> (lines: [String], hidden: Int) {
        var lines: [String] = [], hidden = 0
        func add(_ text: String, _ indent: Int) {
            lines.append(String(repeating: "  ", count: indent) + clean(text))
            hidden += text.unicodeScalars.count - clean(text).unicodeScalars.count
        }
        func write(_ json: BrainJSON, name: String, indent: Int) {
            switch json {
            case .object(let fields) where !fields.isEmpty:
                add(name + ":", indent)
                for key in fields.keys.sorted() { write(fields[key] ?? .null, name: key, indent: indent + 1) }
            case .array(let values) where !values.isEmpty:
                add(name + ":", indent)
                for (index, value) in values.enumerated() { write(value, name: String(index + 1), indent: indent + 1) }
            case .string(let text):
                let parts = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
                guard parts.count > 1 else { return add("\(name): \(text)", indent) }
                add(name + ":", indent)
                for part in parts { add(part, indent + 1) }
            case .object, .array: add(name + ": empty", indent)
            case .null: add(name + ": not given", indent)
            case .bool(let value): add("\(name): \(value ? "yes" : "no")", indent)
            case .int(let value): add("\(name): \(value)", indent)
            case .double(let value): add("\(name): \(value)", indent)
            }
        }
        if case .object(let fields) = json {
            for key in fields.keys.sorted() { write(fields[key] ?? .null, name: key, indent: 0) }
        } else {
            write(json, name: "rule", indent: 0)
        }
        return (lines, hidden)
    }
}
