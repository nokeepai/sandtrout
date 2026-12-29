import Foundation

enum HelperPhase: String {
    case queued = "Queued", working = "Working", waiting = "Needs you", done = "Done", failed = "Failed"
    /// Asleep before its result came, so nothing more happens until it is woken.
    case asleep = "Asleep"

    var busy: Bool { self != .done && self != .failed && self != .asleep }
}

extension TerminalSession {
    func parkHelperSurface() {
        (surface as? TerminalSurfaceView)?.parkOutsideWindow()
    }

    var needsUserAttention: Bool { state.needsAttention || (spec.isSubagent && signInNeeded) }

    var helperPhase: HelperPhase {
        if needsUserAttention { return .waiting }
        switch state {
        case .starting: return .queued
        case .working, .running: return .working
        case .needsInput: return .waiting
        case .failed, .exited: return .failed
        case .idle:
            if isAsleep, spec.delegatedBy?.reported != true { return startsByItself ? .queued : .asleep }
            if !runningSubagents.isEmpty || backgroundShells > 0 || turnLog.running { return .working }
            if !queue.isEmpty || !turnLog.owed.isEmpty { return .queued }
            return .done
        }
    }
}

extension SessionStore {
    func openTerminal(_ session: TerminalSession) {
        if session.spec.isSubagent { presentHelper(session, as: .terminal) }
        else { select(session) }
    }

    func busyHelpers(of parent: TerminalSession) -> [UUID] {
        var owners: Set<UUID> = [parent.id]
        var active: [UUID] = []
        // Also warn for grandchildren whose parent has already stopped working.
        for _ in 0..<Delegator.deepest {
            let children = sessions.filter { child in
                child.spec.isSubagent && child.spec.delegatedBy.map { owners.contains($0.session) } == true
            }
            active += children.filter { $0.helperPhase.busy || $0.delegatedReport.isDue }.map(\.id)
            active += queuedHelpers.filter { $0.delegatedBy.map { owners.contains($0.session) } == true }.map(\.id)
            guard !children.isEmpty else { break }
            owners = Set(children.map(\.id))
        }
        return active
    }

    /// A change to a leaf's activity belongs to that leaf. Only its disclosure ancestors
    /// need to reconsider collapsing, and only when its phase changes.
    func helperPhaseChanged(_ child: TerminalSession, from previous: HelperPhase?) {
        var current = child
        for _ in 0..<Delegator.deepest {
            guard current.spec.isSubagent, let id = current.spec.delegatedBy?.session,
                  let parent = sessions.first(where: { $0.id == id }) else { break }
            parent.objectWillChange.send()
            if child.helperPhase == .done { scheduleHelperSleep(parent) }
            current = parent
        }
        if child.helperPhase == .done { scheduleHelperSleep(child) }
        if child.signInNeeded && !child.state.needsAttention && previous != .waiting && notifiesUser {
            notifier.post(session: child, title: "@\(child.label) needs you", body: "Sign in to continue", foreground: true, kind: .needsYou)
        }
    }

    /// Changing presentation never relaunches the CLI or changes who gets its result.
    func presentHelper(_ session: TerminalSession, as show: HelperPresentation) {
        guard session.spec.delegatedBy != nil, !session.isDetached, session.spec.isSubagent != (show == .subagent),
              sessions.contains(where: { $0 === session }) else { return }
        if show == .subagent {
            onRemove?(session)
            session.parkHelperSurface()
        }
        session.spec.show = show
        session.spec.minimized = nil
        if show == .subagent { removeFromGroup(session) }
        if show == .terminal {
            (session.surface as? TerminalSurfaceView)?.reportsUnfocused = false
            onSurfaceChange?(session)
            select(session)
        } else if session.id == selectedID {
            let parent = sessions.first { $0.id == session.spec.delegatedBy?.session && !$0.spec.isSubagent }
            select(parent ?? sessions.first { !$0.isSumi && !$0.spec.isSubagent && !$0.isMinimized && !$0.isDetached })
        } else {
            onStatusChange?()
        }
        objectWillChange.send()
        persist()
    }

    /// A later turn, a promotion or a held message invalidates the old sleep timer.
    func scheduleHelperSleep(_ child: TerminalSession) {
        guard child.spec.isSubagent, child.spec.delegatedBy?.reported == true, !child.spec.isCloud,
              !child.isAsleep, child.delegatedReport.awaitingDelivery == nil else { return }
        let turn = child.turnLog.number
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak child] in
            guard let self, let child else { return }
            self.sleepReportedHelper(child, turn: turn)
        }
    }

    func sleepReportedHelper(_ child: TerminalSession, turn: Int) {
        guard child.spec.isSubagent, child.spec.delegatedBy?.reported == true, child.turnLog.number == turn,
              child.turnLog.isQuiet, !child.turnLog.running, !child.submitInFlight, !child.signInNeeded,
              sessions.contains(where: { $0 === child }) else { return }
        sleep(child)
    }
}
