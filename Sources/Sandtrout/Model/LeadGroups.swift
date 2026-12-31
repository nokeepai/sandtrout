import Foundation

/// A group an agent leads: it made it for its own helpers. They stay under it in the sidebar until the
/// group is opened, and count as members for messages, status and limits either way.
extension SessionStore {
    /// The helpers started into it, a helper's own helpers included. One with a terminal is among the
    /// members too.
    func helpers(in group: SessionGroup) -> [TerminalSession] {
        sessions.filter { $0.spec.isRingHelper && $0.spec.group == group.id && ($0.spec.isSubagent || group.members.contains($0.id)) }
    }

    func everyone(in group: SessionGroup) -> [TerminalSession] {
        members(of: group) + helpers(in: group).filter(\.spec.isSubagent)
    }

    /// Naib stands outside the groups it leads: it has no card and no tile there.
    func isLedByNaib(_ group: SessionGroup) -> Bool {
        group.lead.map { lead in sessions.contains { $0.id == lead && $0.isNaib } } ?? false
    }

    private func isHelper(_ agent: TerminalSession) -> Bool {
        agent.spec.isSubagent || (agent.spec.isRingHelper && group(of: agent)?.id == agent.spec.group)
    }

    func ledGroup(of agent: TerminalSession) -> SessionGroup? { groups.first { $0.lead == agent.id } }

    /// Where helpers go that `agent` starts without naming a group. An agent the user put beside
    /// another lead starts its own as before: they aren't that lead's.
    func groupOfHelpers(startedBy agent: TerminalSession) -> SessionGroup? {
        isHelper(agent) ? group(of: agent).flatMap { $0.lead == nil ? nil : $0 } : ledGroup(of: agent)
    }

    /// Why `agent` can't start helpers in a group called `name`, or nil when it can. It leads one
    /// group at most, and never takes over one that somebody else made.
    func leadRefusal(_ name: String, for agent: TerminalSession) -> String? {
        guard SessionGroup.address(name).count > 1 else { return "say the ring's name" }
        if let paused = group(of: agent).flatMap(pauseRefusal) { return paused }
        if isHelper(agent) {
            guard let own = group(of: agent) else { return "a helper starts no ring. Start your helpers without one" }
            return own.address == SessionGroup.address(name) ? nil : "your helpers join your own ring, \(own.address)"
        }
        if let led = ledGroup(of: agent) {
            return led.address == SessionGroup.address(name) ? nil : "you lead \(led.address) already, and a maker leads one ring. Use that name"
        }
        if let mine = group(of: agent) { return "the user put you in \(mine.address), so you can't start another ring. Start your helpers without one" }
        guard group(named: name) == nil else { return "you can't use \(SessionGroup.address(name)). Use another name" }
        return nil
    }

    /// The group its helpers go in, made on its first use. Called once the start is allowed.
    func groupLed(by agent: TerminalSession, named name: String) -> SessionGroup? {
        guard leadRefusal(name, for: agent) == nil else { return nil }
        if let own = group(of: agent) { return own }
        guard let made = createGroup(name, of: [agent]), let index = groups.firstIndex(where: { $0.id == made.id }) else { return nil }
        groups[index].lead = agent.id
        groupsChanged()
        return groups[index]
    }
}
