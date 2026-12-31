import Foundation

/// The task an agent was started with stays with it until its CLI has taken it. An agent that quit
/// at the folder trust question used to come back from a restart with an empty prompt.
extension TerminalSession {
    /// The spec as it is started: with the conversation id Sandtrout gives, and the task still to be taken.
    static func prepared(_ original: LaunchSpec, resume: Bool, task: String?) -> LaunchSpec {
        var spec = original
        // A known id makes resume independent of hooks reporting it.
        // An agent of the service has its conversation there.
        if spec.brain == nil, spec.kind.adapter?.assignsSessionID == true, spec.agentSessionId == nil, spec.forkOf == nil {
            spec.agentSessionId = UUID().uuidString.lowercased()
        }
        guard !resume else {
            if !keepsTask(spec) { spec.pendingTask = nil }
            return spec
        }
        spec.pendingTask = spec.kind.isAgent ? task.flatMap { $0.isEmpty ? nil : $0 } : nil
        return spec
    }

    /// Naib goes by the user's own words, and a Chrome helper's task ends with its run.
    static func keepsTask(_ spec: LaunchSpec) -> Bool { spec.naib != true && spec.chromeHelperFor == nil }

    /// A cloud pane runs its attach loop from the start; everything else gets a shell to type into.
    /// `moving`: the move has its own first command, and no task is given with it.
    static func startedSurface(_ spec: LaunchSpec, resume: Bool, moving: Bool = false) -> any SessionSurface {
        guard spec.isCloud, spec.asleep != true else { return TerminalSessionFactory.makeSurface(spec: spec) }
        if let seat = spec.brain { return TerminalSessionFactory.makeSurface(spec: spec, command: BrainPane.command(tmux: seat.tmux)) }
        // A start that never got to the server is made again, not resumed.
        let task = moving ? nil : spec.pendingTask
        let resumes = resume && !(task != nil && CloudSessions.shared.neverStarted(spec.id))
        let command = AgentIntegration.surfaceCommand(for: spec, resume: resumes, task: task)
        return TerminalSessionFactory.makeSurface(spec: spec, command: command)
    }

    /// Its CLI has the task: no later start may give it again.
    func taskTaken() {
        guard spec.pendingTask != nil else { return }
        spec.pendingTask = nil
        store?.persist()
    }

    /// Codex and agy can run without hooks. Past their trust and sign-in screens, their own prompt
    /// is drawn only after they took what they were started with.
    func noteTaskTakenOnScreen(_ look: ScreenLook) {
        guard spec.pendingTask != nil, agentProcessSeen, kind != .claude,
              !isExitedProcess, showsAgentPrompt(on: look) else { return }
        taskTaken()
    }
}

extension SessionStore {
    /// Any of these comes only from a turn, and the first turn is the task's.
    func noteTaskTaken(_ session: TerminalSession, source: String, event: String?) {
        guard session.spec.pendingTask != nil else { return }
        let turnEvents = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "StopFailure"]
        if source == "codex-notify" || turnEvents.contains(event ?? "") { session.taskTaken() }
    }
}

extension CloudSessions {
    /// Its box never got as far as running it: starting it again is still its first start.
    func neverStarted(_ id: UUID) -> Bool {
        let file = Self.directory.appendingPathComponent("sessions/\(id.uuidString).json")
        guard let data = try? Data(contentsOf: file), let plan = try? JSONDecoder().decode(CloudSessionPlan.self, from: data) else { return true }
        return plan.firstStart != false
    }
}
