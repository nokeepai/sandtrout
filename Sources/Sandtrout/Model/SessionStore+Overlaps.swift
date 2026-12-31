import Foundation

/// Conflict watch bookkeeping: at most one scan per repository at a time.
struct OverlapWatch {
    /// Repositories with a scan due, and the agents whose finished turns asked for it.
    var pending: [String: Set<UUID>] = [:]
    var running: Set<String> = []
    var notes = OverlapNotes()
    /// By main checkout: its GitHub address, or "" when it has none. Two checkouts of one repository
    /// are one project.
    var remotes: [String: String] = [:]
}

/// "Conflicts with @bravo", with the files in its tooltip.
struct OverlapBadge: Equatable {
    let title: String
    let detail: String
}

extension TerminalSession {
    /// Overlapping agents by label, for list_terminals.
    var conflictsByLabel: [String: [String]]? {
        let named = overlapPartners
        return named.isEmpty ? nil : Dictionary(named.map { ($0.label, $0.files) }) { first, _ in first }
    }

    /// Agents sharing a workspace are named together: "Conflicts with @a, @b".
    var overlapBadge: OverlapBadge? {
        var workspaces: [(path: String, labels: [String], files: [String])] = []
        for partner in overlapPartners {
            if let index = workspaces.firstIndex(where: { $0.path == partner.path }) {
                workspaces[index].labels.append(partner.label)
            } else {
                workspaces.append((partner.path, [partner.label], partner.files))
            }
        }
        guard let first = workspaces.first else { return nil }
        func names(_ labels: [String]) -> String { labels.map { "@" + $0 }.joined(separator: ", ") }
        let others = workspaces.dropFirst().reduce(0) { $0 + $1.labels.count }
        let title = "Conflicts with " + names(first.labels) + (others > 0 ? " +\(others)" : "")
        let detail = workspaces.map { "Conflicts with \(names($0.labels)): " + $0.files.joined(separator: ", ") }.joined(separator: "\n")
        return OverlapBadge(title: title, detail: detail)
    }

    private var overlapPartners: [(label: String, path: String, files: [String])] {
        // Usually none, and each other session's path costs a copy of its spec.
        guard let store, !overlaps.isEmpty else { return [] }
        return store.sessions.compactMap { other in overlaps[other.id].map { (other.label, other.overlapWorkspace, $0) } }
    }

    /// The checkout it works in. A server agent's `workPath` can be that of an agent here, and
    /// two of them in one checkout there can have different ones, so theirs is named by the server.
    var overlapWorkspace: String {
        spec.isCloud ? "server:" + (serverWork?.facts.checkout ?? spec.workPath) : spec.workPath
    }
}

extension SessionStore {
    /// New worktrees get the main checkout's `.worktreeinclude` folders, cloned in the
    /// background; the agent starts without waiting, and the outcome lands on its timeline.
    func warmWorktree(_ session: TerminalSession) {
        let path = session.spec.workPath
        DispatchQueue.global(qos: .utility).async { [weak session] in
            let result = WorktreeInclude.warm(path)
            guard !result.copied.isEmpty || !result.failed.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !result.copied.isEmpty { session?.record(.note, "Cloned from the main checkout: " + result.copied.joined(separator: ", ")) }
                    if !result.failed.isEmpty { session?.record(.note, "Couldn't copy from the main checkout: " + result.failed.joined(separator: ", ")) }
                }
            }
        }
    }

    /// An agent finished a turn: compare its workspace with every other live agent's in the
    /// same repository, a few seconds later so turns ending together share one scan.
    func watchOverlaps(_ session: TerminalSession, from previous: AgentState) {
        guard previous == .working, session.kind.isAgent, !session.isNaib else { return }
        // `BrainWorkWatch` reads it when the service says that its turn ended.
        guard !session.isOnBrain else { return }
        if session.spec.isCloud {
            // Its files are read there first; `serverWorkRead` compares them. A turn that failed left some too.
            switch session.state {
            case .idle, .failed: CloudSessions.active?.turnEnded(session)
            default: break
            }
            return
        }
        guard session.state == .idle, let repo = session.git?.mainRoot else { return }
        let due = overlapWatch.pending[repo] != nil
        overlapWatch.pending[repo, default: []].insert(session.id)
        if !due, !overlapWatch.running.contains(repo) { scheduleOverlapScan(repo) }
    }

    /// A closed session no longer overlaps anyone.
    func forgetOverlaps(with session: TerminalSession) {
        for other in sessions where other.overlaps[session.id] != nil { other.overlaps[session.id] = nil }
        let workspace = session.overlapWorkspace
        if !sessions.contains(where: { $0.id != session.id && $0.overlapWorkspace == workspace }) { overlapWatch.notes.forget(workspace) }
    }

    private func scheduleOverlapScan(_ repo: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { self?.scanOverlaps(repo) }
        }
    }

    private func scanOverlaps(_ repo: String) {
        guard !overlapWatch.running.contains(repo), let finished = overlapWatch.pending.removeValue(forKey: repo) else { return }
        compareAcrossMachines(finished)
        let live = watchedAgents.filter { !$0.spec.isCloud && $0.git?.mainRoot == repo }
        let workspaces = live.map(\.spec.workPath)
        let focus = Set(live.filter { finished.contains($0.id) }.map(\.spec.workPath))
        guard Set(workspaces).count > 1, !focus.isEmpty else { return }
        overlapWatch.running.insert(repo)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let pairs = Overlaps.scan(workspaces, focus: focus)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.applyOverlaps(pairs, finished: finished)
                    self.overlapWatch.running.remove(repo)
                    if self.overlapWatch.pending[repo] != nil { self.scheduleOverlapScan(repo) }
                }
            }
        }
    }

    /// Agents the conflict watch compares: live, here or on the server, and not Naib.
    private var watchedAgents: [TerminalSession] {
        sessions.filter { session in
            guard session.kind.isAgent, !session.isNaib else { return false }
            if case .exited = session.state { return false }
            return true
        }
    }

    /// Marks every agent in each conflicting workspace, and sends one note per workspace pair:
    /// from the workspace whose agents just finished, to one agent in the other, preferring one
    /// at rest, then the most recently active.
    func applyOverlaps(_ pairs: [Overlaps.Pair], finished: Set<UUID>) {
        let agents = watchedAgents
        for pair in pairs {
            let left = agents.filter { $0.overlapWorkspace == pair.a }, right = agents.filter { $0.overlapWorkspace == pair.b }
            guard !left.isEmpty, !right.isEmpty else { continue }
            let files = pair.files.isEmpty ? nil : pair.files
            for a in left {
                for b in right where a !== b {
                    if a.overlaps[b.id] != files { a.overlaps[b.id] = files }
                    if b.overlaps[a.id] != files { b.overlaps[a.id] = files }
                }
            }
            let (side, others) = left.contains { finished.contains($0.id) } ? (left, right) : (right, left)
            let authors = side.filter { finished.contains($0.id) }
            // Nobody finished: the work of a turn still going on only marks the agents.
            guard !authors.isEmpty, !pair.files.isEmpty else { continue }
            // In one checkout on the server both sides are the same agents.
            let readers = others.filter { other in !authors.contains { $0 === other } }
            // An agent of the service would take it for the owner's own words, and be woken by each Mac.
            guard let reader = readers.filter({ !$0.isOnBrain }).max(by: { ($0.atRest ? 1 : 0, $0.stateChangedAt) < ($1.atRest ? 1 : 0, $1.stateChangedAt) }),
                  overlapWatch.notes.shouldTell(pair.a, pair.b, files: pair.files) else { continue }
            let named = Self.names(authors, for: reader)
            let shown = pair.files.prefix(5).joined(separator: ", ") + (pair.files.count > 5 ? " and \(pair.files.count - 5) more" : "")
            _ = reader.send("\(named) just finished changes to \(shown) that overlap yours; check before continuing.", now: false)
        }
    }

    /// A server agent hears only the names of agents it can see (BridgeScope).
    private static func names(_ authors: [TerminalSession], for reader: TerminalSession) -> String {
        let project = CloudRegistry.project(of: reader.id)
        let seen = reader.spec.isCloud ? authors.filter { project != nil && CloudRegistry.project(of: $0.id) == project } : authors
        return seen.isEmpty ? "Another maker" : seen.map { "@" + $0.label }.joined(separator: ", ")
    }

    // MARK: - Agents on the server

    /// What a server agent's checkout holds, just read there. Mid-turn it marks the agents that share
    /// files with it; the first reading after a turn also sends the note.
    func serverWorkRead(_ session: TerminalSession, _ facts: WorkFacts, at now: Date = Date(), turnEnded: Bool) {
        session.serverWork = ServerWork(facts: facts, readAt: now)
        guard facts.files != nil else { return }
        let finished: Set<UUID> = turnEnded ? [session.id] : []
        learnRemotes(watchedAgents) { [weak self, weak session] in
            guard let self, let session else { return }
            self.applyOverlaps(self.serverPairs(of: session), finished: finished)
        }
        if turnEnded { compareAcrossMachines(finished) }
    }

    /// The checkout of `session` against every other one its project has on the server, by the
    /// latest reading of each, and against itself when several agents work in it.
    private func serverPairs(of session: TerminalSession) -> [Overlaps.Pair] {
        guard let files = session.serverWork?.facts.files else { return [] }
        let own = session.overlapWorkspace
        let others = watchedAgents.filter { $0 !== session && $0.spec.isCloud && isSameProject($0, session) }
        return Dictionary(grouping: others, by: \.overlapWorkspace).sorted { $0.key < $1.key }.compactMap { place, agents in
            guard place != own else { return Overlaps.Pair(a: own, b: own, files: Overlaps.shared(files, files)) }
            let latest = agents.compactMap(\.serverWork).filter { $0.facts.files != nil }.max { $0.readAt < $1.readAt }
            return latest?.facts.files.map { Overlaps.Pair(a: own, b: place, files: Overlaps.shared(files, $0)) }
        }
    }

    /// Agents that finished, on either machine, against those of their project on the other one.
    /// The Mac's files are read now, so this is for ended turns only.
    private func compareAcrossMachines(_ finished: Set<UUID>) {
        learnRemotes(watchedAgents) { [weak self] in
            guard let self else { return }
            let agents = self.watchedAgents
            let server = agents.filter { $0.spec.isCloud && $0.serverWork?.facts.files != nil }
            let couples = agents.filter { !$0.spec.isCloud }.flatMap { mac in
                server.filter { (finished.contains($0.id) || finished.contains(mac.id)) && self.isSameProject($0, mac) }.map { (mac: mac, server: $0) }
            }
            guard !couples.isEmpty else { return }
            let targets = Set(couples.map { WorkspaceStats.Target($0.mac.spec) })
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let changed = targets.reduce(into: [String: [String]]()) { $0[$1.path] = WorkspaceStats.shared.changedPaths($1) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let pairs = Self.pairs(couples.map { ($0.mac.overlapWorkspace, $0.server) }, changed: changed)
                        self?.applyOverlaps(pairs, finished: finished)
                    }
                }
            }
        }
    }

    /// Each Mac checkout with each server checkout once, by the latest reading there.
    static func pairs(_ couples: [(mac: String, server: TerminalSession)], changed: [String: [String]]) -> [Overlaps.Pair] {
        Dictionary(grouping: couples) { [$0.mac, $0.server.overlapWorkspace] }.sorted { $0.key.lexicographicallyPrecedes($1.key) }.compactMap { key, same in
            let latest = same.compactMap(\.server.serverWork).max { $0.readAt < $1.readAt }
            guard let here = changed[key[0]], let there = latest?.facts.files else { return nil }
            return Overlaps.Pair(a: key[0], b: key[1], files: Overlaps.shared(here, there))
        }
    }

    private func isSameProject(_ one: TerminalSession, _ other: TerminalSession) -> Bool {
        guard let a = one.git?.mainRoot, let b = other.git?.mainRoot else { return false }
        guard a != b else { return true }
        return overlapWatch.remotes[a].map { !$0.isEmpty && $0 == overlapWatch.remotes[b] } ?? false
    }

    /// Runs `then` once every agent's repository has its address: at once when all are known.
    private func learnRemotes(_ agents: [TerminalSession], then: @escaping @MainActor () -> Void) {
        let missing = Set(agents.compactMap { $0.git?.mainRoot }).filter { overlapWatch.remotes[$0] == nil }
        guard !missing.isEmpty else { return then() }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = missing.reduce(into: [String: String]()) {
                $0[$1] = CloudTransport.origin(of: $1).flatMap(CloudTransport.httpsCloneURL)?.lowercased() ?? ""
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.overlapWatch.remotes.merge(found) { _, new in new }
                    then()
                }
            }
        }
    }
}
