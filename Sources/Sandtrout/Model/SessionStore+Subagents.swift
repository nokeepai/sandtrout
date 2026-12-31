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
                child.spec.isUnderLead && child.spec.delegatedBy.map { owners.contains($0.session) } == true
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

    /// Whether it can be shown as a subagent. Naib has no row to nest anyone under.
    func canNest(_ session: TerminalSession) -> Bool {
        guard let lead = session.spec.delegatedBy?.session, !session.isDetached else { return false }
        return !sessions.contains { $0.id == lead && $0.isNaib }
    }

    /// Changing presentation never relaunches the CLI or changes who gets its result. The owner's own
    /// choice, so its ring keeps to it.
    func presentHelper(_ session: TerminalSession, as show: HelperPresentation) {
        guard session.spec.delegatedBy != nil, !session.isDetached, session.spec.isSubagent != (show == .subagent),
              show == .terminal || canNest(session), sessions.contains(where: { $0 === session }) else { return }
        let ring = group(of: session)?.id
        if show == .subagent {
            onRemove?(session)
            session.parkHelperSurface()
        }
        // First: what follows may open the ring, which must not undo it.
        session.spec.shownBy = .owner
        if show == .subagent {
            session.spec.show = show
            session.spec.minimized = nil
            nest(session, in: ring)
        } else {
            giveTile(session)
            if let ring {
                seat(session, in: ring)
                groupsChanged()
            }
        }
        if show == .terminal {
            select(session)
        } else if session.id == selectedID {
            let parent = sessions.first { $0.id == session.spec.delegatedBy?.session && !$0.spec.isSubagent }
            select(parent ?? sessions.first { !$0.isNaib && !$0.spec.isSubagent && !$0.isMinimized && !$0.isDetached })
        } else {
            onStatusChange?()
        }
        objectWillChange.send()
        persist()
    }

    /// Everyone nested in the ring gets a terminal, except whom the owner nested by hand.
    func giveTerminals(in id: UUID) {
        guard let group = groups.first(where: { $0.id == id }) else { return }
        let nested = helpers(in: group).filter { $0.spec.isSubagent && $0.spec.shownBy != .owner }
        guard !nested.isEmpty else { return }
        for helper in nested {
            showWithRing(helper)
            seat(helper, in: id)
        }
        groupsChanged()
        persist()
    }

    /// False when it has a terminal already, or the owner nested it by hand. Whoever calls this puts
    /// it in its place and lays out the canvas, once for all of them.
    @discardableResult
    func showWithRing(_ session: TerminalSession) -> Bool {
        guard session.spec.isSubagent, session.spec.shownBy != .owner else { return false }
        giveTile(session)
        session.spec.shownBy = .ring
        return true
    }

    private func giveTile(_ session: TerminalSession) {
        session.spec.show = .terminal
        session.spec.minimized = nil
        (session.surface as? TerminalSurfaceView)?.reportsUnfocused = false
        onSurfaceChange?(session)
    }

    /// Among the members of its ring, as whoever has a terminal is. On this Mac it stays a helper of
    /// the ring for the limit; the service counts its own.
    private func seat(_ session: TerminalSession, in id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        if !groups[index].members.contains(session.id) { groups[index].members.append(session.id) }
        if session.isOnBrain { session.spec.group = nil }
    }

    /// Back under its lead. It stays in the ring it works for: there only its card and tile go.
    private func nest(_ session: TerminalSession, in ring: UUID?) {
        // Who is in a ring there, the service says. This Mac only shows it another way.
        if session.isOnBrain { session.spec.group = ring }
        guard let ring, session.spec.group == ring, let index = groups.firstIndex(where: { $0.id == ring }) else {
            if !session.isOnBrain { removeFromGroup(session) }
            return
        }
        groups[index].members.removeAll { $0 == session.id }
        groupsChanged()
    }

    /// A later turn, a promotion or a held message invalidates the old sleep timer.
    func scheduleHelperSleep(_ child: TerminalSession) {
        guard child.spec.isUnderLead, child.spec.delegatedBy?.reported == true, !child.spec.isCloud,
              !child.isAsleep, child.delegatedReport.awaitingDelivery == nil else { return }
        let turn = child.turnLog.number
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak child] in
            guard let self, let child else { return }
            self.sleepReportedHelper(child, turn: turn)
        }
    }

    func sleepReportedHelper(_ child: TerminalSession, turn: Int) {
        // Not under the owner's hands. The rule for idle terminals takes that one later.
        guard child.spec.isUnderLead, child.id != selectedID, child.spec.delegatedBy?.reported == true, child.turnLog.number == turn,
              child.turnLog.isQuiet, !child.turnLog.running, !child.submitInFlight, !child.signInNeeded,
              sessions.contains(where: { $0 === child }) else { return }
        sleep(child)
    }
}
