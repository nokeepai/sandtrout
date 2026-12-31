import Foundation

/// Receipts gathered per sender, so a burst of deliveries is one line, not one turn each.
struct MessageReceipts {
    static let window: TimeInterval = 5
    var pending: [UUID: [String]] = [:]
}

/// Tells an agent what became of a message that was queued instead of delivered. send_message
/// used to answer "queued: …" and the sender, reading that as sent, moved on: 13 messages sat
/// in queues and were never delivered, and the user found out from an agent that never got
/// its instructions.
extension SessionStore {
    /// Records a change in what became of `message`, and tells its sender when that isn't what it
    /// was told at first.
    func messageOutcome(_ message: AgentMessage, to target: TerminalSession, _ outcome: MessageOutcome,
                        via path: String? = nil, notifySender: Bool = true) {
        logMessage(message, to: target, outcome, via: path)
        sentMessages.update(message.id, outcome)
        groupDeliveries.update(message.id, target: target.id, outcome: outcome)
        if outcome == .uncertain || (message.destination != nil && outcome.failure != nil && !target.stillAccepts(message)) {
            target.inspectorMessage.keepForReview(message, outcome: outcome)
        }
        target.inspectorMessage.update(message.id, outcome)
        resultMoved(message, outcome)
        if outcome.isFinal, let id = message.from?.id,
           let child = sessions.first(where: { $0.id == id }), child.delegatedReport.awaitingDelivery == message.id {
            child.delegatedReport.awaitingDelivery = nil
            scheduleHelperSleep(child)
        }
        if outcome.failure != nil || outcome == .uncertain { target.turnLog.forgive(message.id) }
        guard notifySender else { return }
        // A prompt hook adds evidence in the UI after submission, never a second receipt.
        if outcome == .seen || (outcome == .delivered && !message.toldWaiting) { return }
        let waited = Int(Date().timeIntervalSince(message.queuedAt))
        tellSender(of: message, Self.receipt(message, target: target.label, outcome: outcome, waited: waited), about: target)
    }

    /// `message` was typed at `target`'s prompt and Sandtrout didn't press Return.
    /// `tellSender` is false when its send_message is still open and answers with this instead.
    func messageHeld(_ message: AgentMessage, to target: TerminalSession, why: String, tellSender: Bool) {
        logMessage(message, to: target, .queued, via: "held: " + why)
        guard tellSender else { return }
        self.tellSender(of: message, "your message \(message.id) to @\(target.label) is NOT delivered yet (\(why)); "
            + "you'll be told when it is", about: target)
    }

    /// Queues one receipt for the message's sender, by session: a terminal that took its label
    /// over since never hears about it.
    private func tellSender(of message: AgentMessage, _ receipt: String, about target: TerminalSession) {
        guard let id = message.from?.id, let sender = sessions.first(where: { $0.id == id }), sender.id != target.id else { return }
        if sender.isNaib {
            addToNaibDigest(NaibEvent(label: target.label, kind: .messageReceipt(receipt)))
            return
        }
        let first = messageReceipts.pending[id] == nil
        messageReceipts.pending[id, default: []].append(receipt)
        guard first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + MessageReceipts.window) { [weak self] in
            self?.sendReceipts(to: id)
        }
    }

    /// Everything on its way to a terminal that is closing will never arrive.
    func messagesDropped(from session: TerminalSession, reason: String) {
        session.takeQueue().forEach { messageOutcome($0, to: session, .targetGone(reason)) }
        channelEnded(for: session, reason: reason)
    }

    /// The agent quit: what other agents sent it won't arrive, and they hear so at once. What the
    /// user queued stays, for when they restart it.
    func messagesOrphaned(by session: TerminalSession) {
        let reason = "@\(session.label) exited"
        session.takeQueue { $0.from != nil }.forEach { messageOutcome($0, to: session, .targetGone(reason)) }
        channelEnded(for: session, reason: reason)
    }

    func sendReceipts(to sender: UUID) {
        guard let receipts = messageReceipts.pending.removeValue(forKey: sender), !receipts.isEmpty,
              let session = sessions.first(where: { $0.id == sender }) else { return }
        _ = session.deliver("Sandtrout: " + receipts.joined(separator: "; "), from: nil)
    }

    /// One clause per message, phrased so "not delivered" can't be misread.
    static func receipt(_ message: AgentMessage, target: String, outcome: MessageOutcome, waited: Int) -> String {
        let after = waited >= 60 ? " after \(waited / 60) min" : ""
        switch outcome {
        case .delivered, .seen:
            return "your message \(message.id) reached @\(target)\(after)"
        case .uncertain:
            return "delivery of \(message.id) to @\(target) is unknown. Check before resending because it may have arrived. It won't be sent again automatically."
        case .queued, .channelUnconfirmed, .stillWaiting(.working):
            return "your message \(message.id) to @\(target) is still waiting: @\(target) is working. "
                + "It goes in when this turn ends, so don't resend it"
        case .stillWaiting(.blocked(let why)):
            return "your message \(message.id) to @\(target) is NOT delivered yet\(after): \(why). "
                + "It stays queued and goes in once that is settled, so don't resend it"
        case .refused(let why), .expired(let why), .targetGone(let why), .dropped(let why):
            return "your message \(message.id) to @\(target) was NOT delivered (\(why)); resend it if it still matters: \"\(String(message.text.prefix(80)))\""
        }
    }
}
