import Foundation

/// Something a window wants to know once. It changes nothing there, so it
/// is never kept or sent again: whoever asked asks again.
enum BrainRead: Equatable, Sendable {
    /// An agent's files. `patch`: with the lines too. `paths`: only these; empty means all.
    case changes(agent: String, uncommittedOnly: Bool, patch: Bool, paths: [String])
    /// The few numbers for every card at once.
    case work
    case closedAgents(query: String?, project: String?)
    case groupHistory(String, limit: Int)
    case groupBoard(String), projectBoard(String)
    /// What it asks in its terminal, when a number answers it.
    case question(agent: String)

    var method: String {
        switch self {
        case .changes: "agent.changes"
        case .work: "agent.work"
        case .closedAgents: "agent.closed"
        case .groupHistory: "group.history"
        case .groupBoard, .projectBoard: "board.read"
        case .question: "agent.question"
        }
    }

    var params: [String: BrainJSON] {
        switch self {
        case .changes(let agent, let uncommittedOnly, let patch, let paths):
            ["agent": .string(agent), "scope": .string(uncommittedOnly ? "uncommitted" : "branch"), "patch": .bool(patch)]
                .merging(paths.isEmpty ? [:] : ["paths": .array(paths.map(BrainJSON.string))]) { $1 }
        case .work: [:]
        case .closedAgents(let query, let project):
            [("query", query), ("project", project)].reduce(into: [:]) { fields, field in
                if let value = field.1, !value.isEmpty { fields[field.0] = .string(value) }
            }
        case .groupHistory(let group, let limit): ["group": .string(group), "limit": .int(min(1000, max(1, limit)))]
        case .groupBoard(let group): ["group": .string(group)]
        case .projectBoard(let folder): ["project": .string(folder)]
        case .question(let agent): ["agent": .string(agent)]
        }
    }
}

/// A question in an agent's terminal, as the service read it there.
struct BrainQuestion: Equatable, Identifiable, Sendable {
    struct Option: Equatable, Identifiable, Sendable {
        /// The number that picks it.
        let id: Int
        let label: String
        let detail: String?
    }

    let id: String
    let text: String
    let options: [Option]

    /// Nil also when one of its choices can't be read: then all of it is for the terminal.
    init?(_ json: BrainJSON?) {
        guard let json, let id = json.recordID, let text = json.short("text", 6_000), let list = json["options"]?.list, (1...9).contains(list.count) else { return nil }
        let options = list.compactMap { option -> Option? in
            guard let key = option["key"]?.whole, let label = option.short("label", 1_000) else { return nil }
            return Option(id: key, label: BrainWords.clean(label), detail: option.short("detail", 1_000).map(BrainWords.clean))
        }
        guard options.count == list.count else { return nil }
        (self.id, self.text, self.options) = (id, BrainWords.paragraphs(text), options)
    }
}

enum BrainReading: Equatable, Sendable {
    case gave(BrainJSON)
    case refused(String)
    /// Not connected, or the connection ended before the answer.
    case unreachable
}

// MARK: - What an agent's record says about its work. Nil always means that nobody said, never zero.

struct BrainUsage: Equatable, Sendable {
    struct Limit: Equatable, Sendable {
        /// "5h" or "week".
        let window: String
        let usedPercent: Double
        let resetsAt: Date?
    }

    let costUSD: Double?
    let tokens: Int?
    let contextPercent: Double?
    let contextWindow: Int?
    let limits: [Limit]?
    let at: Date?

    init?(_ json: BrainJSON?) {
        guard let json, json.fields != nil else { return nil }
        costUSD = json["cost_usd"]?.number
        tokens = json["tokens"]?.whole
        contextPercent = json["context_percent"]?.number
        contextWindow = json["context_window"]?.whole
        limits = json["limits"]?.list.map { $0.prefix(10).compactMap { limit in
            guard let window = limit.short("window", 40), let used = limit["used_percent"]?.number else { return nil }
            return Limit(window: window, usedPercent: used, resetsAt: limit["resets_at"]?.date)
        } }
        at = json["at"]?.date
    }
}

struct BrainTodo: Equatable, Identifiable, Sendable {
    let id: String
    let text: String
    let isDone: Bool

    init?(_ json: BrainJSON) {
        guard let id = json.recordID, let text = json.short("text", 200) else { return nil }
        (self.id, self.text, isDone) = (id, text, json["done"]?.flag ?? false)
    }
}

/// The last test run it did.
struct BrainTests: Equatable, Sendable {
    /// Nil: the program didn't tell how it ended.
    let passed: Bool?
    let summary: String
    let at: Date?

    init?(_ json: BrainJSON?) {
        guard let json, let summary = json.short("summary") else { return nil }
        (passed, self.summary, at) = (json["passed"]?.flag, summary, json["at"]?.date)
    }
}

/// What it said through `task_result`.
struct BrainResult: Equatable, Sendable {
    enum Status: String, Sendable { case done, blocked, question }
    let status: Status
    let summary: String
    let tests: String?
    let at: Date?

    init?(_ json: BrainJSON?) {
        guard let json, let status = json["status"]?.text.flatMap(Status.init(rawValue:)) else { return nil }
        (self.status, summary, tests, at) = (status, json.short("summary", 2_000) ?? "", json.short("tests"), json["at"]?.date)
    }
}

// MARK: - Boards

struct BrainBoardNote: BrainRecord {
    let id: String
    /// "group:<id>" or "project:<folder>".
    let board: String
    /// Counts up on its board.
    let number: Int
    let isDecision: Bool
    let author: String
    let authorID: String?
    let text: String
    let createdAt: Date
    var isOpen: Bool { true }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID, let board = json["board"]?.text else { return nil }
        (self.id, self.board) = (id, board)
        number = json["number"]?.whole ?? 0
        isDecision = json["kind"]?.text == "decision"
        author = json.short("author", 100) ?? "unknown"
        authorID = json["author_id"]?.text
        text = json.short("text", 1_000) ?? ""
        createdAt = json["at"]?.date ?? .distantPast
    }
}

/// Files an agent asked the others to leave alone. An agreement, not a lock.
struct BrainClaim: BrainRecord {
    let id: String
    let project: String
    /// A file, folder or glob from the repository's root.
    let path: String
    let agent: String
    let label: String
    let createdAt: Date
    let until: Date?
    var isOpen: Bool { true }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID, let path = json.short("path", 1_000), let agent = json["agent"]?.text else { return nil }
        (self.id, self.path, self.agent) = (id, path, agent)
        project = json.short("project", 4_000) ?? ""
        label = json.short("label", 100) ?? "unknown"
        createdAt = json["at"]?.date ?? .distantPast
        until = json["until"]?.date
    }
}

/// Which board a note goes to.
enum BrainBoard: Equatable, Sendable {
    case group(String), project(String)

    /// As a note's `board` names it.
    var key: String {
        switch self {
        case .group(let id): "group:" + id
        case .project(let folder): "project:" + folder
        }
    }

    var fields: [String: BrainJSON] {
        switch self {
        case .group(let id): ["group": .string(id)]
        case .project(let folder): ["project": .string(folder)]
        }
    }
}
