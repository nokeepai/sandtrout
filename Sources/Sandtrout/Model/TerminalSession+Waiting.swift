import Foundation

/// Why a queued message hasn't gone in, for its sender and the user. A long turn isn't a failure:
/// it is told once and in other words than something that has to change first.
enum MessageWait: Equatable {
    case working
    case blocked(String)
}

extension TerminalSession {
    /// What keeps `message` out of the prompt right now; nil when nothing does.
    func whyWaiting(_ message: AgentMessage) -> MessageWait? {
        if let gone = whyUnreachable { return .blocked(gone) }
        if case .needsInput(let reason) = state { return .blocked("it is waiting for an answer: \(reason)") }
        if state == .working, !message.steers { return .working }
        if let held = pendingReturn?.held { return .blocked("another message is waiting in its prompt: " + held.reason(label)) }
        if submitInFlight { return nil }
        let look = ScreenLook(surface)
        if dialogOnScreen { return .blocked("a question is open on its screen") }
        if spec.isCloud || state == .starting, !showsAgentPrompt(on: look) {
            return .blocked(state == .starting ? "it is still starting and hasn't shown its prompt" : "its prompt isn't on the screen")
        }
        if holdsUnsentText { return .blocked("its prompt already holds text that wasn't sent") }
        return state == .working ? .working : nil
    }

    private var whyUnreachable: String? {
        if case .exited = state { return "it has exited; restart it" }
        if cloudMove != nil || isMoving { return "it is moving" }
        if isAsleep || isWaking { return "it is waking up" }
        return reachable ? nil : "its server isn't connected"
    }

    /// Someone's unsent words, or words Sandtrout can't tell from them.
    private var holdsUnsentText: Bool { !inputIsEmpty || (spec.isCloud && !remotePromptIsFree) }

    /// Remembers since when something other than its own work keeps messages out.
    func noteBlock(now: Date = Date()) {
        guard let next = queue.first(where: \.steers) ?? queue.first, case .blocked = whyWaiting(next) else {
            blockedSince = nil
            return
        }
        blockedSince = blockedSince ?? now
    }

    /// Tells a sender within about two minutes that its message is still here and why: once that
    /// the agent works, and once that something is in the way.
    func noticeStaleQueued(now: Date = Date()) {
        noteBlock(now: now)
        for message in queue where message.staleNoticed == false || message.blockNoticed != true {
            guard now.timeIntervalSince(message.queuedAt) >= Self.staleQueuedMessage, let why = whyWaiting(message) else { continue }
            if why == .working {
                guard !message.staleNoticed, message.blockNoticed != true else { continue }
            } else {
                guard message.blockNoticed != true, let since = blockedSince,
                      now.timeIntervalSince(since) >= Self.staleQueuedMessage else { continue }
            }
            markNoticed(message.id, why)
            store?.messageOutcome(message, to: self, .stillWaiting(why))
        }
    }
}
