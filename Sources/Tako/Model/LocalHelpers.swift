import Foundation

enum HelperPresentation: String, Codable {
    case subagent, terminal
}

/// A batch belongs to one turn. Neither restarting Tako nor another job in the same
/// conversation carries an unused yes forward.
struct LocalHelperTerms: Hashable {
    let parent: UUID
    let turn: Int
    let kind: SessionKind
    let folder: String
    let worktree: Bool
    let options: AgentOptions
    let account: String?

    @MainActor
    init(parent: TerminalSession, spec: LaunchSpec, worktree: Bool) {
        self.parent = parent.id
        turn = parent.turnLog.number
        kind = spec.kind
        folder = spec.cwd
        self.worktree = worktree
        options = spec.options ?? AgentOptions()
        account = spec.account
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(parent)
        hasher.combine(turn)
        hasher.combine(folder)
        hasher.combine(kind)
    }

    /// Lengths keep a folder or account containing separators from changing the question.
    var key: String {
        let fields: [String?] = [parent.uuidString, String(turn), kind.rawValue, folder, String(worktree),
                                 options.mode?.rawValue, options.model, options.effort?.rawValue, account]
        return "local|" + fields.map { value in value.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined()
    }
}

struct LocalHelperGrants {
    private var remaining: [LocalHelperTerms: Int] = [:]

    mutating func allow(_ count: Int, for terms: LocalHelperTerms) {
        remaining = remaining.filter { $0.key.parent != terms.parent || $0.key.turn == terms.turn }
        remaining[terms] = count
    }

    mutating func take(_ terms: LocalHelperTerms) -> Bool {
        guard let count = remaining[terms], count > 0 else { return false }
        remaining[terms] = count > 1 ? count - 1 : nil
        return true
    }

    mutating func forget(_ parent: UUID) {
        remaining = remaining.filter { $0.key.parent != parent }
    }
}

extension SessionStore {
    func askForLocalHelpers(_ ask: HelperStart, reply: @escaping @MainActor (ControlResponse) -> Void,
                            start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void) {
        let count = max(1, ask.helpers ?? 1)
        let title = count == 1 ? ask.title : "@\(ask.parent.label) wants to start \(count) \(ask.localTerms?.kind.displayName ?? "") helpers"
        let message = ask.place + " · on this Mac\n\n" + ask.task
        let declined = "the user declined to start that agent"
        let respond: (ControlResponse) -> Void = { response in MainActor.assumeIsolated { reply(response) } }
        if let terms = ask.localTerms, agentTools.localHelpers.take(terms) { return start(.local, respond) }
        guard let terms = ask.localTerms, count > 1 || agentTools.questions[terms.key] != nil else {
            // A retry of a single start shares both the question and its result.
            return askUser(title, message, key: ask.key, call: ask.call, declined: declined, reply: reply) { start(.local, $0) }
        }
        // Parallel calls join the offer already on screen. Only its first caller sets the count.
        askUser(title, message, key: terms.key, call: ask.call, declined: declined, reply: { [self] answer in
            guard answer.ok else { return reply(answer) }
            if agentTools.localHelpers.take(terms) { return start(.local, respond) }
            var extra = ask
            extra.helpers = 1
            askForLocalHelpers(extra, reply: reply, start: start)
        }) { [self] answer in
            agentTools.localHelpers.allow(isPhoneModeOn ? 1 : count, for: terms)
            answer(.success())
        }
    }
}

extension LocalHelperTerms {
    var place: String {
        let model = options.model == nil ? "Default model · " : ""
        return [abbreviateHome(folder), worktree ? "Own worktree" : "Shared folder",
                model + (options.summary ?? "Ask First")].joined(separator: " · ")
    }
}

extension TerminalSession {
    /// Only the same CLI can reuse an account or a model. Permission modes apply across CLIs.
    func helperSpec(_ request: ControlRequest, kind: SessionKind, task: String, whereTo: HelperPlace?) -> LaunchSpec? {
        guard let show = HelperPresentation(rawValue: request.show ?? "subagent") else { return nil }
        let cwd = request.cwd ?? (spec.isCloud ? spec.cwd : spec.workPath)
        var child = LaunchSpec(label: request.label ?? "", kind: kind, cwd: cwd)
        if child.labelSource == .user { child.labelSource = .agent }
        if self.kind == kind {
            child.account = spec.account ?? AgentAccount.defaultID
            child.options = spec.options
        }
        child.show = show
        child.memory = SessionMemory(task: task)
        child.options = child.options ?? AgentOptions()
        child.options?.mode = helperMode
        child.delegatedBy = Delegator(session: id, label: label, depth: Delegator.depth(of: spec) + 1)
        child.cloud = spec.isCloud ? true : HelperPlace.isCloud(whereTo)
        return child
    }

    var helperMode: PermissionMode {
        let launched = spec.options?.mode ?? .supervised
        let current = store?.modeNow(self) ?? launched
        return current.allowsMore(than: launched) ? launched : current
    }

    func stopSubagent() -> ControlResponse {
        guard state == .working, reachable, !isAsleep, !dialogOnScreen else {
            return .failure("no running turn to stop on @\(label)")
        }
        guard surface.pressKey(named: "esc") else { return .failure("couldn't interrupt @\(label)") }
        return .success(text: "sent Esc to @\(label)")
    }
}

extension ControlHandler {
    /// Preserve normal collaboration, including a nested helper writing back to its parent.
    func mayReach(_ session: TerminalSession) -> Bool {
        guard session.spec.isSubagent, !isUser, callerSumi == nil else { return true }
        guard let me = callerAgent else { return false }
        return me === session || session.spec.delegatedBy?.session == me.id || me.spec.delegatedBy?.session == session.id
    }
}
