import Foundation

/// When Naib starts a new conversation. Every wake-up reads the whole conversation again, so a
/// long one is what Naib costs; but a clear in the middle of a talk with the user loses its thread.
extension SessionStore {
    /// A conversation this long is replaced before the next digest, whatever the model's window.
    static let naibClearTokens = 120_000
    /// Used only when the CLI doesn't report its window's size.
    static let naibClearPercent: Double = 60
    /// The user has been quiet for this long.
    static let naibQuietBeforeClear: TimeInterval = 10 * 60

    func naibShouldStartOver(_ naib: TerminalSession, now: Date = Date()) -> Bool {
        if let spoke = naibBrain.userWords.last, now.timeIntervalSince(spoke) < Self.naibQuietBeforeClear { return false }
        if let tokens = naib.usage.contextTokens { return tokens >= Self.naibClearTokens }
        return naib.usage.contextPercent ?? 0 >= Self.naibClearPercent
    }

    /// What a cleared Naib starts with: where its memory is, its last exchange with the user, and
    /// the agents still waiting on an answer.
    func naibCarryOver() -> String {
        var text = "Context was cleared: call standup, plan and recall to pick up; open threads are in \(ControlPaths.naibNotes)."
        if let said = naibBrain.userWords.said {
            text += " The user last wrote: \"\(said)\"."
            if let answer = naibBrain.userWords.answer { text += " You answered: \"\(answer)\"." }
        }
        let open = sessions.compactMap { session -> String? in
            guard session.kind.isAgent, !session.isNaib, session.delegation != nil, case .needsInput(let reason) = session.state else { return nil }
            return "@\(session.label): " + Self.clip(waitDescription(session, reason: reason), 200)
        }
        if !open.isEmpty { text += " Still waiting on you or the user: " + open.joined(separator: "; ") + "." }
        return text
    }

    /// The user's turn with Naib ended: its answer is kept for `naibCarryOver`.
    func naibAnsweredUser(_ naib: TerminalSession) {
        guard naib.userPrompt != nil, let reply = naib.lastReply else { return }
        naibBrain.userWords.answered(reply)
    }
}
