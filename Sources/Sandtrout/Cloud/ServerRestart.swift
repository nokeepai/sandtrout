import Foundation

/// What a restart of the user's server, or a dead link to it, does to an agent there: its hooks say
/// nothing of either, and "at its prompt" used to be read as "finished".
extension TerminalSession {
    nonisolated static let quietScreen = "cloud screen"
    nonisolated static let serverRestart = "server restart"
    nonisolated static let serverRestartReason = "your server restarted"
    static let quietWords = "It seems to have stopped: its screen hasn't changed for two minutes and it didn't say it was done."

    /// Taken to be at its prompt because nothing moved, not because it said so.
    var seemsStopped: Bool { state == .idle && stateSource == Self.quietScreen }

    /// It was working and its screen hasn't moved for minutes: a question that opened while the
    /// link was down is still a question, anything else is its prompt.
    func screenStoodStill() {
        guard state == .working else { return }
        if asksOnScreen {
            apply(.processStarted, source: Self.quietScreen, force: .needsInput("Waiting for your answer"))
        } else {
            apply(.processStarted, source: Self.quietScreen, force: .idle)
        }
    }

    /// A question with choices has no fixed words, but its menu has a cursor on a numbered line.
    private var asksOnScreen: Bool {
        dialogOnScreen || PromptScreen.menu(surface.readViewport(), kind: kind).count > 1
    }

    /// The server started this agent's CLI, at `begun` or after. `again`: it had run before, so
    /// what it was doing was cut off, unless Sandtrout itself restarted it.
    func serverStartedCLI(again: Bool, begun: Date) {
        promptIsFresh()
        if again { serverRestarted(begun: begun) }
    }

    /// Ends the turn the restart cut off as interrupted, drops requests nobody can answer any more
    /// and offers Continue. The queue stays. Nothing happens to an agent that was at rest.
    func serverRestarted(begun: Date) {
        guard spec.isCloud, kind.isAgent, !isMoving, cloudMove == nil, let store else { return }
        // Its CLI may have reported in before the server's answer got here.
        let isUp = lastHookAt > begun
        let last = turnLog.settling ?? turnLog.last
        guard wasCutOff(last, isUp: isUp, begun: begun) else { return }
        store.dropAllApprovals(for: self)
        (pendingQuestion, pendingPlan, pendingRequest) = (nil, nil, nil)
        (allowedToolCalls, backgroundJobs) = ([], [:])
        requeueUnsubmitted()
        if !turnLog.running { turnLog.correctLast(.interrupted, reason: Self.serverRestartReason) }
        if !isUp {
            cliReplaced()
            apply(.processStarted, source: Self.serverRestart, force: .starting)
        }
        record(.note, "Interrupted: \(Self.serverRestartReason)")
        guard spec.canResume, !isNaib, !isChromeHelper else { return }
        store.offerContinue(self)
    }

    private func wasCutOff(_ last: TurnResult?, isUp: Bool, begun: Date) -> Bool {
        if turnLog.running { return !isUp }
        guard let last else { return false }
        switch state {
        case .idle where isUp: return last.status == .interrupted && last.endedAt > begun
        case .idle: return seemsStopped && last.status == .interrupted
        case .failed: return stateSource == "cloud box"
        case .exited: return last.status == .exited
        default: return false
        }
    }
}

extension SessionStore {
    fileprivate func offerContinue(_ session: TerminalSession) {
        interrupted.insert(session.id)
        persistMarks()
        notifier.post(session: session, title: "@\(session.label) was interrupted",
                      body: "Your server restarted. Press Continue in the sidebar to let it go on.", foreground: true, kind: .failed)
        onStatusChange?()
    }
}
