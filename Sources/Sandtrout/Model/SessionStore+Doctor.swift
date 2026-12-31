import Foundation

/// Gathers `Doctor`'s inputs: what only the main actor knows first, then the files (a day of
/// events.jsonl, the worktree ledger, Claude's config) off it. On demand only: nothing here
/// runs unless the user or Naib asks.
extension SessionStore {
    /// `ledger` and `claudeConfig` are only ever read.
    func doctor(now: Date = Date(), ledger: URL = WorktreeLedger.url,
                claudeConfig: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json"),
                linkCheck: @escaping @MainActor () async -> String? = { TestHost.isActive ? nil : await ServerLinkCheck.run() },
                completion: @escaping @MainActor (String) -> Void) {
        var snapshot = Doctor.Snapshot()
        snapshot.now = now
        snapshot.build = BuildInfo.current.summary
        let steward = Steward.shared
        snapshot.uptime = steward.uptime
        snapshot.footprint = SandtroutFootprint.current()
        snapshot.notifications = notifier.counts
        let agents = sessions.filter(\.kind.isAgent)
        snapshot.agents = agents.map { ($0.label, $0.kind.rawValue, $0.isAsleep) }
        snapshot.crashLooping = agents.filter { startupHealth.isCrashLooping($0.id, now: now) }.map(\.label)
        let helpers = steward.helperCounts()
        for agent in agents { if let count = helpers[agent.id] { snapshot.helpers[agent.label] = count } }
        let browser = ProcessUsage.browserProcesses()
        snapshot.browser = (AgentBrowser.shared.isRunning, browser.count, browser.footprint)
        snapshot.browserIdle = AgentBrowser.shared.isIdle
        let live = Set(sessions.map(\.spec.workPath)), known = leftoverKnowledge()
        let channelsOn = Self.channelsEnabled
        let htPath = AgentIntegration.htPath
        DispatchQueue.global(qos: .utility).async {
            let idle = WorktreeLedger.load(from: ledger).filter { !live.contains($0.path) && FileManager.default.fileExists(atPath: $0.path) }
            snapshot.idleWorktrees = idle.map(\.created)
            snapshot.keptWorktrees = Self.whyKept(idle, known: known, now: now)
            let config = try? Data(contentsOf: claudeConfig)
            snapshot.channels = Doctor.channels(enabled: channelsOn, claudeConfig: config, htPath: htPath)
            snapshot.cloud = CloudDoctor.gather(now: now).map(CloudDoctor.lines) ?? []
            let events = EventLog.read(since: now.addingTimeInterval(-Doctor.window))
            Task { @MainActor [snapshot] in
                var snapshot = snapshot
                if let line = await linkCheck() { snapshot.cloud.append(line) }
                completion(Doctor.report(snapshot, events: events))
            }
        }
    }
    /// The oldest ones the janitor hasn't cleared, and what its own plan says about them. Few,
    /// because each costs several git commands.
    nonisolated static func whyKept(_ idle: [WorktreeRecord], known: WorktreeJanitor.Known, now: Date, most: Int = 3) -> [String] {
        let old = idle.filter { now.timeIntervalSince($0.created) > WorktreeJanitor.keepFor }.sorted { $0.created < $1.created }.prefix(most)
        return old.map { record in
            let decision = WorktreeScanner.decision(record, inUse: known.live.contains(record.path), closed: known.closed[record.path],
                                                    base: record.base ?? known.bases[record.path], now: now)
            return (record.path as NSString).lastPathComponent + " " + decision.text
        }
    }
}
