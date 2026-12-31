import Foundation

/// The terminal and conversation where a multi-step input began. An attach loop can
/// survive several SSH connections, so the process id alone cannot identify the pane.
struct TerminalInputTarget: Equatable {
    let session: UUID
    let surface: ObjectIdentifier
    let conversation: String?
    let attachment: Date?
}

/// Text Sandtrout typed into a terminal and hasn't submitted yet.
struct PendingReturn {
    enum Hold: Equatable {
        /// A permission prompt, question or menu is up: Return would answer it.
        case dialog
        /// The user typed into the same prompt: Return would send their words.
        case user
        /// The cloud pane lost its box.
        case detached
        /// The server's screen hasn't shown the text: the link may be dead without saying so.
        case unseen

        func reason(_ label: String) -> String {
            switch self {
            case .dialog: return "a prompt opened in @\(label) as it was typed; it goes in once that is answered"
            case .user: return "the user is typing in @\(label)'s prompt; it goes in with what they send, or after it"
            case .detached: return "@\(label) lost its cloud box as it was typed; it goes in once it's back"
            case .unseen: return "@\(label)'s server hasn't shown the text yet; it goes in once it does"
            }
        }
    }

    enum Submission {
        case submitted
        case waiting(String)
        case uncertain
    }

    let id = UUID()
    /// Nil for Sandtrout's own commands (/rename, /exit): nobody waits to hear about those.
    var message: AgentMessage?
    let text: String
    let countsAsWork: Bool
    /// Typed into a dialog on purpose, as the user's answer to it.
    let answersDialog: Bool
    /// The user's keystroke count when it was typed.
    var userEdits: Int
    let target: TerminalInputTarget?
    var typedAt = Date()
    var held: Hold?
    /// What held it is gone, seen once: Return waits for a second look.
    var cleared = false
    var looks = 0
    /// One reply to the sending tool, even if later state changes again.
    var onReturn: ((Submission) -> Void)?
}

/// The gap between typing a message and pressing Return. The screen can change in it: Return on a
/// dialog that just opened approves it, and Return after the user typed sends their half-written
/// words. So the screen is read again right before Return, and the message is held if either
/// happened.
extension TerminalSession {
    var inputTarget: TerminalInputTarget? {
        guard !isExitedProcess, !isMoving, cloudMove == nil, !isAsleep, !isWaking else { return nil }
        if let store, !store.sessions.contains(where: { $0 === self }) { return nil }
        let stamp = spec.isCloud ? CloudSessions.attachedAt(id) : nil
        guard !spec.isCloud || (stamp != nil && reachable) else { return nil }
        return TerminalInputTarget(session: id, surface: ObjectIdentifier(surface),
                                   conversation: spec.agentSessionId, attachment: stamp)
    }

    /// Lets the paste land before Return, so TUIs don't treat it as part of the paste.
    static let returnDelay: TimeInterval = 0.12
    private static let quickLooks = 40
    /// About two seconds, which a slow link may take to echo a paste.
    private static let looksUntilUnseen = 8
    /// After this long without a sign of it, nobody can say where the text went.
    static let unseenLasts: TimeInterval = 90

    func submitTyped(_ pending: PendingReturn) {
        pendingReturn = pending
        lookBeforeReturn(pending.id, after: Self.returnDelay)
    }

    func whenReturned(_ message: String, _ done: @escaping (PendingReturn.Submission) -> Void) {
        guard let pending = pendingReturn, pending.message?.id == message else { return done(.submitted) }
        if let held = pending.held { return done(.waiting(held.reason(label))) }
        pendingReturn?.onReturn = done
    }

    private func lookBeforeReturn(_ id: UUID, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pendingReturn?.id == id else { return }
            self.returnDue()
        }
    }

    /// Presses Return if the screen still allows it; otherwise holds and looks again.
    func returnDue() {
        guard var pending = pendingReturn else { return }
        // A shell or server takes what is typed as it comes: there is no dialog to protect.
        guard kind.isAgent else { return pressReturn(pending) }
        if case .exited = state { return requeueUnsubmitted() }
        if lostDestination(pending) { return interrupt(pending) }
        if let hold = returnHold(pending) {
            if let message = pending.message, isPhoneRequest(message) { return cancelPhoneHandoff() }
            pending.cleared = false
            // Keys pressed while the dialog is up answer the dialog.
            if hold == .dialog { pending.userEdits = userEdits }
            if hold == .user, !userDraftInProgress, !promptHolds(pending.text) { return lostFromPrompt(pending) }
            return keepHolding(pending, hold)
        }
        if pending.held == nil || pending.held == .unseen {
            return isKnownToArrive(pending) ? pressReturn(pending) : waitUntilShown(pending)
        }
        // The dialog may have taken the text with it, and may not be the last one: look twice.
        guard pending.cleared else {
            pending.cleared = true
            pending.userEdits = userEdits
            pendingReturn = pending
            return lookBeforeReturn(pending.id, after: 0.25)
        }
        promptHolds(pending.text) ? pressReturn(pending) : lostFromPrompt(pending)
    }

    /// Whether the text is where Return would send it. On this Mac typing can't get lost; on a server
    /// a dead link takes it without a word, and a Return after it said "delivered" for nothing.
    private func isKnownToArrive(_ pending: PendingReturn) -> Bool {
        guard spec.isCloud, kind.isAgent, !pending.answersDialog else { return true }
        let screen = surface.readViewport()
        return !PromptScreen.linkIsSilent(screen) && PromptScreen.promptHolds(pending.text, screen: screen, kind: kind)
    }

    /// Never typed again meanwhile: the first text may still come through.
    private func waitUntilShown(_ pending: PendingReturn) {
        if Date().timeIntervalSince(pending.typedAt) > Self.unseenLasts { return interrupt(pending) }
        guard pending.held == nil, pending.looks < Self.looksUntilUnseen else { return keepHolding(pending, .unseen) }
        pendingReturn?.looks += 1
        lookBeforeReturn(pending.id, after: 0.25)
    }

    /// Detaching between paste and Return can leave the text in tmux. A second
    /// paste could duplicate it or send somebody else's input with the command.
    private func lostDestination(_ pending: PendingReturn) -> Bool {
        if let original = pending.target, original != inputTarget { return true }
        guard let message = pending.message else { return false }
        return !stillAccepts(message) || (isPhoneRequest(message) && !phoneTargetMatches)
    }

    private func interrupt(_ pending: PendingReturn) {
        guard pendingReturn?.id == pending.id else { return }
        if let message = pending.message, isPhoneRequest(message) { return cancelPhoneHandoff() }
        noteDraft(true)
        pendingReturn = nil
        if let message = pending.message {
            store?.messageOutcome(message, to: self, .uncertain, notifySender: pending.onReturn == nil)
        }
        pending.onReturn?(.uncertain)
    }

    private func returnHold(_ pending: PendingReturn) -> PendingReturn.Hold? {
        if !reachable { return .detached }
        if !pending.answersDialog, state.needsAttention || dialogOnScreen { return .dialog }
        // The key that answered the dialog was counted after the last look; see `cleared`.
        if pending.held == .dialog, !pending.cleared { return nil }
        return userEdits != pending.userEdits ? .user : nil
    }

    private func keepHolding(_ pending: PendingReturn, _ hold: PendingReturn.Hold) {
        var pending = pending
        let first = pending.held == nil
        pending.held = hold
        pending.looks += 1
        let tell = pending.onReturn
        pending.onReturn = nil
        pendingReturn = pending
        if first {
            let why = hold.reason(label)
            record(.note, "Held a typed message: " + why)
            if let message = pending.message {
                inspectorMessage.update(message.id, .queued)
                store?.groupDeliveries.update(message.id, target: self.id, outcome: .queued)
            }
            if let message = pending.message, message.from != nil {
                // It hears now that the message waits, so it hears again when it lands.
                pendingReturn?.message?.toldWaiting = true
                store?.messageHeld(message, to: self, why: why, tellSender: tell == nil)
            }
            tell?(.waiting(why))
        }
        lookBeforeReturn(pending.id, after: pending.looks < Self.quickLooks ? 0.25 : 2)
    }

    /// Naib or the user answers, in words, the dialog that holds a message back. The message keeps
    /// waiting for the prompt under it.
    func answerOverHeld(_ text: String, target: TerminalInputTarget) {
        let edits = userEdits
        guard let held = pendingReturn?.id else { return }
        surface.sendText(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.returnDelay) { [weak self] in
            guard let self, self.pendingReturn?.id == held, self.inputTarget == target, self.userEdits == edits else { return }
            self.surface.sendReturn()
        }
    }

    func pressReturn(_ pending: PendingReturn) {
        guard pendingReturn?.id == pending.id else { return }
        if lostDestination(pending) { return interrupt(pending) }
        pendingReturn = nil
        guard pending.target != nil || reachable else { return }
        // Recorded first: a crash right after Return must not send it again.
        if let message = pending.message { recordSubmission(message, via: "typed") }
        surface.sendReturn()
        noteDraft(false)
        if pending.countsAsWork, kind.isAgent { apply(.userSubmitted, source: "message") }
        pending.onReturn?(.submitted)
        resumeQueue()
    }

    private func recordSubmission(_ message: AgentMessage, via path: String) {
        phoneCommandSubmitted(message)
        // A steer may join an existing turn without a new UserPromptSubmit event.
        // Another agent's words cannot inherit Naib's authorization from that turn.
        if isNaib, message.from != nil || !isUsersOwnPrompt(message.text) {
            othersMessageJoins(from: message.sender, message.text)
            userPrompt = nil
        }
        store?.messageOutcome(message, to: self, .delivered, via: path)
        if message.from != nil || inspectorMessage.receipt?.id == message.id || store?.groupDeliveries.tracks(message.id) == true {
            recentlySubmitted = recentlySubmitted.suffix(9) + [message]
        }
    }

    /// The text is no longer in the prompt and was never submitted.
    private func lostFromPrompt(_ pending: PendingReturn) {
        putBack(pending, why: "it was cleared from @\(label)'s prompt before it went in; it is typed again once the prompt is free")
        resumeQueue()
    }

    /// The message goes back to the queue, a command of Sandtrout's own is dropped. A sender still
    /// waiting to hear is told why, and so hears again when it lands.
    private func putBack(_ pending: PendingReturn, why: String) {
        if let message = pending.message, isPhoneRequest(message) { return cancelPhoneHandoff() }
        if pending.target?.attachment != nil || lostDestination(pending) { return interrupt(pending) }
        pendingReturn = nil
        if var message = pending.message {
            if pending.onReturn != nil, message.from != nil { message.toldWaiting = true }
            inspectorMessage.update(message.id, .queued)
            store?.groupDeliveries.update(message.id, target: self.id, outcome: .queued)
            requeueFront(message)
        }
        pending.onReturn?(.waiting(why))
    }

    /// The user pressed Return themselves with the typed message in the prompt: it went with it.
    func userSubmittedPending() {
        guard let pending = pendingReturn, pending.held != .dialog, !state.needsAttention, !dialogOnScreen else { return }
        if lostDestination(pending) || !isKnownToArrive(pending) { return interrupt(pending) }
        pendingReturn = nil
        if let message = pending.message { recordSubmission(message, via: "sent by the user") }
        pending.onReturn?(.submitted)
    }

    /// The process the text was typed into is gone, and the text with it.
    func requeueUnsubmitted() {
        guard let pending = pendingReturn else { return }
        putBack(pending, why: "@\(label) stopped before it went in")
    }

    /// Gives up on a command of Sandtrout's own without pressing Return.
    func abandonReturn() {
        guard let pending = pendingReturn, pending.message == nil else { return }
        pendingReturn = nil
        // Still in the prompt, it holds messages back as a draft of the user's would, instead of
        // going out in front of the next one.
        if promptHolds(pending.text) { noteDraft(true) }
    }

    /// The input box still holds the text Sandtrout typed: its start, or the CLI's stand-in for a long
    /// paste ("[Pasted text #1 +20 lines]").
    private func promptHolds(_ text: String) -> Bool {
        PromptScreen.promptHolds(text, screen: surface.readViewport(), kind: kind)
    }
}

extension PromptScreen {
    /// The CLI's prompt starts with `text`, or shows a paste in its place. Spaces don't count, since
    /// the CLI wraps and indents; of a long text the box may show only the end.
    static func promptHolds(_ text: String, screen: String, kind: SessionKind) -> Bool {
        let marker = kind.adapter?.promptMarker ?? "❯"
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let index = promptStart(lines, marker: marker, kind: kind) else { return false }
        // Claude draws "!command" with the "!" in the marker's place.
        let isShell = !lines[index].hasPrefix(marker)
        let prompt = String(lines[index].dropFirst(isShell ? 1 : marker.count))
        let text = isShell && text.hasPrefix("!") ? String(text.dropFirst()) : text
        if prompt.contains("[Pasted ") { return true }
        let shown = bare(prompt + lines[(index + 1)...].joined()), typed = bare(text)
        let start = typed.prefix(24)
        if !start.isEmpty, shown.hasPrefix(start) { return true }
        return typed.count > 200 && shown.contains(typed.suffix(24))
    }

    /// Where the prompt begins: under the last rule in Claude's box, since the text may have lines
    /// that look like a prompt themselves; else the last line with the marker.
    private static func promptStart(_ lines: [String], marker: String, kind: SessionKind) -> Int? {
        let last = lines.lastIndex { $0.hasPrefix(marker) }
        guard kind == .claude else { return last }
        let boxed = lines.indices.last { index in
            index > 0 && lines[index - 1].hasPrefix("───") && (lines[index].hasPrefix(marker) || lines[index].hasPrefix("!"))
        }
        guard let boxed else { return last }
        guard let last, last > boxed else { return boxed }
        return lines[boxed...last].contains { $0.hasPrefix("───") } ? last : boxed
    }

    /// mosh draws what is typed before the server has it, and says so in a bar on top.
    static func linkIsSilent(_ screen: String) -> Bool { screen.contains("mosh: Last contact") }

    private static func bare(_ text: String) -> String { text.filter { !$0.isWhitespace } }
}
