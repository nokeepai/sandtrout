import Foundation

/// What a lead's helpers have cost, as far as their CLIs say. Codex and agy give no price, so those
/// are counted apart and never guessed.
struct GroupSpend: Equatable {
    var dollars: Double = 0
    var unknown = 0

    var words: String {
        let missing = unknown == 0 ? nil : "\(unknown) helper\(unknown == 1 ? "" : "s") with unknown cost"
        guard dollars > 0 || missing == nil else { return missing ?? "" }
        return [CloudSettings.dollars(dollars), missing].compactMap { $0 }.joined(separator: " + ")
    }
}

extension SessionStore {
    /// What a lead's helpers may cost before Sandtrout pauses them and asks.
    static let usualGroupDollars = 20.0

    func spend(of group: SessionGroup) -> GroupSpend {
        var spend = GroupSpend(dollars: group.closedDollars ?? 0, unknown: group.closedUnknown ?? 0)
        for helper in helpers(in: group) {
            if let cost = helper.usage.costUSD { spend.dollars += cost } else if helper.turnLog.number > 0 { spend.unknown += 1 }
        }
        return spend
    }

    /// For the question that starts it, when the group may not exist yet.
    func groupTerms(_ name: String, of lead: TerminalSession) -> (name: String, limit: Double) {
        let group = groups.first { $0.lead == lead.id }
        return (group?.address.trimmingCharacters(in: CharacterSet(charactersIn: "#")) ?? normalizeLabel(name), group.map(limit) ?? Self.usualGroupDollars)
    }

    func limit(of group: SessionGroup) -> Double { group.dollarLimit ?? Self.usualGroupDollars }

    /// A closed helper's cost still counts.
    func keepSpend(of helper: TerminalSession) {
        guard helper.spec.isRingHelper, let id = helper.spec.group, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        if let cost = helper.usage.costUSD { groups[index].closedDollars = (groups[index].closedDollars ?? 0) + cost }
        else if helper.turnLog.number > 0 { groups[index].closedUnknown = (groups[index].closedUnknown ?? 0) + 1 }
    }

    /// Called when a helper reports its cost.
    func checkGroupLimit(after helper: TerminalSession) {
        guard helper.spec.isRingHelper, let group = group(of: helper), group.lead != nil else { return }
        if group.isPaused == true { return holdIfPaused(helper) }
        if spend(of: group).dollars >= limit(of: group) { pause(group) }
    }

    /// Why no helper can join now, or nil.
    func pauseRefusal(_ group: SessionGroup) -> String? {
        guard group.isPaused == true else { return nil }
        if group.isOnBrain == true { return "\(group.address) is paused\(pauseReason(group).map { ": " + $0 } ?? ""). Only the user lets it go on" }
        return "\(group.address) is paused: its helpers reached the \(CloudSettings.dollars(limit(of: group))) limit. The user has been asked; wait for them"
    }

    /// Stops a helper that works while its group is paused: one that was starting then, waited for an
    /// answer, or was written to since. Only those cut off are told to go on later.
    func holdIfPaused(_ helper: TerminalSession) {
        guard !helper.isOnBrain else { return }
        guard helper.spec.isRingHelper, helper.state == .working, let id = group(of: helper)?.id,
              let index = groups.firstIndex(where: { $0.id == id }), groups[index].isPaused == true,
              helper.heldTurn != helper.turnLog.number, helper.stopSubagent().ok else { return }
        helper.heldTurn = helper.turnLog.number
        guard groups[index].stopped?.contains(helper.id) != true else { return }
        groups[index].stopped = (groups[index].stopped ?? []) + [helper.id]
        groupsChanged()
    }

    private func pause(_ group: SessionGroup) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index].isPaused = true
        groupsChanged()
        helpers(in: group).forEach(holdIfPaused)
        let more = limit(of: group) + Self.usualGroupDollars
        let lead = sessions.first { $0.id == group.lead }
        lead?.postLater(sandtroutNotePrefix + "\(group.address) is paused: its helpers reached their usage limit. Sandtrout asked the user; start no others until you hear.", from: nil)
        askUserForEach("\(group.address) reached its usage limit",
                       "Its helpers have cost \(spend(of: group).words), and the limit was \(CloudSettings.dollars(limit(of: group))). They are paused, and their work is kept.\n\n"
                           + "Allow lets them go on up to \(CloudSettings.dollars(more)).",
                       key: "group-limit|\(group.id)", call: nil, declined: "the user didn't raise the limit", unanswered: "The ring stays paused") { [self] refusal in
            guard refusal == nil else {
                lead?.postLater(sandtroutNotePrefix + "\(group.address) stays paused. Finish with what its helpers have done.", from: nil)
                return
            }
            goOn(group.id, upTo: more)
        }
    }

    /// Also from the group's menu, when the question went unanswered.
    func goOn(_ id: UUID, upTo dollars: Double) {
        if let group = brainGroup(id) { return askBrain(.unpauseGroup(group), "The ring still waits.") }
        guard let index = groups.firstIndex(where: { $0.id == id }), groups[index].isPaused == true else { return }
        let stopped = groups[index].stopped ?? []
        groups[index].stopped = nil
        groups[index].dollarLimit = dollars
        groups[index].isPaused = nil
        groupsChanged()
        let group = groups[index]
        for helper in helpers(in: group) where stopped.contains(helper.id) {
            helper.postLater(sandtroutNotePrefix + "the user raised the limit. Go on where you stopped.", from: nil)
        }
        sessions.first { $0.id == group.lead }?.postLater(sandtroutNotePrefix + "\(group.address) goes on: the user raised its limit to \(CloudSettings.dollars(dollars)).", from: nil)
    }

    // MARK: - Groups of the service

    /// "Paused at limit" is this Mac's: the service pauses for other reasons. Nil: it isn't paused.
    func pauseTitle(_ group: SessionGroup) -> String? {
        guard group.isPaused == true else { return nil }
        return group.isOnBrain == true ? "Paused" : "Paused at limit"
    }

    /// Why the service paused it. Nil: nobody said.
    func pauseReason(_ group: SessionGroup) -> String? {
        guard group.isPaused == true, let id = brainGroup(group.id) else { return nil }
        return brain?.session.state.groups[id]?.pausedReason.map(BrainWords.clean).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Why the owner can't pause it or let it go on now, or nil.
    func pauseChangeRefusal(_ group: SessionGroup) -> String? {
        guard let brain, brainGroup(group.id) != nil else { return "Your server no longer has this ring." }
        return brain.session.isLive ? nil : BrainWords.unreachable(brain.status)
    }

    func setPaused(_ group: SessionGroup, _ paused: Bool) {
        guard let id = brainGroup(group.id) else { return }
        askBrain(paused ? .pauseGroup(id) : .unpauseGroup(id), paused ? "\(group.address) wasn't paused." : "\(group.address) still waits.")
    }
}

enum GroupPause {
    static let help = "Its makers get no messages from each other and start no helpers until you continue it. What they do now goes on, and your own messages still arrive."
    static let continueHelp = "Messages that waited are delivered, and its makers may start helpers again."
}
