import Foundation

/// One numbered change from the service's log. It carries the whole new record.
struct BrainEvent: Equatable, Sendable {
    let seq: Int
    let type: String
    let data: BrainJSON
}

/// What the service knows, as this window last heard it: a snapshot, and every change after it by
/// number. No I/O.
struct BrainState: Equatable, Sendable {
    enum Step: Equatable { case applied, seenBefore, gap }

    /// The most records kept of each kind; finished ones go first, then the oldest.
    static let mostKept = 500
    /// Of agents, and of members in a group: each has a card, so none that works may be missing.
    static let mostAgents = 2_000

    private(set) var epoch: String?
    private(set) var seq = 0
    private(set) var agents: [String: BrainAgent] = [:]
    private(set) var groups: [String: BrainGroup] = [:]
    private(set) var messages: [String: BrainMessage] = [:]
    private(set) var approvals: [String: BrainApproval] = [:]
    /// Only with Naib on: what it said, its plan and what the plan is for.
    private(set) var replies: [String: BrainReply] = [:]
    private(set) var tasks: [String: BrainTask] = [:]
    private(set) var goal: String?
    /// Pages agents made (Pages/).
    private(set) var pages: [String: AgentPage] = [:]
    /// The boards of all groups and projects, and the files agents reserved.
    private(set) var notes: [String: BrainBoardNote] = [:]
    private(set) var claims: [String: BrainClaim] = [:]
    /// Why a group last changed. The event says it, the record doesn't, so it is lost with a snapshot.
    private(set) var groupNews: [String: String] = [:]

    init() {}

    /// Nil when it isn't one.
    init?(snapshot json: BrainJSON) {
        guard let epoch = json["epoch"]?.text, let seq = json["seq"]?.whole, seq >= 0 else { return nil }
        self.epoch = epoch
        self.seq = seq
        agents = Self.records(json["agents"], most: Self.mostAgents)
        groups = Self.records(json["groups"])
        messages = Self.records(json["messages"])
        approvals = Self.records(json["approvals"])
        replies = Self.records(json["replies"])
        tasks = Self.records(json["tasks"])
        pages = Self.records(json["pages"])
        notes = Self.records(json["notes"])
        claims = Self.records(json["claims"])
        goal = json["desks"]?.list?.first?.short("goal")
    }

    /// Takes the next change. After a gap nothing is applied: only a new snapshot helps.
    mutating func apply(_ event: BrainEvent) -> Step {
        guard event.seq > seq else { return .seenBefore }
        guard event.seq - 1 == seq else { return .gap }
        seq = event.seq
        let parts = event.type.split(separator: ".", omittingEmptySubsequences: false)
        // Types of a later version, and those that are history only, just move the number on.
        guard parts.count == 2, parts[1] == "changed" || parts[1] == "removed" else { return .applied }
        let isRemoval = parts[1] == "removed"
        switch parts[0] {
        case "agent": Self.replace(in: &agents, event.data, isRemoval, most: Self.mostAgents)
        case "group":
            Self.replace(in: &groups, event.data, isRemoval)
            noteGroup(event.data, isRemoval)
        case "message": Self.replace(in: &messages, event.data, isRemoval)
        case "approval": Self.replace(in: &approvals, event.data, isRemoval)
        case "reply": Self.replace(in: &replies, event.data, isRemoval)
        case "task": Self.replace(in: &tasks, event.data, isRemoval)
        case "page": Self.replace(in: &pages, event.data, isRemoval)
        case "note": Self.replace(in: &notes, event.data, isRemoval)
        case "claim": Self.replace(in: &claims, event.data, isRemoval)
        case "desk": goal = isRemoval ? nil : event.data.short("goal")
        default: break
        }
        return .applied
    }

    private mutating func noteGroup(_ data: BrainJSON, _ isRemoval: Bool) {
        guard let id = data["id"]?.text else { return }
        if isRemoval || groups[id] == nil { groupNews[id] = nil }
        else if let why = data["why"]?.text { groupNews[id] = String(why.prefix(100)) }
    }

    private static func replace<Record: BrainRecord>(in records: inout [String: Record], _ data: BrainJSON, _ isRemoval: Bool, most: Int = mostKept) {
        if isRemoval {
            if let id = data["id"]?.text { records[id] = nil }
        } else if let record = Record(data) {
            records[record.id] = record
            if records.count > most { records = trimmed(Array(records.values), most) }
        }
    }

    private static func records<Record: BrainRecord>(_ list: BrainJSON?, most: Int = mostKept) -> [String: Record] {
        trimmed((list?.list ?? []).compactMap(Record.init), most)
    }

    private static func trimmed<Record: BrainRecord>(_ all: [Record], _ most: Int) -> [String: Record] {
        let kept = all.count <= most ? all[...] : all.sorted {
            $0.isOpen != $1.isOpen ? $0.isOpen : $0.createdAt > $1.createdAt
        }.prefix(most)
        return Dictionary(kept.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    }

    // MARK: - For the screen

    /// Those that need the owner first, ended ones left out.
    var liveAgents: [BrainAgent] {
        agents.values.filter(\.isOpen).sorted {
            ($0.state == .needsYou ? 0 : 1, $0.createdAt, $0.id) < ($1.state == .needsYou ? 0 : 1, $1.createdAt, $1.id)
        }
    }
    var allGroups: [BrainGroup] { groups.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) } }
    var waitingMessages: [BrainMessage] { Self.oldestFirst(messages) }
    var openApprovals: [BrainApproval] { Self.oldestFirst(approvals) }

    var waitingForMac: [BrainApproval] {
        approvals.values.filter(\.waitsForMac).sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// Those held here. A board can have more than the newest that are kept: `board.read` has
    /// them all. By time: old notes brought over from a Mac have newer numbers.
    func notes(on board: BrainBoard) -> [BrainBoardNote] {
        notes.values.filter { $0.board == board.key }.sorted { ($0.createdAt, $0.number, $0.id) < ($1.createdAt, $1.number, $1.id) }
    }

    func claims(of agents: Set<String>) -> [BrainClaim] {
        claims.values.filter { agents.contains($0.agent) }.sorted { ($0.path, $0.id) < ($1.path, $1.id) }
    }

    private static func oldestFirst<Record: BrainRecord>(_ records: [String: Record]) -> [Record] {
        records.values.filter(\.isOpen).sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }
}
