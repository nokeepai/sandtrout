import Foundation

/// The store's side of the steward's memory guard (Steward+Memory): which agents may be put to
/// sleep unasked, which launches wait for room, and what is said about it.
extension SessionStore {
    // MARK: - Sleep

    /// `canSleep`, and nothing at all that anyone could be in the middle of or waiting for: this
    /// sleep isn't the user's choice of a quiet time, so any doubt keeps the agent awake.
    func canSleepForMemory(_ session: TerminalSession) -> Bool {
        guard selectedID != session.id, !userIsLooking(at: session), canSleep(session) else { return false }
        // A tree that listens on a port has a server in it, also one no shell stands above. One is
        // Codex's own app-server, where Sandtrout follows that.
        guard ownJob(session) == nil, session.ports.count <= (codexServers[session.id] == nil ? 0 : 1) else { return false }
        guard !session.submitInFlight, channelInbox[session.id]?.isEmpty ?? true,
              !channelUnconfirmed.values.contains(where: { $0.session == session.id }) else { return false }
        guard !session.hasHookApproval, session.pendingRequest == nil, session.pendingQuestion == nil, session.pendingPlan == nil else { return false }
        return !isAwaited(session)
    }

    /// Another agent waits on this one: in wait_for, for a delegated result, or Naib with a watch.
    private func isAwaited(_ session: TerminalSession) -> Bool {
        if agentTools.waits.values.contains(where: { $0.target == session.id }) || naibWatches[session.id] != nil { return true }
        guard let parent = session.spec.delegatedBy else { return false }
        return session.delegatedReport.isDue || (parent.reported != true && sessions.contains { $0.id == parent.session })
    }

    // MARK: - Launches

    /// Returns once there is room for `spec`, or the user said to start it anyway. `onHeld` hears
    /// why, at most once, when it can't start right away.
    func waitForRoom(_ spec: LaunchSpec, onHeld: ((String) -> Void)? = nil) async {
        guard Steward.shared.isMemoryShort, await takesRoomHere(spec) else { return }
        await Steward.shared.waitForRoom(label: spec.label, onHeld: onHeld)
    }

    /// What `work` answers, or "queued: …" as soon as its launch is held for room: a script or an
    /// agent mustn't hang on it meanwhile. `work` goes on either way.
    func answerOnceHeld(_ work: @escaping @MainActor (_ onHeld: @escaping (String) -> Void) async -> ControlResponse) async -> ControlResponse {
        await withCheckedContinuation { (answer: CheckedContinuation<ControlResponse, Never>) in
            var open = true
            func say(_ response: ControlResponse) {
                guard open else { return }
                open = false
                answer.resume(returning: response)
            }
            Task { @MainActor in
                say(await work { say(.success(text: "queued: \($0). \(Self.queuedLaunchHint)")) })
            }
        }
    }

    /// Naib and the Chrome helper answer to something already going on, and a cloud agent takes
    /// its box's memory, so none of them waits.
    private func takesRoomHere(_ spec: LaunchSpec) async -> Bool {
        guard spec.kind.isAgent, spec.naib != true, spec.chromeHelperFor == nil, !spec.isCloud else { return false }
        guard spec.cloud == nil, CloudSettings.anyCloud else { return true }
        let folder = spec.cwd
        let isCloud = await Task.detached { CloudSettings.isCloud(folder: folder) }.value
        return !isCloud
    }

    static let queuedLaunchHint = "It starts by itself when there's room. To start it now, click the machine button at the bottom of Sandtrout's sidebar, then Start Now"

    /// Asks whether to start `name` without waiting. Returns what takes the question down again.
    func askToStartAnyway(_ name: String, why: String, answered: @escaping (Bool) -> Void) -> (() -> Void)? {
        agentTools.dismissQuestion = nil
        agentTools.buttonsBeingAsked = (allow: "Start now", deny: "Keep waiting")
        confirm("\(name) is waiting to start: \(why).",
                "It starts by itself when there's room. Starting it now can slow this Mac down. You can also start it later from the machine button at the bottom of the sidebar.",
                completion: answered)
        agentTools.buttonsBeingAsked = nil
        defer { agentTools.dismissQuestion = nil }
        return agentTools.dismissQuestion
    }

    // MARK: - One agent taking too much

    /// Tells the agent, which can do something about it, and the user. Nothing is stopped.
    func tellOfMemoryUse(_ session: TerminalSession, footprint: UInt64, total: UInt64) {
        let used = Steward.size(footprint), all = Steward.size(total)
        _ = session.deliver(sandtroutNotePrefix + "your processes use \(used) of this Mac's \(all) of memory, and it is running short. "
            + "Reduce parallelism (fewer test workers, build jobs and subagents at once) and stop what you no longer need, then carry on.", from: nil)
        _ = notifyUser("Its processes use \(used) of this Mac's \(all) of memory, which is running short. Sandtrout asked it to run less at once.", from: session)
    }
}
