import Foundation

/// An Esc the owner sent to a turn of an agent on the server.
struct TurnStopMark: Equatable {
    /// When that turn began: the next one starts with Esc again.
    let turn: Date?
    /// When it was asked for, and once the service answered, when it did.
    var at: Date
    /// The service pressed it.
    var isDone = false
    /// Ctrl-C followed. Never twice: the second one quits the program.
    var wasForced = false
}

enum TurnStop {
    /// How long before another stop, or a harder one, makes sense. Claude says nothing when Esc ends its
    /// turn: the service sees it only after 10 s of a still screen (STILL_AFTER in watch.py) and its next
    /// look. Until then the turn seems to run, and a key would go to a prompt that rests.
    static let patience: TimeInterval = 20
    static let help = "Sends Esc to the running turn. What waits for it stays."
    static let forceHelp = "Esc didn't stop it. Sends Ctrl-C, once."

    /// Why there is nothing to stop, or nil. In a prompt that rests, Esc opens other things.
    static func refusal(_ agent: BrainAgent) -> String? {
        switch agent.state {
        case .starting: return "It is still starting."
        case .idle: return "No turn is running."
        case .failed: return "It stopped by itself, so no turn is running."
        case .exited: return "It has ended."
        case .unknown: return "Your server doesn't know what it is doing."
        case .needsYou: return ["trust", "sign_in"].contains(agent.reasonKind ?? "") ? "It hasn't begun: it waits for you in its terminal." : nil
        case .working:
            if agent.isCompacting { return "It shortens its conversation. No turn is running." }
            guard let waits = agent.waitsFor else { return nil }
            return "Its turn is over. It waits for \(waits.count == 1 ? "a command or helper" : "\(waits.count) commands or helpers") of its own."
        }
    }

    static func turn(of agent: BrainAgent) -> Date? { agent.turnBeganAt ?? agent.stateSince }

    /// Only for the turn that Esc was sent to, once it had time to work.
    static func mayForce(_ agent: BrainAgent, after mark: TurnStopMark?, now: Date) -> Bool {
        guard let mark, refusal(agent) == nil else { return false }
        return mark.isDone && !mark.wasForced && mark.turn == turn(of: agent) && now.timeIntervalSince(mark.at) >= patience
    }
}

extension SessionStore {
    private func brainRecord(_ session: TerminalSession) -> BrainAgent? {
        session.spec.brain?.agent.flatMap { brain?.session.state.agents[$0] }
    }

    /// Why the turn of this one can't be stopped now, or nil.
    func turnStopRefusal(_ session: TerminalSession, now: Date = Date()) -> String? {
        guard session.kind.isAgent else { return "Only a maker has turns." }
        guard session.isOnBrain else {
            if session.isAsleep { return "It is asleep." }
            if case .needsInput = session.state { return "It waits for you." }
            return session.state == .working ? nil : "No turn is running."
        }
        guard let brain, let record = brainRecord(session) else { return "It never started on your server." }
        guard brain.session.isLive else { return BrainWords.unreachable(brain.status) }
        if let why = TurnStop.refusal(record) { return why }
        guard let mark = brainDesk.stops[record.id], mark.turn == TurnStop.turn(of: record) else { return nil }
        if now.timeIntervalSince(mark.at) < TurnStop.patience { return "It was just asked to stop." }
        return mark.wasForced ? "Ctrl-C was sent already, and a second one would quit it. Look at its terminal." : nil
    }

    func mayForceTurnStop(_ session: TerminalSession, now: Date = Date()) -> Bool {
        guard brain?.session.isLive == true, let record = brainRecord(session) else { return false }
        return TurnStop.mayForce(record, after: brainDesk.stops[record.id], now: now)
    }

    /// Looks again first: a menu can stay open while the turn ends.
    func stopTurn(_ session: TerminalSession, hard: Bool = false) {
        func failed(_ why: String) { report(UserFacingError(headline: "@\(session.label) wasn't stopped.", detail: why)) }
        if hard, !mayForceTurnStop(session) { return failed(turnStopRefusal(session) ?? "Try Stop Turn first.") }
        if !hard, let why = turnStopRefusal(session) { return failed(why) }
        guard let record = brainRecord(session) else {
            if !session.requestTurnStop() { failed("Esc would go to something else on its screen. Look at its terminal.") }
            return
        }
        let before = brainDesk.stops[record.id], mark = TurnStopMark(turn: TurnStop.turn(of: record), at: Date(), wasForced: hard)
        brainDesk.stops[record.id] = mark
        Task { @MainActor [weak self, weak session] in
            guard let self else { return }
            let why = await self.whyNotOnBrain(.interrupt(agent: record.id, hard: hard))
            if self.brainDesk.stops[record.id] == mark {
                if why == nil { self.brainDesk.stops[record.id] = TurnStopMark(turn: mark.turn, at: Date(), isDone: true, wasForced: hard) }
                // After a Ctrl-C that may have arrived, no second one.
                else if !hard { self.brainDesk.stops[record.id] = before }
            }
            if let why { failed(why) } else { session?.record(.note, hard ? "Its turn was stopped (Ctrl-C)" : "Its turn was stopped") }
        }
    }
}
