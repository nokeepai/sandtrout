import Foundation

/// A command an agent sent to the background, which it goes on with when the command ends.
struct BackgroundJob: Equatable {
    var what: String
    var startedAt: Date
}

/// Display-only. The CLI is ready for input while an earlier helper or command is
/// still running. Never change the state machine or delay message delivery for this.
extension TerminalSession {
    struct PendingWork {
        let label: String
        let detail: String
        let since: Date
    }

    func pendingWork(now: Date = Date()) -> PendingWork? {
        guard state == .idle, kind.isAgent, !isAsleep, !isWaking else { return nil }
        if !backgroundJobs.isEmpty, let job = store?.ownJob(self, now: now) {
            return PendingWork(label: "Running", detail: "Background · \(job.what)", since: job.startedAt)
        }
        let count = runningSubagents.count
        if count > 0 {
            return PendingWork(label: "Waiting", detail: count == 1 ? "One helper is working" : "\(count) helpers are working",
                               since: stateChangedAt)
        }
        if let message = queue.first {
            return PendingWork(label: "Queued", detail: "Waiting for a clear prompt", since: message.queuedAt)
        }
        return nil
    }
}

/// An agent that ends its turn while its own background command runs hasn't finished: Claude
/// wakes it with the result, and that turn's end is the one to report.
extension SessionStore {
    /// A job this young may not be in the last process snapshot yet.
    static let jobSeenAfter: TimeInterval = 30
    /// How long Naib hears nothing of an agent waiting on its own job.
    static let ownJobPatience: TimeInterval = 10 * 60

    /// From PostToolUse: a command that went to the background, or one the agent stopped.
    func noteBackgroundJob(_ session: TerminalSession, _ json: [String: Any], now: Date = Date()) {
        let input = json["tool_input"] as? [String: Any]
        if let id = (json["tool_response"] as? [String: Any])?["backgroundTaskId"] as? String {
            let command = input?["description"] as? String ?? input?["command"] as? String ?? "a background command"
            session.backgroundJobs[id] = BackgroundJob(what: Self.clip(command, 100), startedAt: now)
            // If the CLI never sends an end notice and no shell appeared, the idle
            // label still needs to refresh when the process-snapshot grace period ends.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.jobSeenAfter) { [weak session] in
                guard let session, session.state == .idle, session.backgroundShells == 0,
                      session.backgroundJobs[id]?.startedAt == now else { return }
                session.objectWillChange.send()
            }
        } else if ["TaskStop", "KillShell", "KillBash"].contains(json["tool_name"] as? String),
                  let id = input?["task_id"] as? String ?? input?["shell_id"] as? String {
            session.backgroundJobs[id] = nil
        }
    }

    /// Claude started a turn to tell the agent a job ended.
    func endBackgroundJob(_ session: TerminalSession, prompt: String) {
        guard PromptOrigin(prompt) == .harness("task-notification") else { return }
        for id in session.backgroundJobs.keys where prompt.contains("<task-id>\(id)</task-id>") { session.backgroundJobs[id] = nil }
    }

    /// The job this agent waits on, if one it started still runs. The hooks say what it started and
    /// the process list whether anything still runs, since a job's end isn't always reported. A
    /// tree that listens on a port is likely a dev server, which never ends: not counted.
    func ownJob(_ session: TerminalSession, now: Date = Date()) -> BackgroundJob? {
        let jobs = session.backgroundJobs.values.filter { $0.startedAt > session.createdAt }
        guard session.ports.isEmpty, session.boxPorts.isEmpty, let newest = jobs.max(by: { $0.startedAt < $1.startedAt }) else { return nil }
        let running = session.backgroundShells > 0 || now.timeIntervalSince(newest.startedAt) < Self.jobSeenAfter
        return running ? jobs.min { $0.startedAt < $1.startedAt } : nil
    }

    /// A turn that ended while the agent's own job runs isn't a finish: nothing is reported, and
    /// after `ownJobPatience` Naib hears where it stands, so no watch waits for ever.
    func waitsOnOwnJob(_ session: TerminalSession, from previous: AgentState) -> Bool {
        guard session.kind.isAgent, !session.isNaib, previous == .working, session.state == .idle,
              session.runningSubagents.isEmpty, ownJob(session) != nil else { return false }
        let since = session.stateChangedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ownJobPatience) { [weak self, weak session] in
            guard let self, let session else { return }
            self.checkOwnJob(session, since: since)
        }
        return true
    }

    /// Still at rest since `since`: Naib hears of the job, or of the finish if the job is gone.
    func checkOwnJob(_ session: TerminalSession, since: Date, now: Date = Date()) {
        guard session.state == .idle, session.stateChangedAt == since else { return }
        guard let job = ownJob(session, now: now) else {
            session.backgroundJobs = [:]
            reportToNaib(session, from: .working)
            if let group = finishedGroup(session) { announceFinish(of: group, last: session) }
            return
        }
        guard naib != nil, naibFollows(session) || isPhoneModeOn else { return }
        addToNaibDigest(NaibEvent(label: session.label, kind: .onOwnJob(job.what, minutes: Int(now.timeIntervalSince(since) / 60))))
    }
}
