import Foundation

/// Which agent of the service a session shows. Never saved: the service says which agents there are.
struct BrainSeat: Equatable {
    /// Its id there. Nil: it was never started, and the card says why.
    var agent: String?
    var tmux: String?
}

/// Whether new agents may start on this Mac at all. The one place that decides it.
enum MacAgents {
    static let key = "runAgentsOnThisMac"
    /// Whether a server is saved in Settings, reachable or not. Tests put their own answer here.
    nonisolated(unsafe) static var hasServer: @Sendable () -> Bool = { DedicatedHost.isSaved() }

    /// Without a server they always may, so that a first agent starts without any setting. With one, the
    /// owner's switch says it. Off: new agents start on the server. On brings the choice of place back.
    static var areOn: Bool { allowed(by: isSwitchedOn) }

    /// The same for a view, which follows the switch by itself.
    static func allowed(by isSwitchedOn: Bool) -> Bool { isSwitchedOn || !hasServer() }

    /// The switch as the owner left it. Nothing else changes it, also not saving a server.
    static var isSwitchedOn: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// How to start on this Mac instead. Where the Mac is allowed (always, without a server), only the maker's
    /// or the project's own setting sends work away, and the switch in Settings would change nothing.
    static var offer: String {
        areOn ? "To start new makers on this Mac, choose “This Mac” under Runs on, or turn off “Run new makers in the cloud” in the Run menu."
            : "To start makers here meanwhile, turn on “Run makers on this Mac” in Settings › Your server."
    }
}

/// What the store still has to do with agents of the service.
struct BrainDesk {
    /// Started, and not heard of yet as an agent.
    var arrivals: [String: [CheckedContinuation<TerminalSession?, Never>]] = [:]
    /// Closed by the owner while running: they go once they have stopped.
    var closing: Set<String> = []
    /// Restarted while running: they go on once they have stopped.
    var resuming: Set<String> = []
    /// Messages handed over, by the id they have there, until they are over.
    var sent: [String: (message: AgentMessage, to: UUID, isDelivered: Bool)] = [:]
    /// Asked for, and no answer yet: saved, in case Sandtrout quits first.
    var starting: [UUID: LaunchSpec] = [:]
    /// The last stop the owner asked for, by agent.
    var stops: [String: TurnStopMark] = [:]
    /// Taken off the list right now.
    var leaving: Set<UUID> = []
    /// Notes the owner has begun, by board.
    var noteDrafts: [String: String] = [:]
    let work = BrainWorkWatch()
}

/// What is looked up for every agent while the store follows the records, gathered once: searched
/// for each time, a thousand agents would mean a million looks at every change.
@MainActor
private struct BrainLookup {
    /// The first group that has the agent, and the request it is held by, by agent.
    let groups: [String: String]
    let requests: [String: BrainApproval]
    private var cards: [String: TerminalSession] = [:]
    private var counted = 0

    init(_ state: BrainState) {
        var groups: [String: String] = [:], requests: [String: BrainApproval] = [:]
        for group in state.groups.values { for member in group.members where groups[member] == nil { groups[member] = group.id } }
        for request in state.openApprovals where request.holdsAgent {
            if let agent = request.agentID, requests[agent] == nil { requests[agent] = request }
        }
        (self.groups, self.requests) = (groups, requests)
    }

    /// Showing one agent can add or remove cards, also through a change that arrives meanwhile. An
    /// old list would then make a second card for the same agent.
    mutating func card(_ agent: String, in sessions: [TerminalSession]) -> TerminalSession? {
        if sessions.count != counted {
            cards = Dictionary(sessions.compactMap { session in session.spec.brain?.agent.map { ($0, session) } }, uniquingKeysWith: { first, _ in first })
            counted = sessions.count
        }
        return cards[agent]
    }

    mutating func added(_ session: TerminalSession, as agent: String, in sessions: [TerminalSession]) {
        guard sessions.count == counted + 1 else { return }
        cards[agent] = session
        counted += 1
    }
}

/// Agents the service on the server owns (docs/server-brain.md). The service starts them, delivers
/// their messages, keeps their groups and holds their requests; this shows its records as sessions
/// and passes on what the owner does. Nothing about them is decided or kept here, so the Mac can
/// sleep, quit or lose its connection at any time.
extension SessionStore {
    func followBrain(_ service: BrainService) {
        brain = service
        let reporter = SettingsReporter(service)
        let browser = BrowserOffer(service, doors: .init(isOn: { CloudBrowsers.isOn }, admit: BrowserPass.admit, token: BrowserPass.token, about: BrowserOffer.about))
        let notices = JoinedNotices()
        let mac = MacActions(service) { [weak self] in await self?.actForServer($0, $1, notices: notices) ?? .init(worked: false, text: "Sandtrout is quitting.") }
        let boards = BoardImport(service, folders: { [weak self] in self?.foldersOnMac ?? [] }, tell: { [weak self] in self?.report($0) })
        service.onChange = { [weak self] in
            self?.brainChanged()
            boards.serviceChanged()
            reporter.serviceChanged()
            browser.serviceChanged()
            mac.serviceChanged()
        }
        service.onLostMessage = { [weak self] text, why, mayHaveArrived in
            self?.report(UserFacingError(headline: mayHaveArrived ? "A message may not have arrived." : "A message wasn't delivered.",
                                         detail: why + " The message: " + text))
        }
        brainChanged()
    }

    /// Where agents worked on this Mac, also closed ones.
    private var foldersOnMac: [String] {
        (knownSpecs + recentlyClosed).filter { $0.brain == nil }.flatMap { [$0.cwd, $0.workPath] } + naibBrain.memory.projects.keys
    }

    // MARK: - Starting

    /// New agents run on the server. Those that belong to something on this Mac don't: Naib, a Chrome
    /// helper, a helper or fork of an agent that still runs the old way, and one that is restored.
    func startsOnBrain(_ spec: LaunchSpec, resume: Bool = false) -> Bool {
        guard let brain, brain.isOn, !resume, spec.kind.isAgent, spec.naib != true, spec.chromeHelperFor == nil,
              spec.forkOf == nil, spec.delegatedBy == nil else { return false }
        return !MacAgents.areOn || spec.cloud == true
    }

    /// With the service off, a new agent still goes to the server, the old way.
    func keptOffMac(_ spec: LaunchSpec, resume: Bool) -> LaunchSpec {
        guard brain != nil, !MacAgents.areOn, !resume, spec.kind.isAgent, spec.naib != true, spec.chromeHelperFor == nil,
              spec.forkOf == nil, spec.delegatedBy == nil else { return spec }
        var spec = spec
        spec.cloud = true
        return spec
    }

    /// With this Mac allowed, the project's setting says where an agent without a place runs.
    func placed(_ spec: LaunchSpec, resume: Bool) async -> LaunchSpec {
        guard brain?.isOn == true, MacAgents.areOn, !resume, spec.kind.isAgent, spec.naib != true, spec.cloud == nil,
              spec.forkOf == nil, spec.delegatedBy == nil else { return keptOffMac(spec, resume: resume) }
        var spec = spec
        let folder = spec.cwd
        spec.cloud = await Task.detached { CloudSettings.isCloud(folder: folder) }.value
        return spec
    }

    /// Starts it on the server. When that fails, a card says why and keeps the task: Restart tries
    /// again. Nothing starts on this Mac instead.
    func launchOnBrain(_ spec: LaunchSpec, select: Bool, worktree: Bool, isolate: Bool, task: String?) async -> TerminalSession {
        var spec = spec
        spec.wantsWorktree = worktree || isolate
        switch await startOnBrain(spec, worktree: worktree || isolate, needsWorktree: false, task: task) {
        case .success(let (session, hasWorktree)):
            if worktree, !hasWorktree {
                report(UserFacingError(headline: "Worktree not created.", detail: "The folder on your server isn't in a Git repository. @\(session.label) works in the folder itself."))
            }
            if select { self.select(session) }
            return session
        case .failure(let refusal):
            report(UserFacingError(headline: "@\(spec.label) wasn't started.", detail: refusal.why + " " + MacAgents.offer))
            return showUnstarted(spec, why: refusal.why, select: select, task: task)
        }
    }

    func startOnBrain(_ spec: LaunchSpec, worktree: Bool, needsWorktree: Bool, task: String?) async -> Result<(TerminalSession, hasWorktree: Bool), BrainStartRefusal> {
        guard let brain else { return .failure(.init("There is no server.")) }
        guard brain.session.isLive else { return .failure(.init(BrainWords.unreachable(brain.status))) }
        remember(spec, task: task)
        defer { forgetStarting(spec) }
        let folder = spec.cwd
        let place = await Task.detached { BrainFolder.of(folder) }.value
        guard let names = place.names else {
            return .failure(.init("\(abbreviateHome(folder)) is only on this Mac. Makers on your server work in projects from GitHub or in folders there."))
        }
        let cwd: String
        do {
            switch BrainFolder.read(try await brain.doors.folder(names), name: names["TAKO_NAME"] ?? abbreviateHome(folder)) {
            case .success(let path): cwd = path
            case .failure(let refusal): return .failure(refusal)
            }
        } catch {
            return .failure(.init("Your server can't be reached: " + LinkProblem.withoutAddresses(BoxText.printable("\(error)"))))
        }
        var start = BrainStart(spec, cwd: cwd, task: task.map(sanitizeMessage))
        start.worktree = worktree
        var answer = await brain.ask(.start(start))
        if answer == .noRepository, !needsWorktree {
            start.worktree = false
            answer = await brain.ask(.start(start))
        }
        switch answer {
        case .started(let id):
            guard let session = await arrival(of: id) else { return .failure(.init("It started on your server, but this Mac no longer hears from it.")) }
            settleIn(session, as: spec, task: task)
            return .success((session, start.worktree))
        case .noRepository: return .failure(.init("no worktree was made: the folder on your server isn't in a Git repository"))
        case .refused(let why): return .failure(.init("Your server said no: " + BrainWords.clean(why)))
        case nil: return .failure(.init(BrainWords.unreachable(brain.status)))
        default: return .failure(.init("Your server didn't say whether it started. Look at the list before you try again."))
        }
    }

    /// What only this Mac knows about it.
    private func settleIn(_ session: TerminalSession, as spec: LaunchSpec, task: String?) {
        (session.spec.race, session.spec.options, session.spec.labelSource) = (spec.race, spec.options, spec.labelSource)
        if let task, !task.isEmpty {
            session.spec.memory = SessionMemory(task: String(sanitizeMessage(task).prefix(MessageLimit.characters)))
            session.record(.prompt, task)
        }
        FirstRun.noteAgentStarted()
        recordAgentStart(session, restarted: false)
    }

    func arrival(of id: String) async -> TerminalSession? {
        if let session = brainSession(id) { return session }
        // The service's memory may be replaced in between; nobody waits for that agent forever.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            self?.brainDesk.arrivals.removeValue(forKey: id)?.forEach { $0.resume(returning: nil) }
        }
        return await withCheckedContinuation { brainDesk.arrivals[id, default: []].append($0) }
    }

    private func remember(_ spec: LaunchSpec, task: String?) {
        var kept = spec
        (kept.neverStarted, kept.pendingTask) = (true, task)
        brainDesk.starting[spec.id] = kept
        flushPersist()
    }

    private func forgetStarting(_ spec: LaunchSpec) {
        brainDesk.starting[spec.id] = nil
        persist()
    }

    /// Saved by the last run before the server had it, or before its answer came.
    func bringBackUnstarted(_ saved: LaunchSpec) {
        _ = showUnstarted(saved, why: "Sandtrout quit before your server said that it started. If it isn't in the list, Restart starts it with its task.",
                          select: false, task: saved.pendingTask)
    }

    private func showUnstarted(_ original: LaunchSpec, why: String, select: Bool, task: String?) -> TerminalSession {
        var spec = original
        (spec.cloud, spec.brain, spec.neverStarted) = (true, BrainSeat(), true)
        let session = insertBrainSession(spec, task: task, select: select)
        session.showBrainState(.failed(why), since: nil)
        persist()
        return session
    }

    // MARK: - Showing what the service says

    func brainSession(_ id: String?) -> TerminalSession? {
        guard let id else { return nil }
        return sessions.first { $0.spec.brain?.agent == id }
    }

    /// After every change: sessions, groups and messages follow the records.
    func brainChanged() {
        guard let brain else { return }
        let state = brain.session.state
        if brain.isOn, state.epoch == nil { return showBrainLink() }
        // Of Naib's conversations there only the last one, and only while it is in charge.
        let naib = brain.naibPlace == .mac ? nil : state.naib?.id
        let records = (brain.isOn ? Array(state.agents.values) : []).filter { !$0.isOrganizer || $0.id == naib }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let shown = Set(records.map(\.id))
        for session in sessions {
            guard let id = session.spec.brain?.agent, !shown.contains(id) else { continue }
            letGo(session)
        }
        var lookup = BrainLookup(state)
        for record in records { show(record, in: state, &lookup) }
        let gaveTiles = giveBrainTiles(state, &lookup)
        mirrorBrainGroups(state, &lookup)
        // Laid out only now that each is in its ring, so none passes over another canvas first.
        if gaveTiles { onStatusChange?() }
        showBrainLink()
        followBrainMessages(state)
        settleBrainDesk(records)
        brainDesk.work.follow(records.filter { !$0.isOrganizer }, in: self)
        settleNaibPlace()
    }

    private func show(_ record: BrainAgent, in state: BrainState, _ lookup: inout BrainLookup) {
        guard let kind = SessionKind(rawValue: record.kind), kind.isAgent, let uuid = UUID(uuidString: record.id) else { return }
        // The lookup counts cards, so it misses one that went while another came. Before a new card is
        // made, which is rare, the cards themselves are asked: an agent never gets two.
        let known = lookup.card(record.id, in: sessions) ?? brainSession(record.id)
        var spec = known?.spec ?? LaunchSpec(label: record.label, kind: kind, cwd: record.cwd)
        (spec.id, spec.createdAt, spec.cloud, spec.naib) = (uuid, record.createdAt, true, record.isOrganizer ? true : nil)
        (spec.brain, spec.cwd) = (BrainSeat(agent: record.id, tmux: record.tmux), record.cwd)
        let label = allowedLabel(normalizeLabel(record.label), for: spec)
        if spec.label != label {
            spec.previousLabels = Array(((spec.previousLabels ?? []).filter { $0 != label } + [spec.label]).suffix(8))
            spec.label = label
        }
        if let lead = record.startedBy.flatMap({ state.agents[$0] }), let leadID = UUID(uuidString: lead.id) {
            // Reported: the service itself brings the result to the lead.
            spec.delegatedBy = Delegator(session: leadID, label: lead.label, reported: true, depth: record.depth)
            if spec.show == nil { spec.show = .subagent }
        }
        spec.group = spec.isSubagent ? lookup.groups[record.id].flatMap(UUID.init(uuidString:)) : nil
        if let known {
            if known.spec != spec {
                let renamed = known.label != spec.label, moved = known.spec.brain?.tmux != spec.brain?.tmux
                known.spec = spec
                if moved { known.showNewBrainTerminal() }
                if renamed { onArrangementChange?() }
            }
            known.show(record, waitingFor: lookup.requests[record.id])
        } else {
            let session = insertBrainSession(spec, task: nil, select: false)
            lookup.added(session, as: record.id, in: sessions)
            // Its last words are from before: no news.
            session.lastReply = record.lastReply
            session.show(record, waitingFor: lookup.requests[record.id])
        }
    }

    /// Whoever is in a ring there has a tile and a card of its own, whoever started it. So has a maker
    /// Naib started: Naib has no row to nest it under. Only a lead's helpers outside a ring stay under it.
    private func giveBrainTiles(_ state: BrainState, _ lookup: inout BrainLookup) -> Bool {
        var gave = false
        for record in state.agents.values {
            guard let starter = record.startedBy, lookup.groups[record.id] != nil || state.agents[starter]?.isOrganizer == true,
                  let session = lookup.card(record.id, in: sessions), showWithRing(session) else { continue }
            session.spec.group = nil
            gave = true
        }
        return gave
    }

    /// While the connection is down each card says so, and since when, instead of what was last heard.
    private func showBrainLink() {
        guard let brain else { return }
        let state = brain.session.state
        for session in sessions {
            guard let record = session.spec.brain?.agent.flatMap({ state.agents[$0] }) else { continue }
            let silence: Silence?
            switch brain.status {
            case .connected:
                silence = record.state == .unknown || record.isQuiet
                    ? Silence(lastHeard: record.lastHeard, reason: BrainWords.clean(record.unknownReason ?? "it says it works, but nothing comes from it")) : nil
            case .connecting: silence = session.silence ?? Silence(lastHeard: brain.lastHeard, reason: BrainWords.unreachable(brain.status))
            default: silence = Silence(lastHeard: brain.lastHeard, reason: BrainWords.unreachable(brain.status))
            }
            if session.silence != silence { session.silence = silence }
        }
    }

    private func settleBrainDesk(_ records: [BrainAgent]) {
        for record in records {
            if let waiting = brainDesk.arrivals.removeValue(forKey: record.id) {
                let session = brainSession(record.id)
                waiting.forEach { $0.resume(returning: session) }
            }
            guard record.state == .exited else { continue }
            if brainDesk.closing.remove(record.id) != nil { askBrain(.close(agent: record.id), "@\(record.label) wasn't closed.") }
            if brainDesk.resuming.remove(record.id) != nil { askBrain(.resume(agent: record.id), "@\(record.label) wasn't restarted.") }
        }
        guard brain?.isOn != true else { return }
        let waiting = brainDesk.arrivals.values.flatMap { $0 }
        brainDesk = BrainDesk()
        waiting.forEach { $0.resume(returning: nil) }
    }

    /// The service no longer has it, or no longer runs for this Mac: only the card goes.
    private func letGo(_ session: TerminalSession) {
        brainDesk.leaving.insert(session.id)
        close(session)
        brainDesk.leaving.remove(session.id)
    }

    // MARK: - What the owner does

    /// Passes it on, and says so when it wasn't done.
    /// `undo`: what was planned for afterwards doesn't happen.
    func askBrain(_ kind: BrainCommand.Kind, _ failed: String, undo: @escaping () -> Void = {}) {
        guard let brain else { return }
        Task { @MainActor [weak self] in
            let why: String
            switch await brain.ask(kind) {
            case nil: why = BrainWords.unreachable(brain.status)
            case .refused(let reason)?: why = BrainWords.clean(reason)
            case .unknown?: why = "Your server didn't say whether it was done."
            case .closedKeepingWork(let reason)?:
                self?.report(UserFacingError(headline: "Closed. Its folder stays on your server.", detail: BrainWords.clean(reason)))
                return
            default: return
            }
            undo()
            self?.report(UserFacingError(headline: failed, detail: why))
        }
    }

    /// True when the service has to do it, or nothing is left to do.
    func closesOnBrain(_ session: TerminalSession) -> Bool {
        guard let agent = session.spec.brain?.agent, !brainDesk.leaving.contains(session.id) else { return false }
        if case .exited = session.state {
            askBrain(.close(agent: agent), "@\(session.label) wasn't closed.")
        } else {
            brainDesk.resuming.remove(agent)
            brainDesk.closing.insert(agent)
            askBrain(.stop(agent: agent), "@\(session.label) wasn't closed.") { [weak self] in self?.brainDesk.closing.remove(agent) }
        }
        return true
    }

    func restartOnBrain(_ session: TerminalSession) {
        guard let agent = session.spec.brain?.agent else { return startAgain(session) }
        if case .exited = session.state { return askBrain(.resume(agent: agent), "@\(session.label) wasn't restarted.") }
        brainDesk.closing.remove(agent)
        brainDesk.resuming.insert(agent)
        askBrain(.stop(agent: agent), "@\(session.label) wasn't restarted.") { [weak self] in self?.brainDesk.resuming.remove(agent) }
    }

    /// One that never got to the server, with its task.
    private func startAgain(_ session: TerminalSession) {
        var spec = session.spec
        let task = spec.pendingTask, isSelected = selectedID == session.id, isolates = spec.wantsWorktree ?? true
        // Where it runs is decided again: the owner may have allowed this Mac since.
        (spec.brain, spec.neverStarted, spec.wantsWorktree, spec.cloud, spec.pendingTask, spec.id) = (nil, nil, nil, nil, nil, UUID())
        letGo(session)
        Task { await launch(spec, select: isSelected, isolateIfPossible: isolates, task: task) }
    }

    /// Hands a message over. From then on the service brings it, also while this Mac sleeps.
    func sendToBrain(_ message: AgentMessage, to session: TerminalSession, now: Bool) -> Delivery {
        func refused(_ why: String) -> Delivery { Delivery(id: message.id, outcome: .refused(why), reply: "not sent: " + why) }
        guard let brain, let agent = session.spec.brain?.agent else { return refused("@\(session.label) never started") }
        guard brain.session.isLive else { return refused(BrainWords.unreachable(brain.status)) }
        if case .exited = session.state { return refused("@\(session.label) has ended; restart it first") }
        // Whoever sends for an agent has put its name in front (ControlHandler.post). A service that
        // takes the name does that itself.
        let writer = brain.session.capabilities.contains(BrainService.writerCapability) ? message.sender : nil
        let text = writer == nil ? message.text
            : message.text.replacingOccurrences(of: "\\A" + agentMessagePrefix + "\\S+ \\([^)]*\\): ", with: "", options: .regularExpression)
        guard text.unicodeScalars.count <= MessageLimit.characters else {
            return refused("with its sender's name it is longer than \(MessageLimit.characters) characters. Write it to a file and send the path instead")
        }
        // For the service every message from here is the owner's, which also passes a pause.
        if message.sender != nil, let group = group(of: session), group.isPaused == true {
            return refused("\(group.address) is paused, and only the user lets it go on")
        }
        Task { @MainActor [weak self, weak session] in
            let answer = await brain.ask(.messageAgent(agent, text: text, now: now, writer: writer))
            guard let self, let session else { return }
            switch answer {
            case .sent(let id)?:
                self.brainDesk.sent[id] = (message, session.id, false)
                self.followBrainMessages(brain.session.state)
            case .refused(let why)?: self.messageOutcome(message, to: session, .refused(BrainWords.clean(why)))
            case nil: self.messageOutcome(message, to: session, .refused(BrainWords.unreachable(brain.status)))
            default: self.messageOutcome(message, to: session, .uncertain)
            }
        }
        return Delivery(id: message.id, outcome: .queued, reply: "on its way to the server, which gives it to @\(session.label) once it is free")
    }

    private func followBrainMessages(_ state: BrainState) {
        for (id, sent) in brainDesk.sent {
            guard let record = state.messages[id], let target = sessions.first(where: { $0.id == sent.to }) else { continue }
            let outcome: MessageOutcome
            switch record.state {
            case .queued, .sending, .unknown: continue
            case .delivered: outcome = .delivered
            case .read: outcome = .seen
            case .cancelled: outcome = .dropped("it was taken back")
            case .refused: outcome = .refused(record.reason.map(BrainWords.clean) ?? "the server refused it")
            case .uncertain: outcome = .uncertain
            }
            if outcome == .delivered {
                guard !sent.isDelivered else { continue }
                brainDesk.sent[id]?.isDelivered = true
            } else {
                brainDesk.sent[id] = nil
            }
            messageOutcome(sent.message, to: target, outcome)
        }
    }

    // MARK: - Groups

    /// Its groups, with the members this Mac shows. Their order here is the owner's own. A lead is a
    /// member there, also Naib, which messages and results need; here Naib stands outside its rings.
    private func mirrorBrainGroups(_ state: BrainState, _ lookup: inout BrainLookup) {
        let posts = Dictionary(grouping: state.messages.values.filter { $0.group != nil && $0.post != nil }) { $0.group ?? "" }
        let mirrored = (brain?.isOn == true ? state.allGroups : []).compactMap { record -> SessionGroup? in
            guard let id = UUID(uuidString: record.id) else { return nil }
            let old = groups.first { $0.id == id }
            let present = record.members.compactMap { lookup.card($0, in: sessions) }
            guard !present.isEmpty else { return nil }
            let top = present.filter { !$0.spec.isSubagent && !$0.isNaib }.map(\.id)
            var group = SessionGroup(id: id, name: BrainWords.clean(record.name), members: (old?.members ?? []).filter(Set(top).contains))
            let placed = Set(group.members)
            group.members += top.filter { !placed.contains($0) }
            group.lead = record.lead.flatMap(UUID.init(uuidString:))
            group.isPaused = record.isPaused ? true : nil
            group.isOnBrain = true
            group.messages = Self.posts(posts[record.id] ?? [])
            return group
        }
        let ids = Set(mirrored.map(\.id))
        // Each keeps its place in the sidebar; new ones come last.
        let next = groups.compactMap { old in old.isOnBrain == true ? mirrored.first { $0.id == old.id } : old }
            + mirrored.filter { new in !groups.contains { $0.id == new.id } }
        guard next != groups else { return }
        let membersChanged = next.map(\.members) != groups.map(\.members) || Set(groups.filter { $0.isOnBrain == true }.map(\.id)) != ids
        groups = next
        if membersChanged { groupsChanged() } else { onStatusChange?() }
    }

    /// One post is one message per member there; here it is one line.
    private static func posts(_ messages: [BrainMessage]) -> [GroupMessage] {
        let copies = Dictionary(grouping: messages) { $0.post ?? "" }
        let posts = copies.compactMap { post, copies -> GroupMessage? in
            guard let id = UUID(uuidString: post), let first = copies.min(by: { $0.id < $1.id }) else { return nil }
            let missed = copies.filter { $0.state == .refused }.map { BrainWords.clean($0.target) }.sorted()
            return GroupMessage(id: id, from: first.isFromOwner ? nil : BrainWords.clean(first.sender), text: BrainWords.clean(first.text),
                                date: first.createdAt, missed: missed.isEmpty ? nil : missed)
        }
        return Array(posts.sorted { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }.suffix(SessionGroup.messagesKept))
    }

    /// Nil: a group of this Mac's own, to be handled here.
    func brainGroup(_ id: UUID) -> String? {
        groups.first { $0.id == id && $0.isOnBrain == true }.flatMap { group in
            brain?.session.state.groups.keys.first { UUID(uuidString: $0) == group.id }
        }
    }

    /// True when the service makes the group, or it can't be made: its agents and those that run the
    /// old way don't hear each other.
    func groupsOnBrain(_ name: String?, _ sessions: [TerminalSession]) -> Bool {
        let agents = sessions.compactMap(\.spec.brain?.agent)
        guard sessions.contains(where: \.isOnBrain) else { return false }
        guard agents.count == sessions.count else { reportMixedGroup(); return true }
        askBrain(.createGroup(name: name ?? sessions.first?.git?.project ?? "Ring", members: agents), "The ring wasn't made.")
        return true
    }

    func reportMixedGroup() {
        report(UserFacingError(headline: "They can't be in one ring.",
                               detail: "Makers that started before the service on your server took over can't hear the ones it runs. A new maker can join them."))
    }

    /// The first agent whose request waits, for a banner that was clicked.
    var brainSessionWaiting: TerminalSession? { sessions.first { $0.isOnBrain && $0.state.needsAttention } }
}

extension TerminalSession {
    var isOnBrain: Bool { spec.brain != nil }
    static let brainSource = "server service"

    fileprivate func show(_ record: BrainAgent, waitingFor approval: BrainApproval?) {
        let status = record.status.map(BrainWords.clean)
        if agentStatus != status { agentStatus = status }
        // The chip opens a tunnel: that port on this Mac is somebody else's.
        ServerPorts.report(record.ports, of: self)
        let project = record.project ?? record.cwd
        let git = GitInfo(project: (project as NSString).lastPathComponent, branch: record.branch ?? "", root: record.cwd,
                          isWorktree: record.branch != nil && record.cwd != project, mainRoot: project)
        if self.git != git { self.git = git }
        showWork(of: record)
        let next = state(of: record, waitingFor: approval)
        // A turn that began and ended while nothing was heard still ended: its words are news.
        if next == .idle, state == .idle, let reply = record.lastReply, reply != lastReply { showBrainState(.working, since: record.stateSince) }
        if next != .working, next != .starting, lastReply != record.lastReply { lastReply = record.lastReply }
        if let next { showBrainState(next, since: record.stateSince) }
        let activity = record.activity.map(BrainWords.clean) ?? (record.isCompacting ? "Shortening its conversation" : nil)
        if self.activity != activity { self.activity = activity }
    }

    /// Its to-dos, tests, numbers and last words.
    private func showWork(of record: BrainAgent) {
        let facts = BrainFacts(record), tasks = TaskProgress(record.todos ?? [])
        if brainFacts != facts { brainFacts = facts }
        if self.tasks != tasks { self.tasks = tasks }
        let tests = record.tests.map { TestEvidence(passed: $0.passed, summary: BrainWords.clean($0.summary), date: $0.at ?? record.stateSince ?? record.createdAt) }
        if testEvidence != tests { testEvidence = tests }
        var usage = usage
        if let model = record.modelNow ?? record.model, usage.modelID != model { usage.runs(on: model) }
        (usage.costUSD, usage.contextPercent, usage.contextTokens) = (record.usage?.costUSD, record.usage?.contextPercent, record.usage?.tokens)
        usage.limits = record.usage?.rateLimits
        if self.usage != usage { self.usage = usage }
        // An old report must not stand under the name of an agent that is at something else by now.
        let said = record.isReplyOld ? nil : record.lastReply.flatMap { summarize(BrainWords.clean($0)) }
        if summary != said { summary = said }
        if let reply = record.lastReply, let at = record.lastReplyAt, self.facts.report?.at != at {
            self.facts.report = AgentFacts.Said(text: reply, at: at)
        }
    }

    /// Nil: unknown. The card says so (`silence`), and what was last known stays under it.
    private func state(of record: BrainAgent, waitingFor approval: BrainApproval?) -> AgentState? {
        switch record.state {
        case .starting: return .starting
        case .idle: return .idle
        case .working: return .working
        case .needsYou:
            let asks = approval.map { $0.summary.isEmpty ? $0.tool : $0.summary } ?? record.reason ?? "It waits for you in its terminal"
            return .needsInput(String(BrainWords.clean(asks).prefix(300)))
        case .failed: return .failed(record.failure())
        case .exited: return .exited(0)
        case .unknown: return nil
        }
    }
}

extension BrainStart {
    init(_ spec: LaunchSpec, cwd: String, task: String?) {
        self.init(kind: spec.kind.rawValue, label: spec.label, cwd: cwd, task: task)
        model = spec.options?.model.flatMap(AgentOptions.validModel)
        effort = spec.options?.effort?.argument
        switch spec.options?.mode {
        case .supervised?: mode = "manual"
        case .acceptEdits?: mode = "acceptEdits"
        case .plan?: mode = "plan"
        // Not one of the service's modes: the CLI's own flag, which only the owner's choice brings here.
        case .fullAccess?: arguments = AgentOptions(mode: .fullAccess).arguments(for: spec.kind)
        case nil: break
        }
        if let extra = spec.command { arguments += ShellCommands.parse(extra).first?.words ?? [] }
    }
}
