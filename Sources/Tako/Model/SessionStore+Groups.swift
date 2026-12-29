import Foundation

/// One thing said to a whole group, kept for the Group tab and for agents that join later.
struct GroupMessage: Codable, Equatable, Identifiable {
    var id = UUID()
    /// The label of the agent that wrote it; nil is the user.
    var from: String?
    var text: String
    var date = Date()
    /// Members it couldn't be sent to.
    var missed: [String]?
}

/// Agents working on one thing: their cards sit together in the sidebar, the canvas can show only
/// them, and a message to "#name" reaches all of them.
struct SessionGroup: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    /// In the order their cards and tiles have. A session is in one group at most.
    var members: [UUID]
    var messages: [GroupMessage] = []

    static let messagesKept = 200
    /// Stands for the sessions in no group where a tile arrangement is kept.
    static let none = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    /// The same for groups and the rest together.
    static let everyone = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    /// How agents and Sumi write to it. No label can start with "#".
    var address: String { Self.address(name) }

    static func address(_ name: String) -> String {
        "#" + normalizeLabel(name.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines)))
    }
}

/// Where a group as a whole stands; the strongest of its members' states.
enum GroupPhase: Equatable {
    case needsYou(Int), failed(Int), working(Int), done, ready

    var text: String {
        switch self {
        case .needsYou(let count): return count == 1 ? "Needs you" : "\(count) need you"
        case .failed(let count): return count == 1 ? "Failed" : "\(count) failed"
        case .working(let count): return "\(count) working"
        case .done: return "All done"
        case .ready: return "Ready"
        }
    }
}

extension SessionStore {
    var groupsFile: URL { stateDirectory.appendingPathComponent("groups.json") }

    // MARK: - Lookup

    /// Groups with someone in them now. During a restart members come back one by one.
    var liveGroups: [SessionGroup] { groups.filter { !members(of: $0).isEmpty } }
    var openGroup: SessionGroup? { groups.first { $0.id == openGroupID } }

    func members(of group: SessionGroup) -> [TerminalSession] {
        group.members.compactMap { id in sessions.first { $0.id == id } }
    }

    /// The group a session is in. What an agent owns (its browser, its dev server) goes with it.
    func group(of session: TerminalSession) -> SessionGroup? {
        let ids = [session.id, session.spec.owner, session.spec.chromeHelperFor].compactMap { $0 }
        return groups.first { group in ids.contains { group.members.contains($0) } }
    }

    /// "#research", "research" or "Research".
    func group(named name: String) -> SessionGroup? {
        let address = SessionGroup.address(name)
        return liveGroups.first { $0.address == address }
    }

    static func canGroup(_ session: TerminalSession) -> Bool {
        session.kind.isAgent && !session.isSumi && !session.isChromeHelper && !session.spec.isSubagent
    }

    // MARK: - Forming and dismantling

    /// Agents already in another group move to this one. Nil when none of them can be grouped.
    @discardableResult
    func createGroup(_ name: String? = nil, of sessions: [TerminalSession]) -> SessionGroup? {
        let sessions = sessions.filter(Self.canGroup)
        guard let first = sessions.first else { return nil }
        let group = SessionGroup(name: freeGroupName(name ?? first.git?.project ?? "Group"), members: [])
        groups.append(group)
        sessions.forEach { add($0, to: group.id) }
        return self.groups.first { $0.id == group.id }
    }

    func add(_ session: TerminalSession, to id: UUID) {
        guard Self.canGroup(session), let index = groups.firstIndex(where: { $0.id == id }),
              !groups[index].members.contains(session.id) else { return }
        for other in groups.indices { groups[other].members.removeAll { $0 == session.id } }
        groups[index].members.append(session.id)
        groupsChanged()
    }

    func removeFromGroup(_ session: TerminalSession) {
        guard groups.contains(where: { $0.members.contains(session.id) }) else { return }
        for index in groups.indices { groups[index].members.removeAll { $0 == session.id } }
        groupsChanged()
    }

    /// Takes the group apart. Its sessions keep running, back under their projects.
    func ungroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        groupsChanged()
    }

    func renameGroup(_ id: UUID, to name: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }), SessionGroup.address(name).count > 1 else { return }
        groups[index].name = freeGroupName(name, except: id)
        groupsChanged()
    }

    /// Two groups never share an address.
    private func freeGroupName(_ raw: String, except id: UUID? = nil) -> String {
        let base = String(raw.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines)).prefix(40))
        let taken = Set(groups.filter { $0.id != id }.map(\.address))
        guard taken.contains(SessionGroup.address(base)) else { return base }
        return (2...).lazy.map { "\(base) \($0)" }.first { !taken.contains(SessionGroup.address($0)) } ?? base
    }

    /// Someone joined or left: groups nobody is left in go, and the canvas and the file follow.
    func groupsChanged() {
        for group in groups where group.members.isEmpty { LayoutTreeStore.forget(group: group.id) }
        groups.removeAll(where: \.members.isEmpty)
        let hadBeside = !besideIDs.isEmpty
        besideIDs.removeAll { id in id != SessionGroup.none && !groups.contains { $0.id == id } }
        if hadBeside, openGroupID == nil, besideIDs.isEmpty { restoreLayout() }
        if openGroupID != nil, openGroup == nil {
            if besideIDs.isEmpty || besideIDs == [SessionGroup.none] { leaveGroup() } else { show(besideIDs) }
        }
        // What is selected left the open group: its next in front takes over.
        if let open = openGroup, let selected, !selected.isDetached, !isInView(selected) {
            if let next = cardOrder(of: open).last(where: { !$0.isDetached }) { select(next) } else { leaveGroup() }
        } else if let selected, !selected.isDetached, !isInView(selected), let own = group(of: selected) {
            // What is selected was just grouped: the canvas goes with it.
            turnTo(own)
        }
        // Never takes the keyboard: Sumi or ht may be the one changing groups.
        onStatusChange?()
        saveGroups()
    }

    // MARK: - On the canvas

    /// Shows only this group. Members parked on the shelf come back, as choosing one would do.
    func open(_ group: SessionGroup, selecting chosen: TerminalSession? = nil) {
        let members = members(of: group)
        guard let first = chosen ?? cardOrder(of: group).last else { return }
        for member in members where member.isMinimized { member.spec.minimized = nil }
        turnTo(group)
        persist()
        select(first)
    }

    private func turnTo(_ group: SessionGroup) {
        if openGroupID == nil, besideIDs.isEmpty { layoutBeforeGroup = layoutBeforeZoom ?? layout }
        show([group.id])
        showsAll = false
        layoutBeforeZoom = nil
        layout = .grid
        inspectorTab = .group
    }

    /// Groups and the sessions in none, side by side.
    func showAll() {
        leaveGroup()
        showsAll = true
    }

    private func show(_ ids: [UUID]) {
        openGroupID = ids.first == SessionGroup.none ? nil : ids.first
        besideIDs = Array(ids.dropFirst())
    }

    /// Puts a group (or, with `SessionGroup.none`, the sessions in none) beside what the canvas
    /// shows, or takes it away again. The last one stays.
    func toggleBeside(_ id: UUID) {
        let before = layoutBeforeGroup ?? layoutBeforeZoom ?? layout
        var ids = showsAll ? [] : groupsInView
        if let index = ids.firstIndex(of: id) {
            ids.remove(at: index)
            // Something has to stay on screen.
            guard ids.contains(where: { id in sessions.contains { (group(of: $0)?.id ?? SessionGroup.none) == id && fitsCanvas($0) } }) else { return }
        } else {
            ids.append(id)
            for session in groups.first(where: { $0.id == id }).map(members) ?? [] where session.isMinimized { session.spec.minimized = nil }
            persist()
        }
        showsAll = false
        if ids == [SessionGroup.none] {
            leaveGroup()
        } else {
            show(ids)
            layoutBeforeGroup = before
            layoutBeforeZoom = nil
            layout = .grid
        }
        if let selected, isInView(selected) { onArrangementChange?(); return }
        let front = openGroup.flatMap { cardOrder(of: $0).last(where: fitsCanvas) }
        if let next = front ?? sessions.last(where: { isInView($0) && fitsCanvas($0) }) {
            select(next)
        } else {
            onArrangementChange?()
        }
    }

    private func fitsCanvas(_ session: TerminalSession) -> Bool {
        session.kind != .server && !session.isSumi && !session.spec.isSubagent && !session.isMinimized && !session.isDetached
    }

    /// The groups the canvas shows, in order; `SessionGroup.none` stands for the sessions in none.
    var groupsInView: [UUID] {
        showsAll ? groups.map(\.id) + [SessionGroup.none] : [openGroupID ?? SessionGroup.none] + besideIDs
    }

    func isInView(_ session: TerminalSession) -> Bool {
        showsAll || groups.isEmpty || groupsInView.contains(group(of: session)?.id ?? SessionGroup.none)
    }

    /// Whose tile arrangement the canvas uses; nil is the one there was before any group.
    /// Groups side by side have one of their own, whichever came first.
    var canvasGroup: UUID? {
        if groups.isEmpty { return nil }
        if showsAll { return SessionGroup.everyone }
        guard !besideIDs.isEmpty else { return openGroupID ?? SessionGroup.none }
        var mixed = [UInt8](repeating: 0xA5, count: 16)
        for id in groupsInView { withUnsafeBytes(of: id.uuid) { for (index, byte) in $0.enumerated() { mixed[index] ^= byte } } }
        return NSUUID(uuidBytes: mixed) as UUID
    }

    /// The areas of a grid that shows more than one group. Empty when there is nothing to tell apart.
    var canvasAreas: [CanvasArea] {
        guard layout == .grid, !groups.isEmpty else { return [] }
        let visible = visibleIDs.compactMap { id in sessions.first { $0.id == id } }
        let areas = groupsInView.map { id in
            CanvasArea(id: id, title: groups.first { $0.id == id }?.name ?? "Independent",
                       tiles: visible.filter { (group(of: $0)?.id ?? SessionGroup.none) == id }.map(\.id))
        }.filter { !$0.tiles.isEmpty }
        return areas.count > 1 ? areas : []
    }

    /// Back to the sessions in no group, in the layout there was before.
    func leaveGroup() {
        guard openGroupID != nil || !besideIDs.isEmpty else { return }
        show([SessionGroup.none])
        restoreLayout()
    }

    private func restoreLayout() {
        if let before = layoutBeforeGroup { layout = before }
        layoutBeforeGroup = nil
        layoutBeforeZoom = nil
    }

    // MARK: - Where it stands

    func phase(of group: SessionGroup) -> GroupPhase {
        let members = members(of: group)
        let waiting = members.filter(waitsOnUser).count
        if waiting > 0 { return .needsYou(waiting) }
        let failed = members.filter {
            switch $0.state {
            case .failed: return true
            case .exited(let code): return code != 0
            default: return false
            }
        }.count
        if failed > 0 { return .failed(failed) }
        let working = members.filter(isBusy).count
        if working > 0 { return .working(working) }
        return members.contains { $0.statusWord == "Done" } ? .done : .ready
    }

    /// It asks the user something, or its Chrome helper or a subagent below it does.
    private func waitsOnUser(_ session: TerminalSession) -> Bool {
        if session.needsUserAttention || session.askedInReply != nil { return true }
        return sessions.contains { asking in
            guard asking.needsUserAttention else { return false }
            if asking.spec.chromeHelperFor == session.id { return true }
            var current = asking
            for _ in 0..<Delegator.deepest {
                guard current.spec.isSubagent, let id = current.spec.delegatedBy?.session else { return false }
                if id == session.id { return true }
                guard let parent = sessions.first(where: { $0.id == id }) else { return false }
                current = parent
            }
            return false
        }
    }

    private func isBusy(_ session: TerminalSession) -> Bool {
        if session.isAsleep { return false }
        switch session.state {
        case .working, .starting, .running, .needsInput: return true
        case .idle: return !session.runningSubagents.isEmpty || !session.queue.isEmpty || ownJob(session) != nil
        case .failed, .exited: return false
        }
    }

    /// Bottom of the deck last: the card in front. That is whoever has waited on the user longest,
    /// else the selected member, else the last. The others keep their order behind it.
    func cardOrder(of group: SessionGroup) -> [TerminalSession] {
        let members = members(of: group)
        let front = members.filter(waitsOnUser).min { $0.stateChangedAt < $1.stateChangedAt }
            ?? members.first { $0.id == selectedID } ?? members.last
        return members.filter { $0.id != front?.id } + [front].compactMap { $0 }
    }

    /// `session` was the last of its group to finish. A group of one has nothing to add to it.
    func finishedGroup(_ session: TerminalSession) -> SessionGroup? {
        guard session.state == .idle, let group = groups.first(where: { $0.members.contains(session.id) }),
              members(of: group).count > 1, phase(of: group) == .done else { return nil }
        return group
    }

    /// One banner for the group instead of the last agent's own; on the phone, Sumi says it.
    func announceFinish(of group: SessionGroup, last session: TerminalSession) {
        let labels = members(of: group).map { "@" + $0.label }.joined(separator: ", ")
        if !userIsLooking(at: session) { session.unread = true }
        notifier.post(session: session, title: "\(group.name): all done", body: labels, foreground: false, kind: .finished)
        tellSumi(finished: group, last: session)
    }

    func tellSumi(finished group: SessionGroup, last session: TerminalSession) {
        guard sumi != nil, isPhoneModeOn else { return }
        let labels = members(of: group).map { "@" + $0.label }.joined(separator: ", ")
        addToSumiDigest(SumiEvent(label: session.label, kind: .group("group \(group.address): all done (\(labels))")))
    }

    /// In Phone Mode, a grouped agent's turn that ended on a question in plain words.
    func groupQuestion(_ session: TerminalSession, from previous: AgentState) -> SumiEvent? {
        guard isPhoneModeOn, previous == .working, let question = session.askedInReply,
              let group = groups.first(where: { $0.members.contains(session.id) }) else { return nil }
        return SumiEvent(label: session.label, kind: .group(
            "@\(session.label) in group \(group.address) asks: \(Self.clip(singleLine(question), 400)) (relay it, and send_message the answer)"))
    }

    // MARK: - Talking

    /// The user's words to every member. Each gets them after its current turn.
    /// Returns who didn't get it, or nil when there was nothing to send.
    @discardableResult
    func sayToGroup(_ id: UUID, _ raw: String) -> [String]? {
        let text = sanitizeMessage(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let group = groups.first(where: { $0.id == id }) else { return nil }
        let members = members(of: group)
        let everyone = members.map { "@" + $0.label }.joined(separator: ", ")
        let missed = members.filter {
            // One on a cloud box isn't told who runs on this Mac.
            let place = "To all of group \(group.address)" + ($0.spec.isCloud ? "" : ": \(everyone)")
            return $0.sendFollowUp("(\(place)) \(text)", now: false)?.accepted != true
        }.map(\.label)
        note(GroupMessage(text: text, missed: missed.isEmpty ? nil : missed), in: id)
        return missed
    }

    func note(_ message: GroupMessage, in id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].messages = Array((groups[index].messages + [message]).suffix(SessionGroup.messagesKept))
        saveGroups()
    }

    /// The last messages, for an agent that reads "#research". One line each, so no text can pass
    /// as another's message.
    func groupFeed(_ group: SessionGroup, last count: Int) -> String {
        let head = describe(group)
        let lines = group.messages.suffix(count).map { message in
            "[\(message.date.formatted(date: .omitted, time: .shortened))] \(message.from.map { "@" + $0 } ?? "the user"): \(singleLine(message.text))"
        }
        return head + "\n" + (lines.isEmpty ? "No messages yet." : lines.joined(separator: "\n"))
    }

    func describe(_ group: SessionGroup) -> String {
        let who = members(of: group).map { member in
            "@\(member.label) (\(member.askedInReply.map { "asked: " + Self.clip($0, 160) } ?? member.statusWord.lowercased()))"
        }
        return "\(group.address): \(phase(of: group).text) · " + who.joined(separator: ", ")
    }

    // MARK: - Sumi's group tool

    func groupCommand(_ args: [String: Any]) -> Result<String, PlanError> {
        let action = args["action"] as? String ?? "list"
        let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if action == "list" {
            return .success(liveGroups.isEmpty ? "No groups." : liveGroups.map(describe).joined(separator: "\n"))
        }
        if action == "show_all" {
            setLayout(.grid)
            return .success("showing every session in the grid")
        }
        let (named, unknown) = sessions(matching: args["terminals"] as? [String] ?? [])
        guard unknown.isEmpty else { return .failure(PlanError("no terminal named \(unknown.joined(separator: ", ")); nothing changed")) }
        if let not = named.first(where: { !Self.canGroup($0) }) { return .failure(PlanError("@\(not.label) isn't an agent; only agents go in groups")) }
        if action == "create" {
            guard SessionGroup.address(name).count > 1 else { return .failure(PlanError("say the group's name")) }
            guard group(named: name) == nil else { return .failure(PlanError("\(SessionGroup.address(name)) exists already; use add")) }
            guard let made = createGroup(name, of: named) else { return .failure(PlanError("say which terminals go in it")) }
            return .success(describe(made))
        }
        if action == "remove" {
            guard !named.isEmpty else { return .failure(PlanError("say which terminals leave their group")) }
            named.forEach(removeFromGroup)
            return .success("out of their group, still running: " + named.map { "@" + $0.label }.joined(separator: ", "))
        }
        guard let group = group(named: name) else {
            return .failure(PlanError("no group named \(name). Groups: " + (liveGroups.isEmpty ? "none" : liveGroups.map(\.address).joined(separator: ", "))))
        }
        switch action {
        case "add":
            guard !named.isEmpty else { return .failure(PlanError("say which terminals to add")) }
            named.forEach { add($0, to: group.id) }
        case "rename":
            guard let new = args["new_name"] as? String, SessionGroup.address(new).count > 1 else { return .failure(PlanError("say new_name")) }
            renameGroup(group.id, to: new)
        case "open":
            var others: [UUID] = []
            for name in args["beside"] as? [String] ?? [] {
                if name == "ungrouped" { others.append(SessionGroup.none); continue }
                guard let other = self.group(named: name) else { return .failure(PlanError("no group named \(name); nothing changed")) }
                others.append(other.id)
            }
            open(group)
            for id in others where !groupsInView.contains(id) { toggleBeside(id) }
        case "ungroup":
            ungroup(group.id)
            return .success("\(group.address) taken apart; its sessions keep running")
        default:
            return .failure(PlanError("action must be list, create, add, remove, rename, open, show_all or ungroup"))
        }
        return .success(groups.first { $0.id == group.id }.map(describe) ?? "done")
    }

    // MARK: - On disk

    func loadGroups() {
        let saved = SavedListFile.read(groupsFile, as: SessionGroup.self)
        unreadableGroups = saved.unreadable
        groups = saved.entries
        if saved.missing > 0 {
            do { try SavedListFile.backUp(groupsFile, tag: "unreadable") } catch {
                EventLog.record("error", "couldn't back up \(groupsFile.lastPathComponent): \(error)")
            }
        }
        // A session this build can't read may still be a member.
        guard !restoration.hidesSessions else { return }
        let known = Set(knownSpecs.map(\.id))
        for index in groups.indices { groups[index].members.removeAll { !known.contains($0) } }
        groups.removeAll(where: \.members.isEmpty)
    }

    private func saveGroups() {
        guard mayPersist else { return }
        let groups = groups, unreadable = unreadableGroups, url = groupsFile
        Self.persistQueue.async {
            do {
                try SavedListFile.encode(groups, unreadable: unreadable, pretty: true).write(to: url, options: .atomic)
            } catch {
                EventLog.record("error", "couldn't save \(url.lastPathComponent): \(error)")
            }
        }
    }
}

extension TerminalSession {
    /// The question its closing message ends on. An agent that asks in plain words ends its turn
    /// like one that is done, and a group must not turn green over it. Nil once the user answers,
    /// which starts a new turn, or says it needs no answer.
    var askedInReply: String? {
        guard state == .idle, settledReply != replyCount, runningSubagents.isEmpty, let lastReply else { return nil }
        return Self.closingQuestion(lastReply)
    }

    static func closingQuestion(_ reply: String) -> String? {
        let last = reply.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let line = last.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "*_#>`\"') ").union(.whitespaces)) } ?? ""
        return line.hasSuffix("?") ? line : nil
    }
}
