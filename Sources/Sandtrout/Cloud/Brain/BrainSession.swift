import Foundation

/// The conversation with the service, without the connection: lines go in, what to do comes out. It
/// outlives connections, so that a new one goes on from the last number and repeats the commands
/// that got no answer.
struct BrainSession {
    static let protocolVersion = 1
    /// Changes held while a new snapshot is on its way.
    static let mostHeld = 2_000
    static let mostCommands = 50
    /// Snapshots in one connection before it is given up: a service that asks for one after another
    /// is broken, and would be asked without a pause.
    static let mostSnapshots = 5

    enum Phase: Equatable, Sendable { case closed, greeting, snapshot, subscribing, live }

    /// Why the app ends the connection.
    enum Stop: Equatable, Sendable {
        /// Dial again: something went wrong on the way.
        case retry(String)
        /// Dialing again would end the same way until the owner does something.
        case refused(BrainRefusal)
        case wrongProtocol(server: Int?)
    }

    enum Answer: Equatable, Sendable {
        case done
        /// The new agent's id.
        case started(String)
        /// The message's id there. What becomes of it comes as events.
        case sent(String)
        /// What an action gave back.
        case gave(BrainJSON)
        /// A worktree was asked for, in a folder without a repository.
        case noRepository
        /// The agent is closed, and its folder is still there for this reason.
        case closedKeepingWork(String)
        /// Another window was first.
        case alreadyAnswered(BrainApproval)
        case refused(String)
        /// The service's memory was replaced before it answered.
        case unknown
    }

    enum Output: Equatable, Sendable {
        /// One line to write. May hold the token: never to be logged.
        case send(Data)
        case stop(Stop)
        case answered(BrainCommand, Answer)
        /// To the question `read` gave this number.
        case read(Int, BrainReading)
    }

    private enum Asked { case hello, snapshot, subscribe, command(String), notice, read(Int) }

    private(set) var phase = Phase.closed
    private(set) var state = BrainState()
    private(set) var serverVersion: String?
    private(set) var capabilities: Set<String> = []
    /// Sent, or to be sent again, and not answered yet. In the order they were given.
    private(set) var commands: [BrainCommand] = []
    /// Requests an answer settled before the event about it came.
    private var settled: Set<String> = []
    private var needsSnapshot = false
    private var snapshots = 0
    private var isSubscribed = false
    private var held: [BrainEvent] = []
    private var asked: [Int: Asked] = [:]
    private var lastID = 0
    /// Counts on over connections, so that a late asker never gets another's answer.
    private var reads = 0

    var isLive: Bool { phase == .live }

    /// The requests that still wait for the owner.
    var openApprovals: [BrainApproval] { state.openApprovals.filter { !settled.contains($0.id) } }

    // MARK: - The connection

    mutating func opened(token: String) -> [Output] {
        closed()
        phase = .greeting
        return [ask(.hello, "hello", ["protocol": .int(Self.protocolVersion), "token": .string(token)])]
    }

    /// The connection is gone. What is known stays, and so do the commands without an answer, but for
    /// those that only made sense at that moment: they are given back, and never sent again.
    @discardableResult
    mutating func closed() -> [BrainCommand] {
        defer { commands.removeAll(where: \.isForNowOnly) }
        phase = .closed
        asked = [:]
        lastID = 0
        // They come again: the number applied last says from where.
        held = []
        isSubscribed = false
        snapshots = 0
        return commands.filter(\.isForNowOnly)
    }

    /// After a line that couldn't be taken whole, what was in it is unknown.
    mutating func lostTrack() { needsSnapshot = true }

    mutating func received(_ line: BrainLine) -> [Output] {
        guard phase != .closed else { return [] }
        switch line {
        case .other: return []
        case .event(let event): return took(event)
        case .result(let id, let json):
            guard let id, let question = asked.removeValue(forKey: id) else { return [] }
            return answered(question, json)
        case .failure(let id, let refusal):
            // Without an id it is about the connection, whatever was asked last.
            guard let id else { return [.stop(phase == .greeting ? Self.stop(greeting: refusal) : Self.stop(refusal))] }
            guard let question = asked.removeValue(forKey: id) else { return [] }
            return failed(question, refusal)
        }
    }

    // MARK: - Commands

    /// Nothing is taken while the link is down: the owner would decide on what may be over by now.
    mutating func submit(_ command: BrainCommand) -> [Output]? {
        guard isLive, commands.count < Self.mostCommands, !commands.contains(where: { $0.id == command.id }) else { return nil }
        if case .answer(let id, let decision, _) = command.kind {
            guard let approval = openApprovals.first(where: { $0.id == id }), approval.choices.contains(decision),
                  !commands.contains(where: { $0.approval == id }) else { return nil }
        }
        commands.append(command)
        return [send(command)]
    }

    /// Said once on this connection, and never again: the service forgets it with the connection. Nobody
    /// waits for what it answers.
    mutating func tell(_ method: String, _ params: [String: BrainJSON]) -> Output? { isLive ? ask(.notice, method, params) : nil }

    /// The number its answer comes with. Nil while there is no connection; one that ends answers nothing.
    mutating func read(_ question: BrainRead) -> (number: Int, output: Output)? {
        guard isLive else { return nil }
        reads += 1
        return (reads, ask(.read(reads), question.method, question.params))
    }

    private mutating func send(_ command: BrainCommand) -> Output { ask(.command(command.id), command.method, command.params) }

    private mutating func ask(_ question: Asked, _ method: String, _ params: [String: BrainJSON] = [:]) -> Output {
        lastID += 1
        asked[lastID] = question
        let line = BrainJSON.object(["id": .int(lastID), "method": .string(method), "params": .object(params)])
        // Strings and numbers only: this can't fail.
        return .send(((try? JSONEncoder().encode(line)) ?? Data()) + Data([0x0A]))
    }

    // MARK: - Answers

    private mutating func answered(_ question: Asked, _ json: BrainJSON) -> [Output] {
        switch question {
        case .hello: return greeted(json)
        case .snapshot: return tookSnapshot(json)
        case .subscribe:
            isSubscribed = true
            return goLive()
        case .notice: return []
        case .read(let number): return [.read(number, .gave(json))]
        case .command(let id):
            guard let command = finish(id) else { return [] }
            // Only marked: the record itself comes as an event, and a late answer may hold an old one.
            if let approval = command.approval { settled.insert(approval) }
            return [.answered(command, Self.answer(to: command, json))]
        }
    }

    private static func answer(to command: BrainCommand, _ json: BrainJSON) -> Answer {
        switch command.kind {
        case .start: return json["agent"]?["id"]?.text.map(Answer.started) ?? .refused("the answer named no maker")
        case .close: return json["kept_because"]?.text.map { .closedKeepingWork(String($0.prefix(300))) } ?? .done
        case .messageAgent: return json["message"]?["id"]?.text.map(Answer.sent) ?? .done
        case .run, .takeForMac, .importNaib, .exportNaib: return .gave(json)
        default: return .done
        }
    }

    private mutating func greeted(_ json: BrainJSON) -> [Output] {
        let version = json["protocol"]?.whole
        guard version == Self.protocolVersion else { return [.stop(.wrongProtocol(server: version))] }
        guard let epoch = json["epoch"]?.text else { return [.stop(.retry("the service's greeting made no sense"))] }
        serverVersion = json["server_version"]?.text.map { String($0.prefix(40)) }
        capabilities = Set((json["capabilities"]?.list ?? []).prefix(200).compactMap(\.text))
        var outputs: [Output] = []
        if state.epoch != epoch { outputs += startOver() }
        if state.epoch == nil || needsSnapshot { return outputs + askSnapshot() }
        return outputs + subscribe()
    }

    /// Another database: numbers and ids may mean something else now, so an answer meant for the old
    /// "a3" must not reach the new one.
    private mutating func startOver() -> [Output] {
        let lost = commands
        (state, commands, settled) = (BrainState(), [], [])
        return lost.map { .answered($0, .unknown) }
    }

    private mutating func askSnapshot() -> [Output] {
        needsSnapshot = true
        snapshots += 1
        guard snapshots <= Self.mostSnapshots else { return [.stop(.retry("the service keeps losing its place"))] }
        phase = .snapshot
        return [ask(.snapshot, "snapshot")]
    }

    private mutating func subscribe() -> [Output] {
        phase = .subscribing
        return [ask(.subscribe, "subscribe", ["epoch": .string(state.epoch ?? ""), "after": .int(state.seq)])]
    }

    private mutating func tookSnapshot(_ json: BrainJSON) -> [Output] {
        guard let fresh = BrainState(snapshot: json) else { return [.stop(.retry("the service's snapshot made no sense"))] }
        var outputs: [Output] = []
        if let epoch = state.epoch, epoch != fresh.epoch { outputs += startOver() }
        state = fresh
        needsSnapshot = false
        settled.formIntersection(state.approvals.keys)
        // One connection follows the log once. After a gap it still does, and what came meanwhile is here.
        guard isSubscribed else { return outputs + subscribe() }
        outputs += goLive()
        let waiting = held
        held = []
        for event in waiting { outputs += took(event) }
        return outputs
    }

    private mutating func goLive() -> [Output] {
        phase = .live
        // Those of this connection are on their way already.
        let sent = asked.values.compactMap { question -> String? in if case .command(let id) = question { return id } else { return nil } }
        return commands.filter { !sent.contains($0.id) }.map { send($0) }
    }

    private mutating func took(_ event: BrainEvent) -> [Output] {
        if needsSnapshot {
            guard held.count < Self.mostHeld else { return [.stop(.retry("the service sent more than Sandtrout could take"))] }
            held.append(event)
            return []
        }
        guard state.epoch != nil else { return [] }
        switch state.apply(event) {
        case .seenBefore: return []
        case .applied:
            settled = settled.filter { state.approvals[$0]?.isOpen == true }
            return []
        case .gap:
            held = [event]
            return askSnapshot()
        }
    }

    private mutating func failed(_ question: Asked, _ refusal: BrainRefusal) -> [Output] {
        switch question {
        case .hello: return [.stop(Self.stop(greeting: refusal))]
        case .subscribe where refusal.code == "resync": return askSnapshot()
        case .snapshot, .subscribe: return [.stop(Self.stop(refusal))]
        case .notice: return []
        case .read(let number): return [.read(number, .refused(refusal.message))]
        case .command(let id):
            // This window was removed on the server. Its commands end with it.
            if refusal.code == "unauthorized" { return [.stop(.refused(refusal))] }
            guard let command = finish(id) else { return [] }
            if refusal.code == "already_answered", let approval = refusal.approval {
                settled.insert(approval.id)
                return [.answered(command, .alreadyAnswered(approval))]
            }
            return [.answered(command, refusal.code == "no_repository" ? .noRepository : .refused(refusal.message))]
        }
    }

    private mutating func finish(_ id: String) -> BrainCommand? {
        commands.firstIndex { $0.id == id }.map { commands.remove(at: $0) }
    }

    private static func stop(greeting refusal: BrainRefusal) -> Stop {
        switch refusal.code {
        case "unsupported_protocol": return .wrongProtocol(server: refusal.serverProtocol)
        case "internal": return .retry(refusal.message)
        default: return .refused(refusal)
        }
    }

    private static func stop(_ refusal: BrainRefusal) -> Stop {
        refusal.code == "unauthorized" ? .refused(refusal) : .retry(refusal.message)
    }
}
