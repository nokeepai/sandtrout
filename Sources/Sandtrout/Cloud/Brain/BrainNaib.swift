import Foundation

/// The closing words of one of Naib's turns, whole: its side of the chat.
struct BrainReply: BrainRecord {
    /// Longer than this is no chat line.
    static let longest = 40_000

    let id: String
    let text: String
    let createdAt: Date
    var isOpen: Bool { false }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID, let text = json.short("text", Self.longest) else { return nil }
        (self.id, self.text, createdAt) = (id, text, json["at"]?.date ?? .distantPast)
    }
}

/// A step of Naib's plan on the server.
struct BrainTask: BrainRecord {
    let id: String
    let task: PlanTask
    let number: Int
    let createdAt: Date
    var isOpen: Bool { task.status != .done }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID, let title = json.short("title") else { return nil }
        var task = PlanTask(id: id, title: BrainWords.clean(title))
        task.owner = json.short("owner_label", 100).map(BrainWords.clean)
        task.deps = (json["deps"]?.list ?? []).prefix(NaibPlan.taskCap).compactMap(\.text)
        // A state of a later version is one somebody has to look at.
        task.status = json["status"]?.text.flatMap(PlanTask.Status.init(rawValue:)) ?? .blocked
        task.folder = json.short("folder", 4_000).map(BrainWords.clean)
        task.note = json.short("note").map(BrainWords.clean)
        (self.id, self.task, number) = (id, task, json["number"]?.whole ?? 0)
        createdAt = Date(timeIntervalSince1970: Double(max(0, number)))
    }
}

/// One line of the chat with Naib.
struct NaibLine: Identifiable, Equatable {
    /// How far the owner's own line got.
    enum Step: Equatable { case arrived, waiting, unsure, refused(String) }

    let id: String
    let text: String
    let isOwners: Bool
    let at: Date
    var step = Step.arrived
}

extension BrainState {
    /// Naib on the server: the one that runs, else the last one that did.
    var naib: BrainAgent? {
        agents.values.filter(\.isOrganizer).max { ($0.isOpen ? 1 : 0, $0.createdAt, $0.id) < ($1.isOpen ? 1 : 0, $1.createdAt, $1.id) }
    }

    var naibPlan: NaibPlan {
        NaibPlan(goal: goal.map(BrainWords.clean), tasks: tasks.values.sorted { ($0.number, $0.id) < ($1.number, $1.id) }.map(\.task))
    }

    /// What the owner wrote to Naib in a window and what it said, oldest first. A new conversation
    /// of Naib's goes on in the same chat.
    var naibChat: [NaibLine] {
        let naibs = Set(agents.values.filter(\.isOrganizer).map(\.id))
        let mine = messages.values.filter { $0.isFromOwner && $0.group == nil && $0.state != .cancelled && $0.targetID.map(naibs.contains) == true }
            .map { NaibLine(id: $0.id, text: BrainWords.paragraphs($0.words), isOwners: true, at: $0.createdAt, step: Self.step($0)) }
        let theirs = replies.values.map { NaibLine(id: $0.id, text: BrainWords.paragraphs($0.text), isOwners: false, at: $0.createdAt) }
        return (mine + theirs).sorted { ($0.at, $0.id) < ($1.at, $1.id) }
    }

    private static func step(_ message: BrainMessage) -> NaibLine.Step {
        switch message.state {
        case .queued, .sending: return .waiting
        case .delivered, .read, .cancelled: return .arrived
        case .refused: return .refused(message.reason.map(BrainWords.clean) ?? "the server refused it")
        case .uncertain, .unknown: return .unsure
        }
    }
}
