import Foundation

/// One line from the service, read.
enum BrainLine: Equatable, Sendable {
    case event(BrainEvent)
    /// `id` nil: it refused the connection itself.
    case result(id: Int?, BrainJSON)
    case failure(id: Int?, BrainRefusal)
    /// Valid, but nothing this version knows. Ignored.
    case other

    /// Nil when the line isn't JSON at all: then nothing after it can be trusted either.
    init?(_ line: Data) {
        guard let json = try? JSONDecoder().decode(BrainJSON.self, from: line), json.fields != nil else { return nil }
        if let event = json["event"] {
            // Without a number nothing can be said about what follows.
            guard let seq = event["seq"]?.whole, seq > 0 else { return nil }
            self = .event(BrainEvent(seq: seq, type: event["type"]?.text ?? "", data: event["data"] ?? .null))
        } else if let error = json["error"], error != .null {
            self = .failure(id: json["id"]?.whole, BrainRefusal(error))
        } else if let result = json["result"] {
            self = .result(id: json["id"]?.whole, result)
        } else {
            self = .other
        }
    }
}

/// The service's "no": a code for the app and a sentence for the owner.
struct BrainRefusal: Equatable, Sendable {
    let code: String
    let message: String
    /// With `already_answered`: the request as it was settled.
    let approval: BrainApproval?
    /// With `unsupported_protocol`: the one it speaks.
    let serverProtocol: Int?

    init(_ json: BrainJSON) {
        code = json["code"]?.text ?? "unknown"
        message = String((json["message"]?.text ?? "it gave no reason").prefix(300))
        approval = json["approval"].flatMap(BrainApproval.init)
        serverProtocol = json["protocol"]?.whole
    }
}

/// Cuts what arrives into lines, and holds no more than one line of it.
struct BrainLineReader: Sendable {
    /// A snapshot is one line with every record of 30 days in it.
    static let longestLine = 32 * 1024 * 1024

    let longest: Int
    private var rest = Data()
    /// Set by a line that was too long. What follows is dropped: the connection has to start again.
    private(set) var isOverLong = false

    init(longest: Int = BrainLineReader.longestLine) { self.longest = longest }

    mutating func lines(adding data: Data) -> [Data] {
        guard !isOverLong else { return [] }
        var lines: [Data] = [], from = data.startIndex
        while let end = data[from...].firstIndex(of: 0x0A) {
            guard rest.count + (end - from) <= longest else { return giveUp(lines) }
            // A copy of its own: a slice would keep the whole block alive.
            lines.append(rest + data[from..<end])
            rest = Data()
            from = data.index(after: end)
        }
        guard rest.count + (data.endIndex - from) <= longest else { return giveUp(lines) }
        rest.append(data[from...])
        return lines
    }

    private mutating func giveUp(_ lines: [Data]) -> [Data] {
        isOverLong = true
        rest = Data()
        return lines
    }
}

/// A new agent, as the service is asked for it.
struct BrainStart: Equatable, Sendable {
    var kind: String
    var label: String
    /// A folder on the server. Empty for Naib, which has one of its own there.
    var cwd: String
    var task: String?
    var model: String?
    var effort: String?
    var mode: String?
    var arguments: [String] = []
    var worktree = false
    var isNaib = false

    var fields: [String: BrainJSON] {
        var fields: [String: BrainJSON] = ["kind": .string(kind), "label": .string(label)]
        if isNaib { fields["organizer"] = .bool(true) } else { fields["cwd"] = .string(cwd) }
        for (key, value) in [("task", task), ("model", model), ("effort", effort), ("mode", mode)] {
            if let value, !value.isEmpty { fields[key] = .string(value) }
        }
        if !arguments.isEmpty { fields["args"] = .array(arguments.map(BrainJSON.string)) }
        if worktree { fields["worktree"] = .bool(true) }
        return fields
    }
}

/// What goes with the owner's answer: why not, or terms of their own.
struct BrainTerms: Equatable, Sendable {
    var reason: String?
    /// All fields of the request, with the changed ones in place.
    var changed: [String: BrainJSON]?
}

/// Something the owner asks the service to change. Its id is made once and goes with every try, so
/// that a repeat after a dropped link does nothing twice.
struct BrainCommand: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        /// To "@label" or "#group".
        case message(to: String, text: String)
        case answer(approval: String, BrainApproval.Decision, terms: BrainTerms = BrainTerms())
        /// A request only this Mac can carry out: one window takes it, does it, and says how it went.
        case takeForMac(approval: String), finishForMac(approval: String, worked: Bool, text: String)
        /// To one agent. `now`: into the turn it is in, instead of after it.
        /// `writer`: the agent whose words they are, when they aren't the owner's.
        case messageAgent(String, text: String, now: Bool, writer: String?)
        case cancelMessage(String)
        case start(BrainStart)
        case stop(agent: String), resume(agent: String), close(agent: String)
        case rename(agent: String, to: String)
        case createGroup(name: String, members: [String])
        case addToGroup(String, agent: String), removeFromGroup(String, agent: String)
        case pauseGroup(String), unpauseGroup(String), deleteGroup(String)
        /// Ends the turn, not the agent. `hard`: Ctrl-C, for what ignores Esc.
        case interrupt(agent: String, hard: Bool)
        /// A choice of the question the owner saw (`BrainQuestion`).
        case choose(agent: String, question: String, option: Int)
        /// One that was closed or ended, on its old conversation.
        case reopen(agent: String)
        case postNote(BrainBoard, text: String, isDecision: Bool), removeNote(String), releaseClaim(String)
        /// `source`: which file they came from. The same one counts once for a project.
        case importBoard(project: String, source: String, notes: [BrainJSON])
        /// The owner's own click on something the service can do, without a card.
        case run(action: String, fields: [String: BrainJSON])
        /// `sources`: where a page may read data from, by name, never with its key.
        case reportSettings([BrainJSON], sources: [BrainJSON])
        /// Naib's memory, plan and notes. `isCheck`: only says what it would do.
        case importNaib(BrainJSON, folders: [String: String], isCheck: Bool)
        case exportNaib, clearPlan
    }

    let id: String
    let kind: Kind

    init(_ kind: Kind, id: String = UUID().uuidString) {
        self.kind = kind
        self.id = id
    }

    var method: String {
        switch kind {
        case .message: return "message.send"
        case .answer: return "approval.answer"
        case .takeForMac: return "mac.take"
        case .finishForMac: return "mac.finish"
        case .messageAgent: return "message.send"
        case .cancelMessage: return "message.cancel"
        case .start: return "agent.start"
        case .stop: return "agent.stop"
        case .resume: return "agent.resume"
        case .close: return "agent.close"
        case .rename: return "agent.rename"
        case .createGroup: return "group.create"
        case .addToGroup: return "group.add"
        case .removeFromGroup: return "group.remove"
        case .pauseGroup: return "group.pause"
        case .unpauseGroup: return "group.unpause"
        case .interrupt: return "agent.interrupt"
        case .choose: return "agent.choose"
        case .reopen: return "agent.reopen"
        case .postNote: return "board.post"
        case .removeNote: return "board.remove"
        case .releaseClaim: return "claim.release"
        case .importBoard: return "board.import"
        case .deleteGroup: return "group.delete"
        case .run: return "action.run"
        case .reportSettings: return "settings.report"
        case .importNaib: return "organizer.import"
        case .exportNaib: return "organizer.export"
        case .clearPlan: return "organizer.tool"
        }
    }

    var params: [String: BrainJSON] { fields.merging(["request_id": .string(id)]) { $1 } }

    private var fields: [String: BrainJSON] {
        switch kind {
        case .message(let to, let text): return ["to": .string(to), "text": .string(text)]
        case .answer(let approval, let decision, let terms):
            return ["approval": .string(approval), "decision": .string(decision.rawValue)]
                .merging(terms.reason.map { ["reason": .string($0)] } ?? [:]) { $1 }
                .merging(terms.changed.map { ["fields": .object($0)] } ?? [:]) { $1 }
        case .takeForMac(let approval): return ["approval": .string(approval)]
        case .finishForMac(let approval, let worked, let text): return ["approval": .string(approval), "worked": .bool(worked), "text": .string(text)]
        case .messageAgent(let agent, let text, let now, let writer):
            return ["to": .string(agent), "text": .string(text), "when": .string(now ? "now" : "idle")]
                .merging(writer.map { ["written_by": .string($0)] } ?? [:]) { $1 }
        case .cancelMessage(let message): return ["message": .string(message)]
        case .start(let start): return start.fields
        case .stop(let agent), .resume(let agent), .close(let agent), .reopen(let agent): return ["agent": .string(agent)]
        case .rename(let agent, let label): return ["agent": .string(agent), "label": .string(label)]
        case .createGroup(let name, let members): return ["name": .string(name), "members": .array(members.map(BrainJSON.string))]
        case .addToGroup(let group, let agent), .removeFromGroup(let group, let agent):
            return ["group": .string(group), "agent": .string(agent)]
        case .interrupt(let agent, let hard): return ["agent": .string(agent), "hard": .bool(hard)]
        case .choose(let agent, let question, let option): return ["agent": .string(agent), "question": .string(question), "option": .int(option)]
        case .postNote(let board, let text, let isDecision): return board.fields.merging(["text": .string(text), "decision": .bool(isDecision)]) { $1 }
        case .removeNote(let note): return ["note": .string(note)]
        case .releaseClaim(let claim): return ["claim": .string(claim)]
        case .importBoard(let project, let source, let notes): return ["project": .string(project), "source": .string(source), "notes": .array(notes)]
        case .pauseGroup(let group), .unpauseGroup(let group), .deleteGroup(let group): return ["group": .string(group)]
        case .run(let action, let fields): return ["action": .string(action), "fields": .object(fields)]
        case .reportSettings(let settings, let sources): return ["settings": .array(settings), "sources": .array(sources)]
        case .importNaib(let data, let folders, let isCheck): return ["data": data, "maps": .object(folders.mapValues(BrainJSON.string)), "check": .bool(isCheck)]
        case .exportNaib: return [:]
        case .clearPlan: return ["name": .string("plan"), "arguments": .object(["action": .string("clear")])]
        }
    }

    /// Sent on a second connection it would hit whatever turn runs by then.
    var isForNowOnly: Bool {
        switch kind {
        case .interrupt, .choose: return true
        default: return false
        }
    }

    var approval: String? { if case .answer(let approval, _, _) = kind { return approval } else { return nil } }
}
