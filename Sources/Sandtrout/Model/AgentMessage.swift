import Foundation

/// Who sent a message. The id is what receipts and results follow: a label can be reused by
/// another terminal while the message is still on its way.
struct MessageSender: Codable, Equatable {
    /// Nil only when no open terminal answers to the label.
    let id: UUID?
    let label: String
}

/// One message to a terminal, from the moment Sandtrout accepts it until its outcome: the same record
/// whether it waits in the queue, goes through Claude's channel or is typed.
struct AgentMessage: Codable, Equatable, Identifiable {
    /// Short, e.g. "m12": what the sender was told. Never reused, also not after a restart.
    let id: String
    let text: String
    /// Nil for the user, Sandtrout itself or a digest.
    let from: MessageSender?
    let queuedAt: Date
    /// Its sender has been told it is still waiting, so that is said once, not every poll.
    var staleNoticed = false
    /// It was also told what is in the way, not only that the agent works. Nil in old queues.
    var blockNoticed: Bool?
    /// Its sender was told it isn't delivered yet, so it hears when it is.
    var toldWaiting = false
    /// An immediate send waiting for a safe prompt can land during work. An explicit
    /// "After turn" message must still wait, even if it precedes this one in the queue.
    var steers = false

    /// Captured at send time so a lost acknowledgment still has the same policy
    /// after a reconnect or after Phone Mode is turned off. Old queues have no pin.
    struct Destination: Codable, Equatable {
        let terminal: UUID
        let conversation: String?
    }
    var destination: Destination?

    /// A newly launched agent gets its conversation id in its first hook.
    mutating func bindIfStarting(_ terminal: UUID, conversation: String) {
        guard destination?.terminal == terminal, destination?.conversation == nil else { return }
        destination = Destination(terminal: terminal, conversation: conversation)
    }

    /// Keep a paste-only request paste-only if it must wait for a reconnect.
    var insertOnly: Bool?

    var sender: String? { from?.label }

    /// How many ids were given out; saved with the queue so a restart doesn't repeat them.
    @MainActor static var issued = 0

    @MainActor init(text: String, from: MessageSender?, queuedAt: Date = Date()) {
        Self.issued += 1
        id = "m\(Self.issued)"
        self.text = text
        self.from = from
        self.queuedAt = queuedAt
    }
}

/// What became of a message. Each has one record, which ends in exactly one final outcome.
enum MessageOutcome: Equatable {
    /// Waiting in the target's queue for it to be free.
    case queued
    /// Handed to the target's channel, or typed and not submitted yet: not known to have arrived.
    case channelUnconfirmed
    /// A paste or handoff may have arrived before the connection changed. Never retry on its own.
    case uncertain
    /// Still queued after a while, and why.
    case stillWaiting(MessageWait)
    /// Submitted at the target's prompt, or confirmed by its channel.
    case delivered
    /// The target's own prompt hook reported it: the agent has read it.
    case seen
    /// Never accepted: the sender still has it.
    case refused(String)
    /// Waited too long to still be worth delivering.
    case expired(String)
    /// The target exited or closed before it arrived.
    case targetGone(String)
    /// Taken out of the queue.
    case dropped(String)

    var title: String {
        switch self {
        case .queued: return "queued"
        case .channelUnconfirmed: return "unconfirmed"
        case .uncertain: return "delivery unknown"
        case .stillWaiting: return "still waiting"
        case .delivered: return "delivered"
        case .seen: return "seen"
        case .refused: return "refused"
        case .expired: return "expired"
        case .targetGone: return "target gone"
        case .dropped: return "dropped"
        }
    }

    /// What the user reads. The event log keeps its own words (`title`).
    var receiptName: String {
        switch self {
        case .queued, .stillWaiting: return "queued"
        case .channelUnconfirmed: return "sending"
        case .uncertain: return "unknown"
        case .delivered: return "delivered"
        case .seen: return "read"
        case .dropped: return "removed"
        case .targetGone, .refused, .expired: return "failed"
        }
    }

    /// Settled: nothing more will happen to it (a delivered one may still be seen).
    var isFinal: Bool {
        switch self {
        case .queued, .channelUnconfirmed, .stillWaiting: return false
        default: return true
        }
    }

    /// Why it never arrived; nil when it did, or still may.
    var failure: String? {
        switch self {
        case .refused(let why), .expired(let why), .targetGone(let why), .dropped(let why): return why
        default: return nil
        }
    }
}

/// What a send came to at once, for whoever holds the text.
struct Delivery: Equatable {
    let id: String
    let outcome: MessageOutcome
    /// For the sender, in words.
    let reply: String

    /// Sandtrout has the message. False means it doesn't, and the caller must keep the text.
    var accepted: Bool { outcome.failure == nil }
}

/// The most one message may hold. More is refused, never cut: a brief missing its last lines
/// reads as a whole one.
enum MessageLimit {
    static let characters = 8000

    static func refusal(_ text: String, what: String = "message") -> String? {
        guard text.count > characters else { return nil }
        return "not sent: the \(what) is \(text.count) characters and the limit is \(characters). "
            + "Write it to a file and send the path instead"
    }
}
