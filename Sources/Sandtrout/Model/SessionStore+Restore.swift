import AppKit

/// The last run's sessions between reading them and having them all back. Until a session is
/// recreated it still counts: it is saved, and keeps its name, its ports and its place.
struct Restoration {
    /// sessions.json was read (or there is none), so a save can't lose what it held.
    private(set) var isLoaded = false
    /// From the read until every session that can come back has.
    var isUnderWay = false
    /// Every saved session, in the order the list had.
    private(set) var order: [UUID] = []
    /// Not recreated yet.
    private(set) var waiting: [UUID: LaunchSpec] = [:]
    /// Entries of sessions.json this build can't read, written back with every save.
    private(set) var unreadable: [Data] = []
    /// Some saved session couldn't be read, so what looks left over may be its. Nothing is
    /// cleaned up in such a run.
    var hidesSessions = false
    /// The lists couldn't all be read and no copy of them could be made: nothing is saved in
    /// this run, so the files stay as they are.
    var savingHeld = false
    /// The user's marks on the sessions still waiting.
    var marks = RestartState()

    mutating func load(_ specs: [LaunchSpec], unreadable: [Data]) {
        waiting = Dictionary(specs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()
        order = specs.map(\.id).filter { seen.insert($0).inserted }
        self.unreadable = unreadable
        isLoaded = true
        isUnderWay = !order.isEmpty
    }

    mutating func arrived(_ id: UUID) { waiting[id] = nil }

    /// Where a session goes among those already back: its old place, or the end for a new one.
    func position(of id: UUID, among current: [UUID]) -> Int {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        guard let mine = rank[id] else { return current.count }
        return current.firstIndex { rank[$0].map { $0 > mine } ?? true } ?? current.count
    }

    /// `live` with the sessions still waiting put back in their places: what a save writes.
    func merged(_ live: [LaunchSpec]) -> [LaunchSpec] {
        guard !waiting.isEmpty else { return live }
        var all = live
        for id in order {
            guard let spec = waiting[id] else { continue }
            all.insert(spec, at: position(of: id, among: all.map(\.id)))
        }
        return all
    }

    /// The order to recreate them in: the one on screen, then the rest as listed with what the
    /// shelf hides after what has a tile, browsers last (the first one starts Chromium, which
    /// holds the main thread).
    func sequence(first: UUID?) -> [UUID] {
        let rest = order.filter { $0 != first && waiting[$0] != nil }
        let browsers = Set(rest.filter { waiting[$0]?.kind == .browser })
        let terminals = rest.filter { !browsers.contains($0) }
        let hidden = Set(terminals.filter { waiting[$0]?.minimized == true })
        return [first].compactMap { $0 } + terminals.filter { !hidden.contains($0) } + terminals.filter(hidden.contains)
            + rest.filter(browsers.contains)
    }

    /// What was on screen when Sandtrout quit; else the first session with a tile. Never Naib:
    /// selecting it opens its panel instead.
    var firstOnScreen: UUID? {
        if let id = marks.selected, let spec = waiting[id], spec.naib != true, !spec.isSubagent, spec.minimized != true { return id }
        let shown = order.filter { waiting[$0].map { $0.naib != true && !$0.isSubagent } ?? false }
        return shown.first { waiting[$0]?.minimized != true } ?? shown.first
    }
}

/// How a restored session comes back. Agents all starting at once took more memory and CPU than
/// anything they did later, so only a few do; the others lie asleep until their turn.
enum RestoredStart: Equatable {
    case now
    /// Asleep, and woken once fewer than `atOnce` are starting.
    case inTurn
    /// Asleep until something wakes it.
    case asleep

    static let atOnce = 3
    /// How long an agent counts as starting: one stuck on the way mustn't hold back the rest.
    static let startTakes: TimeInterval = 20

    /// `started` agents were let start before this one. `sleepsWhenIdle`: the user lets idle agents
    /// sleep, so one that is idle and on the shelf needn't be started only to be put to sleep.
    static func of(_ spec: LaunchSpec, isFirst: Bool, midTurn: Bool, started: Int, memoryIsShort: Bool, sleepsWhenIdle: Bool) -> RestoredStart {
        guard spec.kind.isAgent, !spec.isCloud, spec.naib != true, spec.asleep != true, !isFirst else { return .now }
        if memoryIsShort { return .asleep }
        if spec.minimized == true, !midTurn, sleepsWhenIdle, spec.canResume { return .asleep }
        return started < atOnce ? .now : .inTurn
    }
}

extension SessionStore {
    var marksFile: URL { stateDirectory.appendingPathComponent("restart-state.json") }
    var recentlyClosedFile: URL { stateDirectory.appendingPathComponent("closed.json") }

    /// Every session that exists, in list order, whether or not it has come back yet.
    var knownSpecs: [LaunchSpec] { restoration.merged(sessions.map(\.relaunchSpec)) }

    /// What sessions.json holds. The service keeps its own agents; those that never got there stay here. A Chrome helper ends with Sandtrout: it is never opened again unasked.
    var savedSpecs: [LaunchSpec] { (knownSpecs + brainDesk.starting.values).filter { $0.chromeHelperFor == nil && $0.brain?.agent == nil } }

    // MARK: - Reading

    /// Reads what the last run saved, before anything can save over it. The sessions themselves
    /// come back later, in `restoreSessions`. Only small files are read: no Git, no processes.
    func loadSavedState() {
        guard persists, !restoration.isLoaded else { return }
        let saved = SavedListFile.read(stateFile, as: LaunchSpec.self)
        let closed = SavedListFile.read(recentlyClosedFile, as: LaunchSpec.self)
        recentlyClosed = closed.entries
        unreadableClosed = closed.unreadable
        restoration.marks = RestartState.load(from: marksFile)
        savedMarks = restoration.marks
        restoration.load(prepareToRestore(saved), unreadable: saved.unreadable)
        restoration.hidesSessions = saved.missing + closed.missing > 0
        reserveSavedLabels()
        loadGroups()
        keepBackups(sessionsMissing: saved.missing, closedMissing: closed.missing)
        readSavedMessages()
    }

    private func prepareToRestore(_ saved: SavedList<LaunchSpec>) -> [LaunchSpec] {
        // A dev server whose agent is gone isn't restored, unless that agent may be an entry
        // this build can't read.
        let specs = saved.missing > 0 ? saved.entries : Self.ownedDevServers(saved.entries)
        return cloudMovesSettled(specs.filter { $0.chromeHelperFor == nil && !($0.naib == true && naibIsAway) }).map { spec in
            var spec = spec
            // Drop summaries derived from the old title-only heuristic.
            if spec.summary == spec.label { spec.summary = nil }
            // Naib from before it had its own folder starts fresh there; its notes file
            // carries what it knew.
            if spec.naib == true, spec.cwd != Self.naibFolder {
                spec.cwd = Self.naibFolder
                spec.agentSessionId = nil
            }
            // Saved under its former name, it comes back with the one it has now.
            if spec.naib == true { spec.label = NaibName.label }
            // Naib resumes its conversation on the model it's set to now, not the one it last ran on.
            if spec.naib == true { spec.options?.model = Self.naibModel(for: spec.kind) }
            return spec
        }
    }

    /// Names are addresses: a terminal started while sessions are still coming back must not
    /// take one of theirs.
    private func reserveSavedLabels() {
        for id in restoration.order {
            guard let spec = restoration.waiting[id] else { continue }
            guard spec.naib != true else { continue }
            let base = spec.label.isEmpty ? nextPhoneticLabel(excluding: id) : spec.label
            _ = launchLabels.reserve(base, for: id, occupied: Set(sessions.map(\.label)).union(NaibName.all))
        }
    }

    /// A dated copy of both lists before this run first writes them. When something in them
    /// couldn't be read the copy is made at once and the user is told; otherwise it is made on
    /// the queue every write goes through, so it still comes before the first one.
    private func keepBackups(sessionsMissing: Int, closedMissing: Int) {
        let files = [(url: stateFile, missing: sessionsMissing), (url: recentlyClosedFile, missing: closedMissing)]
        guard sessionsMissing + closedMissing > 0 else {
            Self.persistQueue.async {
                for file in files {
                    do { try SavedListFile.backUp(file.url) } catch {
                        EventLog.record("error", "couldn't back up \(file.url.lastPathComponent): \(error)")
                    }
                }
            }
            return
        }
        var copies: [URL] = []
        var failure: String?
        for file in files {
            do {
                if let copy = try SavedListFile.backUp(file.url, tag: file.missing > 0 ? "unreadable" : ""), file.missing > 0 { copies.append(copy) }
            } catch { failure = error.localizedDescription }
        }
        restoration.savingHeld = failure != nil
        report(Self.unreadableNotice(sessions: sessionsMissing, closed: closedMissing, copies: copies, failure: failure))
    }

    nonisolated static func unreadableNotice(sessions: Int, closed: Int, copies: [URL], failure: String?) -> UserFacingError {
        func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
        let what = [sessions > 0 ? count(sessions, "session") : nil, closed > 0 ? count(closed, "closed session") : nil]
            .compactMap { $0 }.joined(separator: " and ")
        let backup = failure.map { "Sandtrout couldn't make a backup copy (\($0)), so it leaves the files as they are: sessions you open or close now won't be remembered. Free some disk space, then open Sandtrout again." }
            ?? "The files as they were are kept: \(copies.map { abbreviateHome($0.path) }.joined(separator: ", "))."
        return UserFacingError(
            headline: "\(what) couldn't be read.",
            detail: "They may come from a newer Sandtrout. The others open as usual. \(backup) "
                + "Sandtrout won't clean up worktrees or checkpoints until it can read the whole list.")
    }

    // MARK: - Bringing sessions back

    /// Recreates the saved sessions, the one on screen first, one per turn of the main run loop
    /// so the window draws and takes input in between. Git runs off the main thread. Their agents
    /// start a few at a time (RestoredStart).
    ///
    /// `copies` is what the last run started and is still running. A session never starts while
    /// one of its own is: it is held, and comes back when the last of them has gone.
    func restoreSessions(oldCopies copies: OldCopies = OldCopies(), patience: TimeInterval = 10) async {
        guard restoration.isUnderWay else { return restoreMessages() }
        let first = restoration.firstOnScreen
        let sequence = restoration.sequence(first: first)
        // Asked for together, so the lookups for the rest run while the first is being made.
        let lookups = sequence.compactMap { id in
            restoration.waiting[id].map { spec in (id, Task<PreparedSessionLaunch, Never> { await self.prepareRestore(spec) }) }
        }
        var held: [UUID] = [], started = 0, inTurn: [UUID] = [], asleep = 0
        for (id, lookup) in lookups {
            let prepared = await lookup.value
            guard copies.blocking(id).isEmpty else { held.append(id); continue }
            let start = RestoredStart.of(prepared.spec, isFirst: id == first, midTurn: restoration.marks.sessions[id.uuidString]?.midTurn == true,
                                         started: started, memoryIsShort: memoryIsShort(), sleepsWhenIdle: AppSettings.autoSleepEnabled)
            bringBack(prepared, start)
            switch start {
            case .now: if prepared.spec.kind.isAgent, !prepared.spec.isCloud, prepared.spec.asleep != true { started += 1 }
            case .inTurn: inTurn.append(id)
            case .asleep: asleep += 1
            }
            await Self.betweenTerminals()
        }
        finishMovesCutOff()
        restoreMessages()
        restoration.isUnderWay = false
        if selectedID == nil { select(sessions.first { !$0.isNaib && !$0.spec.isSubagent }) }
        onStatusChange?()
        if !inTurn.isEmpty || asleep > 0 {
            EventLog.record("memory", "restored \(started) makers at once, \(inTurn.count) to start in turn, \(asleep) left asleep",
                            fields: ["action": "restore", "started": started, "in_turn": inTurn.count, "asleep": asleep])
            Task { await startInTurn(inTurn) }
        }
        guard !held.isEmpty else { return }
        Task { await bringBackHeld(held, copies: copies, patience: patience) }
    }

    private func prepareRestore(_ spec: LaunchSpec) async -> PreparedSessionLaunch {
        var spec = spec
        if let label = launchLabels.label(for: spec.id) { spec.label = label }
        return await SessionLaunchPreparation.prepare(spec, resume: true)
    }

    /// Wakes the agents still to start, the one the user looks at first, whenever fewer than
    /// `RestoredStart.atOnce` are starting. Once memory is short, those left stay asleep.
    func startInTurn(_ ids: [UUID], poll: Duration = .milliseconds(300)) async {
        var line = ids
        while true {
            let waiting = sessions.filter { line.contains($0.id) && $0.isAsleep && $0.startsByItself }
            guard !waiting.isEmpty else { return }
            if memoryIsShort() { return leaveAsleep(waiting) }
            let next = waiting.first { $0.id == selectedID } ?? waiting.min { (line.firstIndex(of: $0.id) ?? 0) < (line.firstIndex(of: $1.id) ?? 0) }
            if let next, startingAgents < RestoredStart.atOnce {
                line.removeAll { $0 == next.id }
                wake(next)
                await Self.betweenTerminals()
            } else {
                try? await Task.sleep(for: poll)
            }
        }
    }

    private var startingAgents: Int {
        sessions.filter {
            $0.kind.isAgent && !$0.spec.isCloud && $0.state == .starting && Date().timeIntervalSince($0.createdAt) < RestoredStart.startTakes
        }.count
    }

    private func leaveAsleep(_ agents: [TerminalSession]) {
        for session in agents {
            session.objectWillChange.send()
            session.startsByItself = false
        }
        EventLog.record("memory", "left \(agents.count) restored makers asleep: memory is short", fields: ["action": "restore", "asleep": agents.count])
        persist()
    }

    private func bringBack(_ prepared: PreparedSessionLaunch, _ start: RestoredStart) {
        var prepared = prepared
        if start != .now { prepared.spec.asleep = true }
        let id = prepared.spec.id
        guard restoration.waiting[id] != nil else { return }
        let marks = restoration.marks.sessions[id.uuidString]
        // Before it exists again: a save in between would otherwise list it twice.
        restoration.arrived(id)
        if prepared.spec.neverStarted == true, brain != nil { return bringBackUnstarted(prepared.spec) }
        let session = createRestored(prepared)
        if start == .inTurn {
            session.startsByItself = true
            // Saved as asleep a moment ago, when it was made.
            persist()
        }
        marks?.apply(to: session)
        restoreTyped(session)
        // A cloud agent is only marked when its server cut it off (ServerRestart).
        if marks?.midTurn == true, Self.canBeInterrupted(session.spec) || (session.spec.isCloud && session.spec.canResume) { interrupted.insert(id) }
        // The first one is what the user sees while the rest come; their own choice stands.
        if selectedID == nil, !session.isNaib, !session.spec.isSubagent { select(session) }
    }

    /// Sessions whose old copy outlived the sweep, SIGKILL included: rare, and starting them
    /// anyway would put two agents on one conversation. The user is told once.
    private func bringBackHeld(_ ids: [UUID], copies: OldCopies, patience: TimeInterval) async {
        var held = ids
        let started = Date()
        var told = false
        while !held.isEmpty {
            try? await Task.sleep(for: .milliseconds(told ? 2000 : 250))
            copies.stopOrphans()
            for id in held where copies.blocking(id).isEmpty {
                held.removeAll { $0 == id }
                guard let spec = restoration.waiting[id] else { continue }
                let prepared = await prepareRestore(spec)
                bringBack(prepared, .of(prepared.spec, isFirst: false, midTurn: true, started: 0, memoryIsShort: memoryIsShort(), sleepsWhenIdle: false))
                if let session = sessions.first(where: { $0.id == id }) { rearmContinue(session) }
                releaseHeldMessages(for: id)
                onStatusChange?()
            }
            guard !told, !held.isEmpty, Date().timeIntervalSince(started) >= patience else { continue }
            told = true
            let specs = held.compactMap { restoration.waiting[$0] }
            report(Self.heldNotice(specs.map(\.label), processes: held.flatMap(copies.blocking)))
        }
    }

    nonisolated static func heldNotice(_ labels: [String], processes: [TrackedProcess]) -> UserFacingError {
        let names = labels.map { "@" + $0 }.joined(separator: ", ")
        let pids = Set(processes.map(\.pid)).sorted().map(String.init).joined(separator: " ")
        return UserFacingError(
            headline: "\(names) can't come back yet.",
            detail: "What \(labels.count == 1 ? "it" : "they") ran before Sandtrout restarted is still running, and two copies would write to one conversation. "
                + "\(labels.count == 1 ? "It opens" : "They open") by \(labels.count == 1 ? "itself" : "themselves") once that has stopped. To stop it now, run: kill -9 \(pids)")
    }

    /// Lets the window draw and take input, and libghostty's IO thread open the terminal's pty:
    /// making the next surface would otherwise wait for that pty with the main thread held.
    static func betweenTerminals() async {
        let deadline = Date().addingTimeInterval(SurfacePtys.settleTimeout)
        repeat { try? await Task.sleep(for: .milliseconds(2)) } while !SurfacePtys.hasSettled() && Date() < deadline
    }

    // MARK: - Marks

    /// A cloud agent works on through a restart, and Naib acts on the user's words alone, so
    /// neither is told to carry on. An agent with no conversation has nothing to continue.
    static func canBeInterrupted(_ spec: LaunchSpec) -> Bool {
        spec.kind.isAgent && !spec.isCloud && spec.naib != true && spec.canResume
    }

    /// In the middle of a turn, waiting on an answer included; "at its prompt" is not.
    static func isMidTurn(_ session: TerminalSession) -> Bool {
        guard canBeInterrupted(session.spec), !session.isAsleep else { return false }
        if session.state == .working { return true }
        guard case .needsInput(let reason) = session.state, !TerminalSession.isUsersOwn(reason) else { return false }
        return session.hasHookApproval || session.pendingRequest != nil || session.pendingQuestion != nil || session.pendingPlan != nil
    }

    func currentMarks() -> RestartState {
        var marks = RestartState(selected: selectedID ?? restoration.marks.selected)
        for id in restoration.waiting.keys { marks.sessions[id.uuidString] = restoration.marks.sessions[id.uuidString] }
        for session in sessions {
            marks.sessions[session.id.uuidString] = SessionMarks(session, midTurn: interrupted.contains(session.id) || Self.isMidTurn(session))
        }
        return marks
    }

    /// Something the marks are made of may have changed: they are looked at in half a second, once
    /// for everything that changes until then. Agents at work change many times a second, and
    /// gathering every session's marks each time kept the main thread busy.
    func marksMayHaveChanged() {
        guard marksWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.marksWork = nil
                self?.persistMarks()
            }
        }
        marksWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Saves the marks when they changed, so a crash loses at most the last moment's.
    func persistMarks() {
        guard mayPersist else { return }
        let marks = currentMarks()
        guard marks != savedMarks else { return }
        savedMarks = marks
        let url = marksFile
        Self.persistQueue.async { marks.write(to: url) }
    }

    // MARK: - Interrupted agents

    nonisolated static let continuePrompt = "Sandtrout restarted while you were in the middle of this. Continue where you left off."

    nonisolated static let continueOnServer = "The server restarted while you were in the middle of this. Continue where you left off."

    /// The agents the offer is about: cut off mid-turn and not at work again since.
    var interruptedSessions: [TerminalSession] { sessions.filter { interrupted.contains($0.id) } }

    /// The user pressed Continue. Each agent gets the prompt once it is ready for one.
    func continueInterrupted() {
        let agents = interruptedSessions
        interrupted = []
        var gone: [String] = []
        for session in agents {
            if session.isExitedProcess { gone.append("@" + session.label); continue }
            session.record(.note, "Told to continue after the restart")
            _ = session.deliver(session.spec.isCloud ? Self.continueOnServer : Self.continuePrompt, from: nil)
        }
        persistMarks()
        guard !gone.isEmpty else { return }
        report(UserFacingError(headline: "Couldn't continue \(gone.joined(separator: ", ")).",
                               detail: "\(gone.count == 1 ? "It has" : "They have") exited. Restart \(gone.count == 1 ? "it" : "them") first, then ask again."))
    }

    func dismissInterrupted() {
        interrupted = []
        persistMarks()
    }
}
