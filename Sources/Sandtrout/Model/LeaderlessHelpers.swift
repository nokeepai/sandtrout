import Foundation

/// What becomes of helpers whose lead stopped. They finish their task unless the user says
/// otherwise; only who hears the result changes.
enum HelpersHeir: Equatable { case user, naib }

extension SessionStore {
    /// `lead` exited or closed. With the user away Naib takes its helpers over at once.
    func leadStopped(_ lead: TerminalSession) {
        let working = busyHelpers(of: lead)
        guard !lead.isNaib, !working.isEmpty, helpersHeirs[lead.id] == nil else { return }
        let toNaib = isPhoneModeOn && naib != nil
        helpersHeirs[lead.id] = toNaib ? .naib : .user
        let labels = working.compactMap { id in sessions.first { $0.id == id } }.map { "@" + $0.label }.joined(separator: ", ")
        guard toNaib else { return }
        addToNaibDigest(NaibEvent(label: lead.label, kind: .group("@\(lead.label) stopped while its helpers still work (\(labels)). They finish, and their results come to you")))
    }

    /// The user's choice in the sidebar.
    func handHelpersToNaib(of lead: UUID) {
        guard naib != nil else { return }
        helpersHeirs[lead] = .naib
        let labels = helpersLeft(by: lead).map { "@" + $0.label }.joined(separator: ", ")
        addToNaibDigest(NaibEvent(label: "helpers", kind: .group("the user handed you the helpers of a maker that stopped: \(labels). Their results come to you")))
        objectWillChange.send()
    }

    /// Interrupts their turns. Their terminals and files stay.
    func stopHelpers(of lead: UUID) {
        queuedHelpers.removeAll { $0.delegatedBy?.session == lead }
        for helper in helpersLeft(by: lead) {
            if helper.state == .starting { helper.stopWhenUp = true } else if helper.state == .working { _ = helper.stopSubagent() }
        }
        objectWillChange.send()
    }

    /// `stopHelpers` came while it was starting.
    func stopIfCancelled(_ helper: TerminalSession) {
        guard helper.stopWhenUp, helper.state == .working, helper.stopSubagent().ok else { return }
        helper.stopWhenUp = false
    }

    /// The helpers of a lead that is gone, their own helpers included, also those with a tile in its ring.
    func helpersLeft(by lead: UUID) -> [TerminalSession] {
        let own = sessions.filter { $0.spec.isUnderLead && $0.spec.delegatedBy?.session == lead }
        let ids = Set(own.map(\.id))
        return own + sessions.filter { $0.spec.isUnderLead && $0.spec.delegatedBy.map { ids.contains($0.session) } == true }
    }

    /// A result whose lead can't read it any more: it is never just dropped.
    func reportToHeir(_ child: TerminalSession, _ result: TurnResult, lead: Delegator, text: String) {
        EventLog.record("message", session: child.label, "result of a helper whose lead @\(lead.label) stopped", fields: ["outcome": "handed over", "final": true])
        child.record(.note, "@\(lead.label), which asked for this, had stopped")
        if naib != nil, helpersHeirs[lead.session] == .naib || isPhoneModeOn {
            let clipped = Self.clip(singleLine(sanitizeMessage(text)), 1_500)
            return addToNaibDigest(NaibEvent(label: child.label, kind: .group("@\(child.label), a helper of @\(lead.label) which stopped, reports: \(clipped)")))
        }
        let isDone = result.status == .finished
        _ = notifier.post(session: child, title: "@\(child.label) \(isDone ? "finished" : result.status.words)",
                          body: "Its lead @\(lead.label) had stopped. " + (summarize(result.reply ?? result.reason ?? "") ?? ""), foreground: true,
                          kind: isDone ? .finished : .failed)
    }
}
