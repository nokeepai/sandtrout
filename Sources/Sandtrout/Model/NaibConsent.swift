import Foundation

/// When the user last spoke to Naib, and when Naib learned of each thing that needs their yes.
///
/// `user_approved` used to be taken at its word, so a yes the user never gave (guessed, read in
/// an agent's message, or left over from another request) approved a push all the same. Sandtrout
/// can't read a "yes" out of prose, but it knows the order things happened in: a yes to a
/// request can only come after Naib heard of that request. Anything else is refused, with the
/// question to put to the user.
///
/// In memory only. After a restart of Sandtrout nothing counts as said, so Naib asks again.
struct NaibConsent {
    /// When the user last wrote to Naib, never later than the moment they really typed it.
    private(set) var userSpokeAt: Date?
    private var told: [String: Date] = [:]
    /// Since when Naib has gone from turn to turn without a rest. A prompt that arrives the moment a
    /// turn ends was typed while Naib was busy, perhaps before it had heard of the request: in that
    /// turn, or, behind another queued prompt, in one before it.
    private var busySince: Date?
    private var turnEndedAt: Date?

    /// A prompt arriving this soon after a turn ended was waiting in the CLI's queue.
    static let queuedPromptGap: TimeInterval = 2
    static let toldCap = 200

    /// Naib learned of `key`. The first time stands: a reminder doesn't undo a yes already given.
    mutating func tell(_ key: String, at now: Date = Date()) {
        guard told[key] == nil else { return }
        told[key] = now
        if told.count > Self.toldCap, let oldest = told.min(by: { $0.value < $1.value })?.key { told[oldest] = nil }
    }

    /// When the user spoke, if that was after Naib learned of `key`.
    func userAnswered(_ key: String) -> Date? {
        guard let told = told[key], let spoke = userSpokeAt, spoke > told else { return nil }
        return spoke
    }

    /// The request is over (answered or withdrawn): the same one asked again needs a new yes.
    /// `except`: the ones still open.
    mutating func forget(prefix: String, except open: Set<String> = []) {
        told = told.filter { !$0.key.hasPrefix(prefix) || open.contains($0.key) }
    }

    /// The user pressed Return on text they typed in Naib's own terminal.
    mutating func userTyped(at now: Date = Date()) { spoke(at: now) }

    /// Naib's CLI started a turn. `byUser`: with the user's own words.
    mutating func turnStarted(byUser: Bool, at now: Date = Date()) {
        // A rest means the queue was empty: whatever starts this turn was sent just now.
        let rested = turnEndedAt.map { now.timeIntervalSince($0) >= Self.queuedPromptGap } ?? (busySince == nil)
        let earliest = rested ? now : busySince ?? .distantPast
        // Nobody recorded when a queued prompt was typed: count it from the earliest it could have been.
        if byUser { spoke(at: earliest) }
        busySince = earliest
        turnEndedAt = nil
    }

    mutating func turnEnded(at now: Date = Date()) { turnEndedAt = now }

    private mutating func spoke(at date: Date) { userSpokeAt = max(userSpokeAt ?? date, date) }
}

/// One thing that needs the user's yes, and how Naib gets it.
struct NaibAsk {
    /// The exact request: the same key means the same yes.
    let key: String
    /// Other names Sandtrout may know the same request by later (its short text, once a held hook is let go).
    var aliases: [String] = []
    /// More keys the same yes must cover, for a question with several parts.
    var alsoNeeds: [String] = []
    /// What it is, for the log: "a git push (git push origin main)".
    let what: String
    /// Put to the user as it stands.
    let question: String
    /// The call to make once they say yes: "answer_prompt again with user_approved true, otherwise deny".
    let then: String
}

extension SessionStore {
    /// Commands Sandtrout types into Naib itself; the CLI reports them as prompts.
    static let sandtroutSlashCommands: Set<String> = ["/clear", "/new", "/rename", "/remote-control"]

    /// Naib's CLI reported a prompt. Remote Control prompts from the user's phone arrive here as
    /// plain prompts, like typed ones; agents' and Sandtrout's own messages are told apart by their framing.
    func naibTurnStarted(prompt: String?, now: Date = Date()) {
        let command = prompt?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let byUser = prompt.map(isUsersOwnPrompt) ?? false
        let spoke = byUser && !Self.sandtroutSlashCommands.contains(command)
        naibConsent.turnStarted(byUser: spoke, at: now)
        if spoke { naibBrain.userWords.spoke(prompt, at: now) }
    }

    /// Nil when the user said yes to exactly this; otherwise what Naib must do to get it. Being
    /// refused is also how Naib learns of a request, so the user's next words count.
    func consentRefusal(_ ask: NaibAsk, userApproved: Bool, session: TerminalSession? = nil, now: Date = Date()) -> DelegationError? {
        let needed = [ask.key] + ask.alsoNeeds
        let answers = needed.compactMap(naibConsent.userAnswered)
        if userApproved, answers.count == needed.count, let said = answers.min() {
            let time = said.formatted(date: .omitted, time: .shortened)
            session?.record(.note, "You said yes to Naib at \(time): \(ask.what)")
            EventLog.record("consent", session: session?.label, "approved: \(ask.what)",
                            fields: ["user_said_at": HookLog.stamp(said), "outcome": "accepted"])
            return nil
        }
        naibSaw(needed + ask.aliases, now: now)
        if userApproved {
            EventLog.record("consent", session: session?.label, "no yes from the user: \(ask.what)",
                            fields: ["user_said_at": naibConsent.userSpokeAt.map(HookLog.stamp) ?? "-", "outcome": "refused"])
        }
        let early = userApproved ? "that yes doesn't count yet: the user hasn't written to you since you learned of this. " : ""
        return DelegationError(early + "Ask the user: \"\(ask.question)\" Then end your turn, so their answer reaches you. "
            + "If they say yes, call \(ask.then)")
    }

    // MARK: - What needs a yes

    /// The permission request `session` is waiting on. Keyed on its full text, so a yes to one
    /// command never covers another.
    func requestAsk(_ session: TerminalSession, why: String, then: String) -> NaibAsk {
        let approval = approvals[session.id]
        let summary = approval?.summary ?? session.pendingRequest ?? session.state.detail ?? ""
        let whole = session.pendingDetail?.forNaib.text ?? summary
        let keys = requestKeys(session)
        return NaibAsk(key: keys.first ?? "\(session.id)|request|", aliases: Array(keys.dropFirst()), what: "\(why) (\(summary))",
                       question: "@\(session.label) wants to do \(why): \(whole). Allow it?", then: then)
    }

    /// A request part of which can't be shown to Naib. Harmless as far as anyone can see, so the
    /// user is told what is missing before they say yes.
    func partialAsk(_ session: TerminalSession, why: String, shown: String) -> NaibAsk {
        let ask = requestAsk(session, why: why, then: answerAgain(session))
        return NaibAsk(key: ask.key, aliases: ask.aliases, what: ask.what,
                       question: "Part of what @\(session.label) asks isn't shown here (\(why)): \(shown). Allow it anyway?", then: ask.then)
    }

    func answerAgain(_ session: TerminalSession) -> String {
        "answer_prompt again with \(requestID(session).map { "request \"\($0)\" and " } ?? "")user_approved true, otherwise deny"
    }

    /// The user wrote to Naib after it learned of the request `session` waits on.
    func userSaidYes(to session: TerminalSession) -> Bool {
        requestKeys(session).first.flatMap(naibConsent.userAnswered) != nil
    }

    /// Every text Sandtrout may know this wait's request by, the fullest first: all of the call (for
    /// an edit, what it writes and not just where), then the hook's, else the screen's.
    private func requestKeys(_ session: TerminalSession) -> [String] {
        [session.pendingDetail?.text, approvals[session.id]?.request, session.pendingRequest, session.state.detail].compactMap { $0 }
            .map { "\(session.id)|request|\($0)" }
    }

    static func trustAsk(folder: String, for who: String, then: String) -> NaibAsk {
        let place = abbreviateHome(folder)
        return NaibAsk(key: trustKey(folder), what: "trusting \(place)",
                       question: "Trust \(place) for \(who)? It could then read, edit and run files there.", then: then)
    }

    /// What a yes to `session`'s current wait would be recorded under; empty when it isn't waiting.
    func consentKeys(_ session: TerminalSession) -> [String] {
        guard case .needsInput(let reason) = session.state else { return [] }
        return reason == TerminalSession.trustReason ? [Self.trustKey(session.spec.workPath)] : requestKeys(session)
    }

    /// Naib was shown these requests (a digest, a screen it read, standup).
    func naibSaw(_ keys: [String], now: Date = Date()) {
        keys.forEach { naibConsent.tell($0, at: now) }
    }

    static func trustKey(_ folder: String) -> String { "trust|" + FolderTrust.standardized(folder) }

    /// A wait that ended takes its yes with it.
    func forgetConsent(_ session: TerminalSession, from previous: AgentState) {
        guard previous.needsAttention, !session.state.needsAttention else { return }
        endConsent(session)
    }

    func endConsent(_ session: TerminalSession) {
        naibConsent.forget(prefix: "\(session.id)|request|")
        naibConsent.forget(prefix: "\(session.id)|always|")
    }
}
