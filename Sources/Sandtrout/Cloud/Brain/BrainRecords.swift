import Foundation

/// Any JSON value. The service may send fields and kinds this version doesn't know, so everything is
/// read loosely: a field that is missing or of another type is nil, never an error.
indirect enum BrainJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([BrainJSON])
    case object([String: BrainJSON])

    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if box.decodeNil() { self = .null }
        else if let value = try? box.decode(Bool.self) { self = .bool(value) }
        else if let value = try? box.decode(Int.self) { self = .int(value) }
        else if let value = try? box.decode(Double.self) { self = .double(value) }
        else if let value = try? box.decode(String.self) { self = .string(value) }
        else if let value = try? box.decode([BrainJSON].self) { self = .array(value) }
        else { self = .object(try box.decode([String: BrainJSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .null: try box.encodeNil()
        case .bool(let value): try box.encode(value)
        case .int(let value): try box.encode(value)
        case .double(let value): try box.encode(value)
        case .string(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        case .object(let value): try box.encode(value)
        }
    }

    subscript(_ key: String) -> BrainJSON? { fields?[key] }
    var fields: [String: BrainJSON]? { if case .object(let value) = self { return value } else { return nil } }
    var list: [BrainJSON]? { if case .array(let value) = self { return value } else { return nil } }
    var text: String? { if case .string(let value) = self { return value } else { return nil } }
    var whole: Int? { if case .int(let value) = self { return value } else { return nil } }
    var flag: Bool? { if case .bool(let value) = self { return value } else { return nil } }
    var number: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }
    /// Times are Unix seconds. One that no clock would say is unknown: counting minutes from it overflows.
    var date: Date? { number.flatMap { (0...100_000_000_000).contains($0) ? Date(timeIntervalSince1970: $0) : nil } }

    /// Roughly how much text it holds, to keep what is stored within bounds.
    var weight: Int {
        switch self {
        case .null, .bool, .int, .double: return 8
        case .string(let value): return value.utf8.count
        case .array(let values): return values.reduce(8) { $0 + $1.weight }
        case .object(let values): return values.reduce(8) { $0 + $1.key.utf8.count + $1.value.weight }
        }
    }
}

/// What every kind of record has: an id that a newer copy replaces it by.
protocol BrainRecord: Identifiable, Equatable, Sendable where ID == String {
    init?(_ json: BrainJSON)
    var id: String { get }
    /// Kept before the others when there are too many.
    var isOpen: Bool { get }
    var createdAt: Date { get }
}

extension BrainJSON {
    /// An id has a sensible length; anything else is no record.
    var recordID: String? { self["id"]?.text.flatMap { $0.isEmpty || $0.utf8.count > 200 ? nil : $0 } }
    /// Shown in one or two lines, so the rest of a long text needn't be kept.
    func short(_ key: String, _ most: Int = 500) -> String? {
        self[key]?.text.map { $0.count > most ? String($0.prefix(most)) + "…" : $0 }
    }
    var madeAt: Date { self["created_at"]?.date ?? .distantPast }
}

struct BrainAgent: BrainRecord {
    enum State: String, Sendable {
        case starting, idle, working, failed, exited, unknown
        case needsYou = "needs_you"
    }

    let id: String
    let label: String
    let kind: String
    /// A state of a later version reads as unknown.
    let state: State
    let stateSince: Date?
    let lastHeard: Date?
    /// It says it works, but nothing was heard or seen of it for a while.
    let isQuiet: Bool
    /// What it waits for, does, or failed with: the first that is there.
    let note: String?
    /// Nil: unknown. Never zero for that.
    let costUSD: Double?
    let createdAt: Date
    /// Where it works on the server.
    let cwd: String
    let project: String?
    let branch: String?
    /// The terminal it runs in, for `BrainPane`. Nil when the name isn't one Sandtrout would put in a command.
    let tmux: String?
    let model: String?
    /// The start of its last closing words.
    let lastReply: String?
    let startedBy: String?
    let depth: Int
    /// It has a conversation a restart can go on with.
    let canResume: Bool
    /// What it waits for, says it does, and failed with, each by itself.
    let reason: String?
    let activity: String?
    let status: String?
    let lastError: String?
    let unknownReason: String?
    let ports: [Int]
    /// Naib. The service runs at most one at a time; ended ones stay in its list.
    let isOrganizer: Bool
    /// While it works: its turn is over, but these commands or helpers of its own still run.
    let waitsFor: [String]?
    let lastReplyAt: Date?
    let turnBeganAt: Date?
    let todos: [BrainTodo]?
    let tests: BrainTests?
    let usage: BrainUsage?
    let result: BrainResult?
    /// The model it runs on now; `model` is the one it was started with.
    let modelNow: String?
    /// It shortens its conversation at rest: at work, but in no turn.
    let isCompacting: Bool
    /// While it needs the owner: "trust", "sign_in" or "question", when read from its screen.
    let reasonKind: String?
    /// While it failed: "limit", "signed_out", "billing", "overloaded" or "other".
    let stopKind: String?

    var isOpen: Bool { state != .exited }
    /// In a turn, or stopped in the middle of one. Not while only its own commands still run.
    var isInTurn: Bool { state == .needsYou || state == .working && waitsFor == nil && !isCompacting }
    /// Its last words are about earlier work, also when its present turn was stopped or failed.
    var isReplyOld: Bool {
        guard let turnBeganAt, lastReply != nil else { return false }
        return (lastReplyAt ?? .distantPast) < turnBeganAt
    }
    /// The same of the result it gave.
    var isResultOld: Bool {
        guard let turnBeganAt, let result else { return false }
        return (result.at ?? .distantPast) < turnBeganAt
    }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID else { return nil }
        self.id = id
        cwd = json.short("cwd", 4_000) ?? "~"
        project = json.short("project", 4_000)
        branch = json.short("branch", 300)
        tmux = json["tmux"]?.text.flatMap { $0.range(of: "\\A[A-Za-z0-9_-]{1,100}\\z", options: .regularExpression) == nil ? nil : $0 }
        model = json.short("model", 100)
        lastReply = json.short("last_reply", 4_000)
        startedBy = json["started_by"]?.text
        depth = max(0, json["depth"]?.whole ?? 0)
        canResume = json["can_resume"]?.flag ?? true
        reason = json.short("reason")
        activity = json.short("activity")
        status = json.short("status")
        lastError = json.short("last_error")
        unknownReason = json.short("unknown_reason")
        ports = (json["ports"]?.list ?? []).prefix(50).compactMap { $0["port"]?.whole }.filter { (1...65_535).contains($0) }
        isOrganizer = json["organizer"]?.flag ?? false
        waitsFor = (json["waits_for"]?.list).map { $0.prefix(20).compactMap { $0.text.map { String($0.prefix(300)) } } }.flatMap { $0.isEmpty ? nil : $0 }
        lastReplyAt = json["last_reply_at"]?.date
        turnBeganAt = json["turn_began_at"]?.date
        todos = (json["todos"]?.list).map { $0.prefix(200).compactMap(BrainTodo.init) }
        tests = BrainTests(json["tests"])
        usage = BrainUsage(json["usage"])
        result = BrainResult(json["result"])
        modelNow = json.short("model_now", 100)
        isCompacting = json["compacting"]?.flag ?? false
        reasonKind = json.short("reason_kind", 40)
        stopKind = json.short("stop_kind", 40)
        label = json.short("label", 100) ?? id
        kind = json.short("kind", 40) ?? "agent"
        state = json["state"]?.text.flatMap(State.init(rawValue:)) ?? .unknown
        stateSince = json["state_since"]?.date
        lastHeard = json["last_heard"]?.date
        isQuiet = json["quiet"]?.flag ?? false
        note = json.short("unknown_reason") ?? json.short("reason") ?? json.short("last_error") ?? json.short("activity")
        costUSD = json["usage"]?["cost_usd"]?.number
        createdAt = json.madeAt
    }
}

struct BrainGroup: BrainRecord {
    let id: String
    let name: String
    /// Nil until the owner names one. Nobody is promoted by itself.
    let lead: String?
    let members: [String]
    let isPaused: Bool
    let pausedReason: String?
    let createdAt: Date
    var isOpen: Bool { true }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID else { return nil }
        self.id = id
        name = json.short("name", 100) ?? id
        lead = json["lead"]?.text
        members = (json["members"]?.list ?? []).prefix(BrainState.mostAgents).compactMap(\.text)
        isPaused = json["paused"]?.flag ?? false
        pausedReason = json.short("paused_reason")
        createdAt = json.madeAt
    }
}

struct BrainMessage: BrainRecord {
    enum State: String, Sendable { case queued, sending, delivered, read, cancelled, refused, uncertain, unknown }

    let id: String
    let sender: String
    let target: String
    /// The agent it is for, by id, and the one it is from when an agent wrote it.
    let targetID: String?
    let senderID: String?
    /// The group it was written to, and the one post its copies belong to.
    let group: String?
    let post: String?
    /// The start of it.
    let text: String
    /// All of it, and whether the owner wrote it in a window: a line of the chat with Naib.
    let words: String
    let isFromOwner: Bool
    /// Also one that runs the old way, which has no id there.
    let isFromAgent: Bool
    let state: State
    let reason: String?
    let createdAt: Date

    /// It still waits, or a person must look whether it arrived.
    var isOpen: Bool { [.queued, .sending, .uncertain, .unknown].contains(state) }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID else { return nil }
        self.id = id
        sender = json["sender"]?.short("label", 100) ?? "unknown"
        target = json.short("target_label", 100) ?? "unknown"
        targetID = json["target"]?.text
        senderID = json["sender"]?["kind"]?.text == "agent" ? json["sender"]?["id"]?.text : nil
        group = json["group"]?.text
        post = json["post_id"]?.text
        text = json.short("text") ?? ""
        words = json.short("text", MessageLimit.characters) ?? ""
        isFromOwner = json["sender"]?["kind"]?.text == "client"
        isFromAgent = json["sender"]?["kind"]?.text == "agent"
        state = json["state"]?.text.flatMap(State.init(rawValue:)) ?? .unknown
        reason = json.short("reason")
        createdAt = json.madeAt
    }
}

/// What an agent asks to have done, and what came of it.
struct BrainAction: Equatable, Sendable {
    let name: String
    let fields: [String: BrainJSON]
    let project: String?
    /// Only the app can do it: change a setting, show a banner, use the owner's Chrome.
    let isForMac: Bool
    /// Nil until somebody begins.
    let outcome: String?
    let outcomeText: String?

    init?(_ json: BrainJSON) {
        guard json["kind"]?.text == "action", let name = json.short("action", 60) else { return nil }
        self.name = name
        fields = json["fields"]?.fields ?? [:]
        project = json.short("project")
        isForMac = json["runs_on"]?.text == "mac"
        outcome = json.short("outcome", 40)
        outcomeText = json.short("outcome_text", 300)
    }

    /// The agent's own words for why. Everything else is a term.
    var reason: String? { fields["reason"]?.text.flatMap { $0.isEmpty ? nil : $0 } }
    /// `version` only tells the service whether the thing changed meanwhile: a hash says nothing to the owner.
    var terms: [String: BrainJSON] { fields.filter { !["reason", "version"].contains($0.key) && $0.value != .null } }

    /// What the owner may change before a yes. Never what it is about: that would be another request.
    static let changeable: [String: [[String]]] = [
        "schedule.ask": [["name"], ["brief"], ["when", "at"], ["when", "every_minutes"], ["stop_after"]],
        "schedule.change": [["brief"], ["when", "at"], ["when", "every_minutes"], ["stop_after"]],
        "settings.change": [["value"]],
        "agent.restart": [["model"], ["effort"]],
    ]

    var changeable: [[String]] { (Self.changeable[name] ?? []).filter { value(at: $0) != nil } }

    func value(at path: [String]) -> String? {
        switch path.reduce(BrainJSON?.some(.object(fields)), { $0?[$1] }) {
        case .string(let text): return text
        case .int(let number): return String(number)
        default: return nil
        }
    }

    /// Nil when a number was asked for and something else was written.
    func changed(_ values: [[String]: String]) -> [String: BrainJSON]? {
        var fields = fields
        for (path, text) in values {
            let isNumber = path.reduce(BrainJSON?.some(.object(fields)), { $0?[$1] })?.whole != nil
            guard let value = isNumber ? Int(text.trimmingCharacters(in: .whitespaces)).map(BrainJSON.int) : .string(text), let first = path.first else { return nil }
            guard path.count > 1, var inner = fields[first]?.fields else { fields[first] = value; continue }
            inner[path[1]] = value
            fields[first] = .object(inner)
        }
        return fields
    }
}

/// A request that waits for the owner.
struct BrainApproval: BrainRecord {
    enum State: String, Sendable { case pending, allowed, denied, expired, withdrawn, unknown }
    enum Decision: String, Sendable { case allow, always, deny }

    /// More than this can't be read in a settings window, so it can't be allowed there.
    static let longestDetail = 100_000

    let id: String
    let agent: String
    let agentID: String?
    let tool: String
    let summary: String
    /// The whole input, or what there is of it when `isCut`.
    let detail: BrainJSON?
    /// Part of it is missing or of a kind this version can't explain, so nobody may allow it from
    /// what is shown.
    let isCut: Bool
    /// It asks for a group of its own, not for the use of a tool.
    let isForGroup: Bool
    /// The agent stands still until it is answered. After other requests it goes on with its work.
    let holdsAgent: Bool
    /// For something to be done, even if this version can't read what (`action` is nil then).
    let isForAction: Bool
    /// Nil: it is a CLI's permission request, or one for a group.
    let action: BrainAction?
    /// What "always" would allow from then on.
    let lastingRule: BrainJSON?
    let canAlways: Bool
    let state: State
    let answeredBy: String?
    let createdAt: Date
    let expiresAt: Date?

    var isOpen: Bool { state == .pending }
    /// Allowed, and no window has begun yet.
    var waitsForMac: Bool { state == .allowed && action?.isForMac == true && action?.outcome == nil }

    /// What the owner may answer. Yes needs the whole request on screen, and a lasting yes its rule.
    var choices: [Decision] {
        guard isOpen else { return [] }
        if isCut { return [.deny] }
        return canAlways && lastingRule != nil ? [.allow, .always, .deny] : [.allow, .deny]
    }

    init?(_ json: BrainJSON) {
        guard let id = json.recordID else { return nil }
        self.id = id
        agent = json.short("agent_label", 100) ?? "unknown"
        agentID = json["agent"]?.text
        tool = json.short("tool", 200) ?? "unknown tool"
        summary = json.short("summary") ?? ""
        detail = json["detail"].flatMap { $0.fields == nil || $0.weight > Self.longestDetail ? nil : $0 }
        // Without a clear "it is whole", it counts as cut.
        let action = BrainAction(json), kind = json["kind"]?.text ?? ""
        isCut = json["is_cut"]?.flag != false || detail == nil || !(["permission", "group"].contains(kind) || action != nil)
        isForGroup = kind == "group"
        holdsAgent = kind == "permission"
        isForAction = kind == "action"
        self.action = action
        let rule = json["lasting_rule"]
        lastingRule = rule == .null || (rule?.weight ?? 0) > Self.longestDetail ? nil : rule
        canAlways = json["can_always"]?.flag ?? false
        state = json["state"]?.text.flatMap(State.init(rawValue:)) ?? .unknown
        answeredBy = json["answered_by"]?.short("label", 100)
        createdAt = json.madeAt
        expiresAt = json["expires_at"]?.date
    }
}
