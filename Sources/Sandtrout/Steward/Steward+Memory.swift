import Foundation

/// The memory guard: looks at memory more often while it is short, puts the largest idle agents
/// to sleep one at a time, and tells an agent whose processes take a large share of the Mac.
extension Steward {
    var isMemoryShort: Bool { gauge.level >= .warning }

    // MARK: - Looking

    /// Reads memory (and, while it is short, every tree's footprint) off the main thread, acts on
    /// it, and books the next look.
    func checkMemory() {
        memoryCheck?.cancel()
        memoryCheck = nil
        guard !isCheckingMemory else { memoryCheckIsDue = true; return }
        isCheckingMemory = true
        let measured = isMemoryShort ? trees : [:]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reading = MemoryReading.now()
            let footprints = measured.mapValues { pids in pids.reduce(UInt64(0)) { $0 + (ProcessUsage.read($1)?.footprint ?? 0) } }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isCheckingMemory = false
                    self.noteMemory(reading, footprints: footprints, now: Date())
                    self.bookMemoryCheck()
                }
            }
        }
    }

    private func bookMemoryCheck() {
        let wait = memoryCheckIsDue ? 0 : gauge.interval
        memoryCheckIsDue = false
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.checkMemory() } }
        memoryCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    func noteMemory(_ reading: MemoryReading, footprints: [UUID: UInt64] = [:], now: Date) {
        if gauge.update(reading, now: now) {
            logMemory("level", "memory is \(gauge.level == .normal ? "no longer short" : gauge.level == .critical ? "critically short" : "short")", reading: reading)
            conditionsChanged()
        } else if queuedLaunches > 0 {
            drainLaunches()
        }
        settleSleeper(footprints, now: now)
        warnHogs(footprints, total: reading.total, now: now)
        sleepLargest(footprints, reading: reading, now: now)
    }

    private func logMemory(_ action: String, session: String? = nil, _ text: String, reading: MemoryReading? = nil, bytes: UInt64? = nil) {
        var fields: [String: Any] = ["action": action, "level": gauge.level.rawValue]
        if let reading {
            fields["pressure"] = reading.pressure.rawValue
            fields["available"] = reading.available
        }
        if let bytes { fields["bytes"] = bytes }
        EventLog.record("memory", session: session, text, fields: fields)
    }

    // MARK: - Sleeping idle agents

    private func settleSleeper(_ footprints: [UUID: UInt64], now: Date) {
        guard let id = sleeper.pendingID else { return }
        let session = store?.sessions.first { $0.id == id }
        // Closed meanwhile, or its terminal has no process left to measure: all of it is back.
        let footprint = session == nil || trees[id] == nil ? 0 : footprints[id]
        // Not measured this time (memory had just stopped being short): only its time can run out.
        guard let outcome = sleeper.check(footprint: footprint ?? .max, asleep: session?.isAsleep ?? true, now: now) else { return }
        logMemory("slept", session: session?.label, "sleeping freed \(Self.size(outcome.freed))", bytes: outcome.freed)
    }

    private func sleepLargest(_ footprints: [UUID: UInt64], reading: MemoryReading, now: Date) {
        guard AppSettings.memorySleepEnabled, gauge.current >= .warning, sleeper.isReady(now: now), let store,
              !store.restoration.isUnderWay else { return }
        let awake = heldAwakeIDs(store), quietCPU = SleepTracker().quietCPU
        let candidates = store.sessions.compactMap { session -> PressureSleeper.Candidate? in
            guard session.kind.isAgent, session.state == .idle, !awake.contains(session.id), let footprint = footprints[session.id],
                  let work = workCPU[session.id], work < quietCPU else { return nil }
            return .init(id: session.id, footprint: footprint, quietFor: now.timeIntervalSince(max(session.stateChangedAt, session.lastViewedAt)))
        }
        // The full check reads the screen, so it goes down the list only as far as it has to.
        for id in sleeper.order(candidates, level: gauge.current, now: now) {
            guard let session = store.sessions.first(where: { $0.id == id }), store.canSleepForMemory(session) else { continue }
            store.sleep(session)
            guard session.isAsleep else { sleeper.skip(id, now: now); continue }
            let footprint = footprints[id] ?? 0
            sleeper.began(id, footprint: footprint, now: now)
            logMemory("sleep", session: session.label, "put @\(session.label) to sleep to free \(Self.size(footprint))", reading: reading, bytes: footprint)
            return
        }
    }

    // MARK: - One agent taking too much

    private func warnHogs(_ footprints: [UUID: UInt64], total: UInt64, now: Date) {
        guard let store else { return }
        hogs.keep(Set(store.sessions.map(\.id)))
        for session in store.sessions where session.kind.isAgent && !session.spec.isCloud && !session.isAsleep {
            guard let footprint = footprints[session.id],
                  hogs.update(session.id, footprint: footprint, total: total, level: gauge.level, now: now) else { continue }
            logMemory("notice", session: session.label, "told @\(session.label) that its processes use \(Self.size(footprint))", bytes: footprint)
            store.tellOfMemoryUse(session, footprint: footprint, total: total)
        }
    }

    // MARK: - Held launches

    /// Says that a launch waits: in the log, and for one the user made, on screen with a way past.
    func noteHeld(_ launch: QueuedLaunch) {
        let why = launchBlocker(capped: !launch.byUser) ?? "memory is short"
        logMemory("hold", session: launch.label, "\(launch.name) waits to start: \(why)")
        guard launch.byUser, !isAskingAboutLaunch, let store else { return }
        isAskingAboutLaunch = true
        let takeBack = store.askToStartAnyway(launch.name, why: why) { [weak self] startsNow in
            guard let self else { return }
            self.isAskingAboutLaunch = false
            self.takeBackQuestion = nil
            if startsNow { self.startHeldByHand() }
        }
        // Without a window the answer has come already, and there is nothing to take back.
        if isAskingAboutLaunch { takeBackQuestion = takeBack }
    }

    /// Room came, so there is nothing left to ask.
    func dropLaunchQuestion() {
        let takeBack = takeBackQuestion
        takeBackQuestion = nil
        takeBack?()
    }

    func logStartedByHand(_ launch: QueuedLaunch) {
        logMemory("override", session: launch.label, "\(launch.name) was started by hand although memory is short")
    }

    static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }
}
