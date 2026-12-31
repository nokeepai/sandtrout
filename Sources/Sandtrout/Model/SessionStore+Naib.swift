import Foundation

/// Naib: one agent (Claude, Codex or agy) behind the round button in the window's corner that
/// runs the user's other sessions. It starts agents in any project, arranges the tiles, and closes
/// what's done. It takes no tile and no card; its terminal opens in a floating panel.
extension SessionStore {
    /// The one that is in charge: during a move both may be listed for a moment.
    var naib: TerminalSession? { sessions.first { $0.isNaib && $0.isOnBrain == naibIsAway } }

    /// Its own Sandtrout tools run without a permission prompt; the app still checks each call,
    /// and closing a terminal still asks.
    static let naibTools = ["list_terminals", "read_terminal", "send_message", "start_agent", "arrange_view",
                                 "close_terminal", "save_layout", "restore_layout", "watch_terminal",
                                 "session_history", "reopen_session", "machine_status", "set_policy", "detach_terminals",
                                 "handle_waiting", "stop_handling", "answer_prompt", "phone_mode",
                                 "choose_option", "trust_folder", "sign_in", "interrupt_agent", "group"]
        .map { OurNames.toolPrefix + $0 }

    /// Where Naib runs. Its own folder, trusted once: Claude Code asks to trust the home
    /// folder again on every launch, and Naib reaches every project with absolute paths.
    static var naibFolder: String {
        let folder = ControlPaths.supportDirectory.appendingPathComponent("organizer")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.path
    }

    static let naibKindKey = "organizerKind"
    /// Where the choice is kept. A variable so tests can use their own suite.
    static var naibDefaults = UserDefaults.standard

    /// The CLIs that can run Naib: every agent kind. Each reaches Naib's tools through `ht mcp`,
    /// hears from Sandtrout by typed messages, and runs with full access, so nothing waits on a hook's
    /// approval.
    static var naibChoices: [SessionKind] { SessionKind.allCases.filter(\.isAgent) }

    /// The CLI the user picked to run Naib; nil until they first do.
    static var chosenNaibKind: SessionKind? {
        naibDefaults.string(forKey: naibKindKey).flatMap(SessionKind.init(rawValue:)).flatMap { $0.isAgent ? $0 : nil }
    }

    /// Which CLI runs Naib: Claude unless the user switched it in its header, or Claude isn't
    /// installed (then Codex, then agy). Phone Mode rides on Claude's Remote Control, so Claude is
    /// the default.
    static var naibKind: SessionKind {
        get { chosenNaibKind ?? naibChoices.first(where: InstalledAgents.shared.isInstalled) ?? .claude }
        set { naibDefaults.set(newValue.rawValue, forKey: naibKindKey) }
    }

    /// Naib starts at once: it runs on its CLI's own default model unless the user picked another.
    var naibNeedsChoice: Bool { false }

    // MARK: - Its model

    /// A model Naib can run on. It is the brain the user talks to from their phone, so it runs on
    /// the CLI's own (strongest) default unless the user picks a smaller one.
    struct NaibModel: Equatable, Identifiable {
        /// Passed to the CLI as its model; nil leaves the CLI's own default.
        var name: String?
        var title: String
        var detail: String

        var id: String { name ?? "" }
    }

    /// The CLI's default first, each titled as the CLI's own list has it once that has been read.
    static func naibModels(for kind: SessionKind) -> [NaibModel] {
        offeredNaibModels(for: kind).map { model in
            var model = model
            if let title = model.name.flatMap({ ModelCatalogStore.shared.title($0, kind: kind) }) { model.title = title }
            return model
        }
    }

    /// Codex's names come from its model catalog (`codex debug models`), agy's from `agy models`.
    private static func offeredNaibModels(for kind: SessionKind) -> [NaibModel] {
        switch kind {
        case .claude: return [
            NaibModel(name: nil, title: "Claude Code's default", detail: "Usually Opus: the strongest at running many makers."),
            NaibModel(name: "sonnet", title: "Sonnet", detail: "Mid-size and quicker."),
            NaibModel(name: "haiku", title: "Haiku", detail: "Smallest and fastest; misses more."),
        ]
        case .codex: return [
            NaibModel(name: nil, title: "Codex's default", detail: "Its strongest model."),
            NaibModel(name: "gpt-6-luna", title: "GPT-6-Luna", detail: "Fast and affordable; misses more."),
        ]
        case .agy: return [
            NaibModel(name: nil, title: "Antigravity's default", detail: "The model agy is set to use."),
            NaibModel(name: "gemini-pro-orchestrator-neon", title: "Orchestrator (Neon)", detail: "agy's Orchestrator model, as `agy models` lists it."),
            NaibModel(name: "claude-opus-5-5-high", title: "Claude Opus 5.5 (High)", detail: "Through agy's Claude quota, which is separate from Gemini's."),
            NaibModel(name: "gemini-4-neon-low", title: "Gemini 4 Neon (Low)", detail: "Less reasoning: quicker; misses more."),
        ]
        default: return []
        }
    }

    private static func naibModelKey(_ kind: SessionKind) -> String { "organizerModel." + kind.rawValue }

    /// Whether `name` is one of `kind`'s own models: a model from another CLI (Codex's `gpt-6-luna` on
    /// Claude) is never launched, and "" is the CLI's own default.
    static func isNaibModel(_ name: String, of kind: SessionKind) -> Bool {
        name.isEmpty || naibModels(for: kind).contains { $0.name == name }
    }

    /// The model picked for `kind`: nil until picked, "" for the CLI's own default. One saved for
    /// another CLI is dropped, so Naib falls back to the default instead of launching a CLI with it.
    static func chosenNaibModel(for kind: SessionKind) -> String? {
        guard let name = naibDefaults.string(forKey: naibModelKey(kind)) else { return nil }
        guard isNaibModel(name, of: kind) else {
            naibDefaults.removeObject(forKey: naibModelKey(kind))
            return nil
        }
        return name
    }

    static func setNaibModel(_ name: String?, for kind: SessionKind) {
        resetModelsPickedByTheOldChooserOnce()
        naibDefaults.set(name ?? "", forKey: naibModelKey(kind))
    }

    /// A model that didn't start: forgotten, so Naib goes back to the CLI's default.
    static func forgetNaibModel(for kind: SessionKind) {
        naibDefaults.removeObject(forKey: naibModelKey(kind))
    }

    /// What Naib is launched with: nil for the CLI's default.
    static func naibModel(for kind: SessionKind) -> String? {
        resetModelsPickedByTheOldChooserOnce()
        return chosenNaibModel(for: kind).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static let modelsResetKey = "organizerModelsResetToDefault"

    /// The first-run chooser used to pre-select the smallest model, so models saved before it
    /// went are reset once to the CLI's default. A model picked after this sticks.
    static func resetModelsPickedByTheOldChooserOnce() {
        guard !naibDefaults.bool(forKey: modelsResetKey) else { return }
        naibDefaults.set(true, forKey: modelsResetKey)
        for kind in naibChoices { naibDefaults.removeObject(forKey: naibModelKey(kind)) }
    }

    /// The model step's choice for `kind`, the CLI whose models were shown: remembered, then the
    /// naib starts on that CLI and model, replacing one running.
    func chooseNaibModel(_ name: String?, for kind: SessionKind) {
        guard Self.isNaibModel(name ?? "", of: kind) else { return }
        Self.naibKind = kind
        Self.setNaibModel(name, for: kind)
        if naibIsAway { Task { await startNaibAnewThere() }; return }
        if let naib, !naib.isExitedProcess { close(naib) }
        startNaib()
    }

    /// A running naib that isn't on the CLI chosen (a choice made while another was starting,
    /// or one left from an earlier run) moves to the chosen CLI.
    func reconcileNaibKind() {
        guard !naibIsAway, !naibStarting, let naib, naib.kind != Self.naibKind else { return }
        switchNaib(to: Self.naibKind)
    }

    /// Starts Naib in `cwd`, replacing one that has exited. It runs with full access:
    /// its work spans every project, so it never stops to ask before reading or running something.
    func startNaib(task: String? = nil) {
        guard !naibIsAway else { return startNaibThere() }
        guard !naibStarting else { return }
        // The last run's is still on its way back; a second would share its folder and notes.
        guard !restoration.waiting.values.contains(where: { $0.naib == true }) else { return }
        if let naib {
            guard naib.isExitedProcess else { return }
            close(naib)
        }
        var spec = LaunchSpec(label: NaibName.label, kind: Self.naibKind, cwd: Self.naibFolder)
        spec.naib = true
        spec.options = AgentOptions(mode: .fullAccess, model: Self.naibModel(for: Self.naibKind))
        naibStarting = true
        Task { @MainActor [spec] in
            await self.launch(spec, select: false, task: task)
            self.naibStarting = false
            // It was moved while this one was on its way up.
            if self.naibIsAway, let late = self.sessions.first(where: { $0.isNaib && !$0.isOnBrain }) { return self.close(late) }
            self.syncNaibFocusForPhone()
            if self.remoteControlWhenNaibUp, let naib = self.naib {
                self.remoteControlWhenNaibUp = false
                if self.isPhoneModeOn { naib.openRemoteControl(forMode: true) }
            }
            // The CLI was switched while this one was starting.
            if let naib = self.naib, naib.kind != Self.naibKind { self.switchNaib(to: Self.naibKind) }
        }
    }

    /// Runs Naib on another CLI: the current one closes and a new one starts where it was.
    func switchNaib(to kind: SessionKind) {
        guard kind != naib?.kind || naib == nil else { Self.naibKind = kind; return }
        Self.naibKind = kind
        if kind != .claude { setPhoneMode(false) }
        if naibIsAway { Task { await startNaibAnewThere() }; return }
        guard let naib else { return }
        close(naib)
        startNaib()
    }

    // MARK: - Arranging

    /// Sessions Naib just started, reopened or resumed. Opening several takes several
    /// calls, so whatever it opened in the last 20 s shows together: one fills the view, two or
    /// three sit side by side, more go in rows of three.
    func showOpenedByNaib(_ opened: [TerminalSession]) {
        let now = Date()
        naibOpened.removeAll { entry in now.timeIntervalSince(entry.at) > 20 || !sessions.contains { $0.id == entry.id } }
        let opened = opened.filter { !$0.spec.isSubagent }
        guard !opened.isEmpty else { return }
        naibOpened += opened.map { (id: $0.id, at: now) }
        let group = naibOpened.compactMap { entry in sessions.first { $0.id == entry.id && !$0.spec.isSubagent } }
        guard group.count > 1 else {
            if let only = group.first { select(only) }
            return
        }
        let rows = stride(from: 0, to: group.count, by: 3).map { start -> LayoutNode in
            let row = group[start..<min(start + 3, group.count)].map { LayoutNode.leaf($0.id) }
            return row.count == 1 ? row[0] : .split(axis: .horizontal, weights: row.map { _ in 1 }, children: row)
        }
        let tiles = rows.count == 1 ? rows[0] : LayoutNode.split(axis: .vertical, weights: rows.map { _ in 1 }, children: rows)
        arrange(layout: .grid, focus: opened.last, tiles: tiles)
    }

    /// Naib's view request. `tiles` sets the grid exactly: the sessions it names show in
    /// that shape, servers it leaves out go to the strip, and everything else to the shelf.
    func arrange(layout: LayoutMode?, focus: TerminalSession?, tiles: LayoutNode?) {
        // Exact tiles can name anyone, so they are laid out among all the sessions.
        if tiles != nil { showAll() }
        if let tiles {
            let shown = Set(tiles.leaves)
            for session in sessions where !session.isNaib && !session.spec.isSubagent {
                if session.kind == .server {
                    session.pinnedToGrid = shown.contains(session.id)
                    if shown.contains(session.id) { session.spec.minimized = nil }
                } else {
                    session.spec.minimized = shown.contains(session.id) ? nil : true
                }
            }
            persist()
            onArrangeTiles?(tiles)
        }
        // Focus first: a selected session outside the tiles would otherwise show and take space.
        let target = focus ?? tiles.flatMap { root in sessions.first { $0.id == root.leaves.first } }
        if let target { select(target) }
        if let tiles { setTileOrder(tiles.leaves) }
        if let layout { setLayout(layout) }
    }

    // MARK: - Named layouts

    struct SavedLayout: Codable {
        var layout: LayoutMode
        var focus: String?
        /// The grid's shape by label, so it survives restarts and renames back.
        var tiles: TileSpec?
    }

    private static let layoutsKey = "organizerLayouts"

    var savedLayouts: [String: SavedLayout] {
        guard let data = UserDefaults.standard.data(forKey: Self.layoutsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: SavedLayout].self, from: data)) ?? [:]
    }

    /// Remembers the window as it is now under `name`.
    func saveLayout(_ name: String) {
        var tiles: TileSpec?
        if layout == .grid, let root = LayoutTreeStore.load(LayoutTreeStore.key(.grid, group: canvasGroup))?.root {
            tiles = tileSpec(root)
        }
        var all = savedLayouts
        all[name] = SavedLayout(layout: layout, focus: selected?.label, tiles: tiles)
        if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: Self.layoutsKey) }
    }

    /// Puts a saved layout back. Terminals closed since then are skipped; nil when none is left.
    func restoreLayout(_ name: String) -> [String]? {
        guard let saved = savedLayouts[name] else { return nil }
        let tiles = saved.tiles.flatMap(layoutNode)
        var focus = saved.focus.flatMap(find)
        if let shown = focus, shown.isNaib || shown.spec.isSubagent || tiles.map({ !$0.contains(shown.id) }) == true { focus = nil }
        if saved.tiles != nil && tiles == nil && focus == nil { return nil }
        arrange(layout: saved.layout, focus: focus, tiles: tiles)
        let shown = tiles?.leaves ?? focus.map { [$0.id] } ?? []
        return shown.compactMap { id in sessions.first { $0.id == id }?.label }
    }

    private func tileSpec(_ node: LayoutNode) -> TileSpec? {
        switch node {
        case .leaf(let id):
            return sessions.first { $0.id == id }.map { TileSpec(terminal: $0.label) }
        case .split(let axis, let weights, let children):
            let pairs = zip(weights, children).compactMap { weight, child in tileSpec(child).map { (weight, $0) } }
            guard !pairs.isEmpty else { return nil }
            return TileSpec(split: axis == .horizontal ? "row" : "column", sizes: pairs.map(\.0), children: pairs.map(\.1))
        }
    }

    /// Lenient: labels that no longer exist drop out, and their space goes to their neighbors.
    private func layoutNode(_ spec: TileSpec) -> LayoutNode? {
        var seen = Set<UUID>()
        func build(_ spec: TileSpec) -> LayoutNode? {
            if let label = spec.terminal {
                guard let session = find(label), !session.isNaib, !session.spec.isSubagent, seen.insert(session.id).inserted else { return nil }
                return .leaf(session.id)
            }
            let axis: LayoutAxis = spec.split == "column" ? .vertical : .horizontal
            let children = spec.children ?? []
            let sizes = spec.sizes.flatMap { $0.count == children.count ? $0 : nil } ?? children.map { _ in 1 }
            return LayoutNode.split(axis, zip(sizes, children).compactMap { size, child in build(child).map { (size, $0) } })
        }
        return build(spec)
    }

    // MARK: - History

    /// Closed agents it can reopen, newest first, in `folder` or below. Its own past runs are
    /// left out: reopening one would start a second naib.
    func closedSessions(in folder: String? = nil) -> [LaunchSpec] {
        let root = folder.map { (expandTilde($0) as NSString).standardizingPath }
        return recentlyClosed.filter { spec in
            guard spec.naib != true else { return false }
            guard let root else { return true }
            let path = (expandTilde(spec.cwd) as NSString).standardizingPath
            return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    /// The closed session `name` means: its label (or an earlier one) or its id. Newest wins.
    func closedSession(named name: String) -> LaunchSpec? {
        let id = UUID(uuidString: name.trimmingCharacters(in: .whitespaces))
        let label = normalizeLabel(name)
        return closedSessions().first { $0.id == id || $0.label == label || $0.previousLabels?.contains(label) == true }
    }

    /// session_history's reply: enough about each closed session to tell them apart and pick.
    static func describeHistory(_ specs: [LaunchSpec], now: Date = Date(),
                                folderExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        let relative = RelativeDateTimeFormatter()
        relative.locale = Locale(identifier: "en_US_POSIX")
        func ago(_ date: Date) -> String { relative.localizedString(for: date, relativeTo: now) }
        func oneLine(_ text: String, _ limit: Int) -> String {
            let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
        }
        return specs.map { spec in
            let memory = spec.memory
            var head = "@\(spec.label) [\(spec.kind.rawValue)] \(abbreviateHome(expandTilde(spec.cwd)))"
            if let branch = spec.worktreeBranch { head += " (branch \(branch))" }
            head += " · started " + ago(spec.createdAt)
            if let closed = memory?.closedAt { head += ", closed " + ago(closed) }
            if !folderExists(spec.workPath) {
                // Reopening makes the worktree again from its branch when it can, else opens the repo.
                head += " · folder missing"
            } else {
                head += spec.agentSessionId == nil ? " · starts fresh" : " · resumes its conversation"
            }
            var lines = [head]
            if let state = memory?.finalState { lines.append("    ended: " + oneLine(state, 160)) }
            if let summary = spec.summary { lines.append("    summary: " + oneLine(summary, 200)) }
            if let task = memory?.task { lines.append("    task: " + oneLine(task, 200)) }
            for event in memory?.events ?? [] { lines.append("    - " + oneLine(event, 160)) }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    // MARK: - Watching

    /// Gathers what Naib should hear about this change, so one agent's finished work can
    /// start the next. It wakes once for the digest, not once per event.
    func reportToNaib(_ session: TerminalSession, from previous: AgentState) {
        let question = groupQuestion(session, from: previous)
        if waitsOnOwnJob(session, from: previous) {
            if let question { addToNaibDigest(question) }
            return
        }
        logFinish(session, from: previous)
        // The plan moves with its owners even while Naib is away; Naib hears when it's back.
        planSawStateChange(session, from: previous)
        forgetConsent(session, from: previous)
        guard let naib else { return }
        if naib.id == session.id {
            // In Phone Mode Naib is the user's only way in: one that quits comes back, on the phone.
            if case .exited = session.state, isPhoneModeOn { restartNaibForPhone(session) }
            flushNaibDigest()
            flushPeerMessages()
            return
        }
        // Events for a Naib that has quit are kept until one runs again (see flushNaibDigest).
        // An agent launched by an agent can stop at the folder-trust prompt; only the user can
        // answer it, so Naib is told, to pass that on rather than wait for it.
        if !isPhoneModeOn, session.spec.labelSource == .agent, session.state == .needsInput(TerminalSession.trustReason), previous != session.state {
            addToNaibDigest(NaibEvent(label: session.label, kind: .needsYou(
                "it's asking whether to trust this folder. Only the user can answer: they've been notified and can press Trust Folder on its card. Don't send it input", note: nil)))
        }
        extraNaibEvents(session, from: previous).forEach { addToNaibDigest($0) }
        if let question { addToNaibDigest(question) }
        guard let (event, watched) = naibEvent(session, from: previous), watched || question == nil else { return }
        // Nobody waits for an unwatched finish, so it can gather; the rest goes at its kind's pace.
        if case .finished = event.kind {
            addFinish(event, of: session, pace: watched ? .soon : .gather)
        } else {
            addToNaibDigest(event)
        }
    }

    /// A finish goes out with the diff as it is now that the turn is over, read off the main
    /// thread; the last poll's number would be from before the turn's final edits or commit.
    private func addFinish(_ event: NaibEvent, of session: TerminalSession, pace: NaibDigest.Pace) {
        let reading = UUID()
        addToNaibDigest(event, pace: pace, reading: reading)
        guard !session.spec.isCloud else {
            Task { [weak self] in
                let facts = await CloudSessions.active?.workFacts(for: session.spec)
                // What was known before this turn's end isn't about this finish.
                self?.naibDigest.settle(reading, fact: facts == nil ? "its changes on the server couldn't be read" : session.serverWorkText())
                self?.flushNaibDigest()
            }
            return
        }
        let read = readFinishDiff, spec = session.spec
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let stat = read(spec)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.naibDigest.settle(reading, fact: stat.flatMap { $0.isEmpty ? nil : $0.text })
                    self?.flushNaibDigest()
                }
            }
        }
    }

    /// The steward saw something it won't act on alone; Naib checks and tells the user.
    func reportToNaib(_ escalation: Escalation) {
        // Once per episode, so the briefing and doctor can count them whether or not Naib runs.
        EventLog.record("escalation", session: escalation.label, escalation.message,
                        fields: ["what": escalation.kind.rawValue, "bytes": escalation.footprintBytes])
        guard naib != nil, stewardWarningIsNews(escalation) else { return }
        addToNaibDigest(NaibEvent(label: escalation.label, kind: .steward(escalation.message)))
    }

    /// `urgent` (an agent waiting on the user) goes out almost at once; the rest gather, each for
    /// as long as its pace allows, so a burst of news is one message.
    func addToNaibDigest(_ event: NaibEvent, urgent: Bool = false, asks: [String] = [], pace: NaibDigest.Pace? = nil, reading: UUID? = nil) {
        // On the server it hears from the service, which knows its agents better.
        guard !naibIsAway else { return }
        let due = naibDigest.dueAt
        naibDigest.add(event, urgent: urgent, pace: pace, reading: reading)
        naibDigest.asks += asks
        if let next = naibDigest.dueAt, due.map({ next < $0 }) ?? true { scheduleNaibDigest() }
    }

    /// Flushes when the digest is next due.
    func scheduleNaibDigest() {
        guard let due = naibDigest.dueAt else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due.timeIntervalSinceNow)) { [weak self] in
            self?.flushNaibDigest()
        }
    }

    /// Restarts allowed within `naibRestartWindow` before Sandtrout stops trying and tells the Mac.
    static let naibRestartLimit = 3
    static let naibRestartWindow: TimeInterval = 300

    /// Naib quit while the user is away: it starts again, reopens Remote Control and is told
    /// Phone Mode is on. A Naib that keeps failing to start is left for the user.
    private func restartNaibForPhone(_ exited: TerminalSession, now: Date = Date()) {
        naibRestarts = naibRestarts.filter { now.timeIntervalSince($0) < Self.naibRestartWindow }
        guard naibRestarts.count < Self.naibRestartLimit else {
            notifier.post(session: exited, title: "Naib keeps stopping", body: "Phone Mode can't reach your makers until Naib runs again. Open it on the Mac.", foreground: true, kind: .crashed)
            return
        }
        naibRestarts.append(now)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isPhoneModeOn, self.naib?.isExitedProcess ?? true else { return }
            self.remoteControlWhenNaibUp = true
            self.startNaib()
            self.addToNaibDigest(NaibEvent(label: "tako", kind: .phoneMode(true)))
        }
    }

    /// What this change means for Naib, if anything. A watched terminal ending its turn
    /// uses up the watch; other kinds of event go here.
    private func naibEvent(_ session: TerminalSession, from previous: AgentState) -> (NaibEvent, watched: Bool)? {
        let watched = naibWatches[session.id] != nil
        // In Phone Mode Naib hears how every agent ends a turn, so it can tell the user.
        guard let note = naibWatches[session.id] ?? (isPhoneModeOn && session.kind.isAgent ? "" : nil) else { return nil }
        let kind: NaibEvent.Kind
        var facts: [String] = []
        switch session.state {
        // Background subagents outlive the turn; their last SubagentStop reports it instead.
        case .idle where session.seemsStopped: kind = .seemsStopped
        case .idle where previous == .working && session.runningSubagents.isEmpty:
            // The whole closing message (bounded), so Naib needn't read_terminal for the rest.
            let heard = heardThisReply(session)
            if let reply = session.lastReply { naibHeard[session.id] = (reply, session.replyCount) }
            // Nobody asked for these: the same reply again, or one the user has where they asked.
            if !watched, heard || userHasReply(session) { return nil }
            kind = .finished(heard ? "its turn ended with no new reply: the closing message is the one you already have"
                : session.lastReply.flatMap { FinalReply.excerpt($0) } ?? "its turn ended without a message (read_terminal shows its screen)")
            facts = finishFacts(session)
        case .failed(let reason): kind = .failed(reason)
        case .exited: kind = .exited
        default: return nil
        }
        // A repeating watch re-arms until the terminal closes or exits.
        if case .exited = kind { naibBrain.repeatWatches[session.id] = nil }
        naibWatches[session.id] = naibBrain.repeatWatches[session.id] ?? watchForTheAnswer(session, kind: kind, note: note)
        return (NaibEvent(label: session.label, kind: kind, note: note.isEmpty ? nil : note, facts: facts), watched)
    }

    /// Whether Naib already has this agent's closing message. Either no reply came since the one
    /// it heard (the agent went from working to idle again: a background task ended, or it was
    /// restarted on the same conversation), or a turn nobody typed (a task notification, a
    /// channel event) ended on the very same text. A turn the user typed is always news, even
    /// when its reply reads the same ("Done.").
    private func heardThisReply(_ session: TerminalSession) -> Bool {
        guard let reply = session.lastReply, let heard = naibHeard[session.id] else { return false }
        return heard.count == session.replyCount || (heard.reply == reply && !session.turnFromUser)
    }

    /// The turn answered a prompt the user typed to the agent themselves since Phone Mode began,
    /// so they read the reply where they asked. One they typed before leaving they haven't seen.
    private func userHasReply(_ session: TerminalSession) -> Bool {
        guard session.userPrompt != nil, let asked = session.facts.prompt?.at, let since = phoneModeSince else { return false }
        return asked >= since
    }

    /// Naib's message reached an agent mid-turn, and this finish may be of the turn it interrupted:
    /// the watch stays for one more, so the answer is reported too.
    private func watchForTheAnswer(_ session: TerminalSession, kind: NaibEvent.Kind, note: String) -> String? {
        guard naibBrain.sentMidTurn.remove(session.id) != nil, case .finished = kind else { return nil }
        return note
    }

    /// Sends the digest once its window has passed and Naib isn't mid-turn; the
    /// naib's own next state change tries again. A long conversation is cleared first.
    /// Naib hears even mid-turn: a message typed while it works queues in its CLI for when the
    /// current step ends. `deliver` holds it back only for a dialog or a half-typed draft.
    func flushNaibDigest(now: Date = Date()) {
        guard let naib, !naib.isExitedProcess else {
            // Kept for the Naib that runs next, which hears how old each event is by then.
            return
        }
        guard naibDigest.isDue(at: now), !naibDigest.clearing else { return }
        guard !naib.isWaking, naib.state != .starting, naib.inputIsEmpty, !naib.dialogOnScreen else {
            retryNaibDigest()
            return
        }
        if naib.atRest, naibShouldStartOver(naib, now: now), naib.startFreshConversation() {
            naibDigest.clearing = true
            deliverDigestAfterClear(attempts: 10)
            return
        }
        sendDigest(to: naib, now: now)
    }

    /// A digest held back by Naib's own screen (starting, waking, a dialog, a half-typed draft) is
    /// tried again shortly, not only on Naib's next state change: one that sits idle behind a dialog
    /// would otherwise keep an agent's wait from it indefinitely.
    private func retryNaibDigest() {
        guard !naibDigestRetryScheduled else { return }
        naibDigestRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + NaibDigest.retryInterval) { [weak self] in
            self?.naibDigestRetryScheduled = false
            self?.flushNaibDigest()
        }
    }

    /// Waits for Naib to be back at an empty prompt after clearing, then sends the digest.
    private func deliverDigestAfterClear(attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            guard let naib = self.naib, !naib.isExitedProcess else { self.naibDigest.clearing = false; return }
            if attempts > 1, !(naib.atRest && naib.inputIsEmpty && !naib.dialogOnScreen) {
                self.deliverDigestAfterClear(attempts: attempts - 1)
                return
            }
            self.naibDigest.clearing = false
            self.sendDigest(to: naib, cleared: self.naibCarryOver())
        }
    }

    private func sendDigest(to naib: TerminalSession, cleared: String? = nil, now: Date = Date()) {
        let asks = naibDigest.asks
        guard let message = naibDigest.take(cleared: cleared, at: now) else { return }
        _ = naib.deliver(message, from: nil)
        naibSaw(asks)
        // A finish still waiting for its diff goes in a message of its own.
        scheduleNaibDigest()
    }
}
