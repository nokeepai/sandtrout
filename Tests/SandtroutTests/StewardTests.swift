import Darwin
import XCTest
@testable import Sandtrout

/// The steward's rules: bands, admission, escalations, sleep, the heavy-job semaphore, and what
/// macOS lets a same-user app do to another process's priority.
final class StewardTests: XCTestCase {
    // MARK: Bands

    func testFocusedWinsOverEveryState() {
        for state in [AgentState.working, .idle, .needsInput("approve"), .exited(0)] {
            XCTAssertEqual(StewardRules.band(state: state, isAgent: true, focused: true), .focused)
        }
    }

    func testHiddenAgentBands() {
        XCTAssertEqual(StewardRules.band(state: .working, isAgent: true, focused: false), .working)
        XCTAssertEqual(StewardRules.band(state: .starting, isAgent: true, focused: false), .working)
        XCTAssertEqual(StewardRules.band(state: .needsInput("approve"), isAgent: true, focused: false), .waiting)
        XCTAssertEqual(StewardRules.band(state: .idle, isAgent: true, focused: false), .idle)
        XCTAssertEqual(StewardRules.band(state: .failed("x"), isAgent: true, focused: false), .idle)
    }

    func testHiddenShellsAndServersCountAsWorking() {
        XCTAssertEqual(StewardRules.band(state: .running, isAgent: false, focused: false), .working)
        XCTAssertEqual(StewardRules.band(state: .idle, isAgent: false, focused: false), .working)
    }

    func testOnlyRestingSessionsAreLoweredUnlessHot() {
        XCTAssertFalse(StewardRules.shouldLower(.focused, thermal: .critical))
        XCTAssertFalse(StewardRules.shouldLower(.working, thermal: .fair))
        XCTAssertTrue(StewardRules.shouldLower(.working, thermal: .serious))
        XCTAssertTrue(StewardRules.shouldLower(.waiting, thermal: .nominal))
        XCTAssertTrue(StewardRules.shouldLower(.idle, thermal: .nominal))
    }

    // MARK: Admission

    func testEstimateIsP75WithMargin() {
        let gb: UInt64 = 1 << 30
        XCTAssertEqual(Admission.estimate([gb, 2 * gb, 3 * gb, 4 * gb]), 3 * gb * 6 / 5)
        XCTAssertEqual(Admission.estimate([0, 0]), Admission.defaultAgentFootprint * 6 / 5)
    }

    func testNormalPressureAdmitsEvenWhenFreeMemoryLooksLow() {
        // macOS keeps "free" low on purpose; its pressure level is the real signal.
        XCTAssertTrue(Admission.admits(available: 100 << 20, pressure: .normal, estimate: 2 << 30, reserved: 2,
                                       activeAgents: 3, maxActiveAgents: nil))
    }

    func testUnderWarningAdmissionNeedsHeadroomForReservedLaunchesToo() {
        let estimate: UInt64 = 600 << 20
        XCTAssertTrue(Admission.admits(available: 1 << 30, pressure: .warning, estimate: estimate, activeAgents: 3, maxActiveAgents: nil))
        XCTAssertFalse(Admission.admits(available: 1 << 30, pressure: .warning, estimate: estimate, reserved: 1,
                                        activeAgents: 3, maxActiveAgents: nil))
        XCTAssertEqual(Admission.blocker(available: 500 << 20, pressure: .warning, estimate: estimate, activeAgents: 0, maxActiveAgents: nil),
                       "memory is short")
    }

    func testAdmissionStopsWhenCriticalAndAtTheCap() {
        let plenty: UInt64 = 32 << 30
        XCTAssertFalse(Admission.admits(available: plenty, pressure: .critical, estimate: 1, activeAgents: 0, maxActiveAgents: nil))
        XCTAssertEqual(Admission.blocker(available: plenty, pressure: .normal, estimate: 1, activeAgents: 4, maxActiveAgents: 4),
                       "4 makers are already working (the cap)")
        XCTAssertTrue(Admission.admits(available: plenty, pressure: .normal, estimate: 1, activeAgents: 3, maxActiveAgents: 4))
    }

    // MARK: Memory guard

    /// A whole second, so adding seconds to it is exact.
    private let moment = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func reading(_ pressure: MemoryPressure, _ share: Double, of ram: UInt64 = 24) -> MemoryReading {
        MemoryReading(pressure: pressure, available: UInt64(Double(ram << 30) * share), total: ram << 30)
    }

    func testTheGaugesLinesAreSharesOfTheRAMInstalled() {
        for ram: UInt64 in [8, 16, 24, 64] {
            func level(_ pressure: MemoryPressure, _ share: Double) -> MemoryPressure {
                var gauge = MemoryGauge()
                _ = gauge.update(reading(pressure, share, of: ram), now: Date())
                return gauge.level
            }
            XCTAssertEqual(level(.normal, 0.081), .normal, "\(ram) GB")
            XCTAssertEqual(level(.normal, 0.079), .warning, "\(ram) GB")
            XCTAssertEqual(level(.normal, 0.01), .warning, "headroom alone is never critical")
            XCTAssertEqual(level(.warning, 0.5), .warning, "the kernel's word counts whatever is free")
            XCTAssertEqual(level(.warning, 0.041), .warning, "\(ram) GB")
            XCTAssertEqual(level(.warning, 0.039), .critical, "\(ram) GB")
            XCTAssertEqual(level(.critical, 0.5), .critical)
        }
        var gauge = MemoryGauge()
        XCTAssertFalse(gauge.update(MemoryReading(pressure: .normal, available: 0, total: 24 << 30), now: Date()), "a failed read says nothing")
    }

    func testTheGaugeRisesAtOnceAndFallsOnlyAfterACalmStretch() {
        var gauge = MemoryGauge()
        let start = moment
        XCTAssertEqual(gauge.interval, MemoryGauge.idleInterval)
        XCTAssertTrue(gauge.update(reading(.normal, 0.07), now: start))
        XCTAssertEqual(gauge.interval, MemoryGauge.shortInterval)
        // Over the line it rose at, under the one it falls at.
        XCTAssertFalse(gauge.update(reading(.normal, 0.10), now: start + 60))
        XCTAssertEqual(gauge.current, .warning)
        XCTAssertFalse(gauge.update(reading(.normal, 0.13), now: start + 70))
        XCTAssertEqual(gauge.current, .normal, "nothing more has to be freed")
        XCTAssertEqual(gauge.level, .warning)
        XCTAssertFalse(gauge.update(reading(.normal, 0.11), now: start + 80), "short again: the calm starts over")
        XCTAssertFalse(gauge.update(reading(.normal, 0.13), now: start + 91))
        XCTAssertFalse(gauge.update(reading(.normal, 0.13), now: start + 110))
        XCTAssertTrue(gauge.update(reading(.normal, 0.13), now: start + 111))
        XCTAssertEqual(gauge.level, .normal)

        XCTAssertTrue(gauge.update(reading(.critical, 0.13), now: start + 200))
        XCTAssertFalse(gauge.update(reading(.warning, 0.05), now: start + 230))
        XCTAssertEqual(gauge.current, .critical, "critical has a higher line to fall at too")
    }

    func testTheLargestQuietAgentSleepsFirst() {
        let sleeper = PressureSleeper(), now = moment
        let small = UUID(), big = UUID(), busy = UUID(), tiny = UUID()
        let agents: [PressureSleeper.Candidate] = [
            .init(id: small, footprint: 1 << 30, quietFor: 3600), .init(id: big, footprint: 3 << 30, quietFor: 301),
            .init(id: busy, footprint: 5 << 30, quietFor: 130), .init(id: tiny, footprint: 100 << 20, quietFor: 3600),
        ]
        XCTAssertEqual(sleeper.order(agents, level: .warning, now: now), [big, small])
        XCTAssertEqual(sleeper.order(agents, level: .critical, now: now), [busy, big, small])
        XCTAssertEqual(sleeper.order(agents, level: .normal, now: now), [])
    }

    func testTheNextAgentSleepsOnlyOnceTheLastOnesMemoryIsBack() {
        var sleeper = PressureSleeper()
        let id = UUID(), start = moment
        sleeper.began(id, footprint: 4 << 30, now: start)
        XCTAssertFalse(sleeper.isReady(now: start + 5))
        XCTAssertNil(sleeper.check(footprint: 4 << 30, asleep: true, now: start + 5))
        XCTAssertEqual(sleeper.check(footprint: 1 << 30, asleep: true, now: start + 8), PressureSleeper.Outcome(id: id, freed: 3 << 30))
        XCTAssertFalse(sleeper.isReady(now: start + 17), "the Mac needs a moment to show it")
        XCTAssertTrue(sleeper.isReady(now: start + 18))

        // One that never lets go doesn't hold back the rest for good.
        sleeper.began(id, footprint: 4 << 30, now: start + 20)
        XCTAssertNil(sleeper.check(footprint: .max, asleep: true, now: start + 64))
        XCTAssertEqual(sleeper.check(footprint: .max, asleep: true, now: start + 65)?.freed, 0)

        // One that wouldn't sleep is left alone.
        sleeper.began(id, footprint: 4 << 30, now: start + 80)
        XCTAssertNotNil(sleeper.check(footprint: 4 << 30, asleep: false, now: start + 88))
        let again = [PressureSleeper.Candidate(id: id, footprint: 4 << 30, quietFor: 3600)]
        XCTAssertEqual(sleeper.order(again, level: .critical, now: start + 600), [])
        XCTAssertEqual(sleeper.order(again, level: .critical, now: start + 688), [id])
    }

    func testAnAgentTakingALargeShareIsToldOnceAndAtMostHourly() {
        var hogs = HogWatch()
        let id = UUID(), start = moment, total: UInt64 = 24 << 30, big: UInt64 = 10 << 30
        XCTAssertFalse(hogs.update(id, footprint: big, total: total, level: .normal, now: start), "there is room for it")
        XCTAssertFalse(hogs.update(id, footprint: 9 << 30, total: total, level: .warning, now: start))
        XCTAssertTrue(hogs.update(id, footprint: big, total: total, level: .warning, now: start))
        XCTAssertFalse(hogs.update(id, footprint: 12 << 30, total: total, level: .critical, now: start + 7200), "still the same episode")
        XCTAssertTrue(hogs.update(UUID(), footprint: big, total: total, level: .warning, now: start), "each maker by itself")
        XCTAssertFalse(hogs.update(id, footprint: 1 << 30, total: total, level: .warning, now: start + 7300))
        XCTAssertTrue(hogs.update(id, footprint: big, total: total, level: .warning, now: start + 7400))
        XCTAssertFalse(hogs.update(id, footprint: 1 << 30, total: total, level: .warning, now: start + 7500))
        XCTAssertFalse(hogs.update(id, footprint: big, total: total, level: .warning, now: start + 7600), "within the hour")
        XCTAssertTrue(hogs.update(id, footprint: big, total: total, level: .warning, now: start + 11_000))
    }

    @MainActor func testLaunchesWaitWhileMemoryIsCriticalAndStartInOrder() {
        let steward = Steward(), start = moment
        var started: [String] = []
        steward.noteMemory(reading(.critical, 0.02), now: start)
        steward.enqueueLaunch(label: "one") { started.append("one") }
        steward.enqueueLaunch(label: "two", byUser: true) { started.append("two") }
        steward.enqueueLaunch { started.append("three") }
        XCTAssertEqual(started, [])
        XCTAssertEqual(steward.launches.map(\.name), ["@one", "@two", "A new maker"])
        XCTAssertEqual(steward.launchBlocker(), "memory is critically short")
        steward.noteMemory(reading(.normal, 0.5), now: start + 1)
        XCTAssertEqual(started, [], "not before it has been calm")
        steward.noteMemory(reading(.normal, 0.5), now: start + 21)
        XCTAssertEqual(started, ["one", "two", "three"])
        XCTAssertEqual(steward.queuedLaunches, 0)
    }

    @MainActor func testStartNowStartsOneWaitingLaunch() throws {
        let steward = Steward()
        var started: [String] = []
        steward.noteMemory(reading(.critical, 0.02), now: Date())
        for name in ["one", "two"] { steward.enqueueLaunch(label: name) { started.append(name) } }
        steward.startNow(try XCTUnwrap(steward.launches.last).id)
        XCTAssertEqual(started, ["two"])
        XCTAssertEqual(steward.launches.map(\.label), ["one"])
    }

    @MainActor func testALaunchByHandAsksOnceAndStartsOnAYes() {
        let steward = Steward(), store = SessionStore(previewSessions: [], previewLayout: .grid)
        steward.store = store
        var asked: [String] = [], started: [String] = []
        var answer: ((Bool) -> Void)?
        store.confirmHandler = { title, _, completion in asked.append(title); answer = completion }
        steward.noteMemory(reading(.critical, 0.02), now: Date())
        steward.enqueueLaunch(label: "agents-own") { started.append("agents-own") }
        XCTAssertEqual(asked, [], "only the user is asked about what the user started")
        for name in ["api", "web"] { steward.enqueueLaunch(label: name, byUser: true) { started.append(name) } }
        XCTAssertEqual(asked, ["@api is waiting to start: memory is critically short."])
        answer?(true)
        XCTAssertEqual(started, ["api", "web"])
        XCTAssertEqual(steward.launches.map(\.label), ["agents-own"])
        steward.enqueueLaunch(label: "racer", byUser: true) { started.append("racer") }
        XCTAssertEqual(started.last, "racer", "the yes covers what follows at once")
        XCTAssertEqual(asked.count, 1)
    }

    func testAdmissionLeavesMemoryToSpare() {
        XCTAssertNil(Admission.blocker(available: 2 << 30, pressure: .warning, estimate: 1 << 30, activeAgents: 0, maxActiveAgents: nil, spare: 1 << 30))
        XCTAssertNotNil(Admission.blocker(available: 2 << 30, pressure: .warning, estimate: 1 << 30, reserved: 1, activeAgents: 0,
                                          maxActiveAgents: nil, spare: 1 << 30))
    }

    @MainActor func testWithDiskSpaceOnlyCriticalMemoryHoldsAnOverdueJob() {
        let steward = Steward()
        func overdue() -> String? {
            var request = ControlRequest(cmd: .heavy)
            request.text = "overdue"
            let answer = Answer()
            steward.handleHeavy(request, peer: getpid()) { answer.response = $0 }
            return answer.text
        }
        XCTAssertEqual(overdue(), "go")
        steward.noteMemory(reading(.warning, 0.2), now: Date())
        XCTAssertEqual(overdue(), "go")
        steward.noteMemory(reading(.critical, 0.2), now: Date())
        XCTAssertEqual(overdue(), "hold")
    }

    // MARK: Heavy slots

    func testHeavySlotsShrinkUnderPressureAndHeat() {
        XCTAssertEqual(StewardRules.heavyLimit(performanceCores: 10, pressure: .normal, thermal: .nominal).slots, 5)
        XCTAssertEqual(StewardRules.heavyLimit(performanceCores: 10, pressure: .warning, thermal: .nominal).slots, 1)
        XCTAssertEqual(StewardRules.heavyLimit(performanceCores: 10, pressure: .normal, thermal: .serious).slots, 2)
        XCTAssertEqual(StewardRules.heavyLimit(performanceCores: 10, pressure: .critical, thermal: .nominal).slots, 1)
        XCTAssertEqual(StewardRules.heavyLimit(performanceCores: 1, pressure: .normal, thermal: .nominal).slots, 1)
    }

    func testDiskPressureLimitsStartsAndRespectsTheRecoveryMargin() {
        var watch = DiskWatch()
        func reading(_ free: Double, _ memory: MemoryPressure = .normal) -> StewardRules.HeavyLimit {
            _ = watch.update(gb(free), now: moment)
            return StewardRules.heavyLimit(performanceCores: 8, pressure: memory, thermal: .nominal,
                                           disk: watch.warning?.kind)
        }
        XCTAssertEqual(reading(12).slots, 4)
        XCTAssertEqual(reading(9).slots, 1)
        XCTAssertFalse(reading(8).holdOverdue)
        XCTAssertTrue(reading(8, .warning).holdOverdue)
        XCTAssertTrue(reading(2.9).holdOverdue)
        XCTAssertTrue(reading(3.5).holdOverdue)
        XCTAssertFalse(reading(3.7).holdOverdue)
        XCTAssertEqual(reading(11.9).slots, 1)
        XCTAssertEqual(reading(12), .init(slots: 4))
        XCTAssertEqual(reading(13, .critical).slots, 1)
    }

    func testDiskPressureAllowsProgressWithoutStartingAnExtraOverdueJob() {
        var queue = HeavyQueue(capacity: 2)
        var granted = [pid_t]()
        for pid: pid_t in [1, 2, 3, 4, 5] { queue.acquire(pid) { granted.append(pid) } }
        let low = StewardRules.heavyLimit(performanceCores: 8, pressure: .normal, thermal: .nominal, disk: .diskCritical)
        queue.setLimit(low)
        XCTAssertTrue(queue.board.note.contains("Disk space"))
        XCTAssertTrue(queue.place(of: 3)?.contains("overdue jobs wait") == true)
        queue.startedAfterTimeout(3)
        queue.release(1)
        XCTAssertEqual(granted, [1, 2])
        queue.release(2)
        XCTAssertEqual(granted, [1, 2, 3])
        queue.setLimit(.init(slots: 3))
        XCTAssertEqual(granted, [1, 2, 3, 4, 5])
        XCTAssertNil(queue.board.reason)
        XCTAssertNil(queue.place(of: 5))
    }

    func testSemaphoreGrantsInOrderAndFreesOnRelease() {
        var queue = HeavyQueue(capacity: 2)
        var granted: [pid_t] = []
        for pid: pid_t in [11, 12, 13, 14] { queue.acquire(pid) { granted.append(pid) } }
        XCTAssertEqual(granted, [11, 12])
        XCTAssertEqual(queue.waiting, 2)
        queue.release(12)
        XCTAssertEqual(granted, [11, 12, 13])
        queue.release(14)   // a waiter gives up
        queue.release(11)
        XCTAssertEqual(granted, [11, 12, 13])
        XCTAssertEqual(queue.holders, [13])
    }

    func testSemaphoreReapsDeadHoldersAndKeepsSlotsWhenShrunk() {
        var queue = HeavyQueue(capacity: 2)
        var granted: [pid_t] = []
        for pid: pid_t in [21, 22, 23] { queue.acquire(pid) { granted.append(pid) } }
        queue.setLimit(.init(slots: 1))
        XCTAssertEqual(queue.holders, [21, 22], "lowering the capacity never revokes a slot")
        queue.reap { $0 != 21 }
        XCTAssertEqual(queue.holders, [22])
        XCTAssertEqual(granted, [21, 22])
        queue.reap { $0 == 23 }
        XCTAssertEqual(granted, [21, 22, 23])
    }

    func testAWaitingJobKnowsItsPlaceAndWhatIsRunning() {
        var queue = HeavyQueue(capacity: 1)
        let start = Date()
        queue.acquire(31, job: .init(label: "api", command: "npm test")) {}
        for pid: pid_t in [32, 33, 34] { queue.acquire(pid, job: .init(label: "web", command: "make")) {} }
        XCTAssertNil(queue.place(of: 31), "it has a slot")
        XCTAssertNil(queue.place(of: 99))
        XCTAssertEqual(queue.place(of: 34, now: start + 300), "2 ahead of you; running now: @api npm test (4 min)")
        XCTAssertEqual(queue.place(of: 32, now: start + 300)?.hasPrefix("you're next; "), true)
        queue.release(31)
        XCTAssertEqual(queue.place(of: 34)?.hasPrefix("1 ahead of you; running now: @web make"), true)
        XCTAssertEqual(Set(queue.jobs.keys), [32, 33, 34])
        queue.reap { $0 == 34 }
        XCTAssertEqual(queue.holders, [34])
        XCTAssertEqual(Set(queue.jobs.keys), [34])
    }

    func testAHeavyJobsNameLeavesOutWhatMayBeSecret() {
        XCTAssertEqual(HeavyJob.name(["npm", "run", "test"]), "npm run test")
        XCTAssertEqual(HeavyJob.name(["env", "TOKEN=abc", "/usr/local/bin/pytest", "tests/unit", "-k", "slow"]), "pytest tests/unit")
        XCTAssertEqual(HeavyJob.name(["xcodebuild", "-scheme", "App", "test"]), "xcodebuild")
        XCTAssertEqual(HeavyJob.name(["sh", "-c", "curl -H 'Authorization: x' && make"]), "sh")
        XCTAssertEqual(HeavyJob.name(["deploy", "sk4f9a81"]), "deploy")
        XCTAssertEqual(HeavyJob.name(["A=1"]), "a command")
    }

    // MARK: Disk

    private func gb(_ value: Double) -> DiskWatch.Space { .init(free: UInt64(value * 1e9), total: 460_000_000_000) }

    func testDiskWarnsOnceAtEachLevelAndClearsAboveTheLine() {
        var disk = DiskWatch()
        let now = Date()
        XCTAssertNil(disk.update(gb(10.1), now: now))
        XCTAssertEqual(disk.update(gb(9.9), now: now)?.kind, .diskLow)
        XCTAssertNil(disk.update(gb(9), now: now))
        XCTAssertNil(disk.update(gb(11), now: now), "hovering at the line isn't news")
        XCTAssertNotNil(disk.warning)
        XCTAssertNil(disk.update(gb(12.1), now: now))
        XCTAssertNil(disk.warning)

        XCTAssertEqual(disk.update(gb(5), now: now)?.kind, .diskLow)
        let critical = disk.update(gb(2.9), now: now)
        XCTAssertEqual(critical?.kind, .diskCritical)
        XCTAssertTrue(critical?.message.contains("2.9 GB") == true, critical?.message ?? "")
        XCTAssertNil(disk.update(gb(3.2), now: now))
        XCTAssertEqual(disk.warning?.kind, .diskCritical)
        XCTAssertNil(disk.update(gb(4), now: now), "getting better isn't news either")
        XCTAssertEqual(disk.warning?.kind, .diskLow)
        XCTAssertEqual(disk.warning?.footprintBytes, 4_000_000_000)

        var straight = DiskWatch()
        XCTAssertEqual(straight.update(gb(1), now: now)?.kind, .diskCritical)
    }

    func testDiskReadsThisMac() throws {
        let space = try XCTUnwrap(DiskWatch.read())
        XCTAssertGreaterThan(space.free, 0)
        XCTAssertGreaterThan(space.total, space.free)
        XCTAssertNil(DiskWatch.read("/nonexistent/folder"))
    }

    // MARK: Escalations

    func testABigAgentAloneIsNotNewsUnderNormalPressure() {
        var tracker = EscalationTracker()
        let now = Date()
        // 4 GB is an ordinary Claude Code; it used to escalate at 3 GB.
        for minute in 0..<60 {
            XCTAssertTrue(tracker.update(sessionID: "a", label: "api", footprint: 4 << 30, cpu: 5, agentIdle: false,
                                         now: now + Double(minute * 60)).isEmpty)
        }
        XCTAssertTrue(tracker.active.isEmpty)
    }

    func testMemoryPressureNamesTheBigAgentsOncePerEpisode() {
        var tracker = EscalationTracker()
        let now = Date()
        let big: UInt64 = 4 << 30
        XCTAssertTrue(tracker.update(sessionID: "s", label: "small", footprint: 1 << 30, cpu: 5, agentIdle: false, pressure: .warning, now: now).isEmpty)
        let raised = tracker.update(sessionID: "a", label: "api", footprint: big, cpu: 5, agentIdle: false, pressure: .warning, now: now)
        XCTAssertEqual(raised.map(\.kind), [.memory])
        XCTAssertTrue(raised[0].message.contains("pressure is warning"), raised[0].message)
        XCTAssertTrue(tracker.update(sessionID: "a", label: "api", footprint: big, cpu: 5, agentIdle: false, pressure: .critical, now: now + 3).isEmpty)
        _ = tracker.update(sessionID: "a", label: "api", footprint: big, cpu: 5, agentIdle: false, pressure: .normal, now: now + 6)
        XCTAssertTrue(tracker.active.isEmpty)
    }

    func testGrowthPastItsOwnBaselineEscalatesAfterWarmup() {
        var tracker = EscalationTracker()
        let start = Date()
        // Early growth is startup, not a leak.
        _ = tracker.update(sessionID: "a", label: "api", footprint: 1 << 30, cpu: 5, agentIdle: false, now: start)
        XCTAssertTrue(tracker.update(sessionID: "a", label: "api", footprint: 4 << 30, cpu: 5, agentIdle: false, now: start + 60).isEmpty)
        var settled = EscalationTracker()
        for minute in 0...20 {
            _ = settled.update(sessionID: "a", label: "api", footprint: 3 << 30, cpu: 5, agentIdle: false, now: start + Double(minute * 60))
        }
        // 1.5x but only 1.5 GB more: quiet. 5.5 GB: 1.8x and 2.5 GB more: news.
        XCTAssertTrue(settled.update(sessionID: "a", label: "api", footprint: 4_831_838_208, cpu: 5, agentIdle: false, now: start + 1_270).isEmpty)
        let raised = settled.update(sessionID: "a", label: "api", footprint: 5_905_580_032, cpu: 5, agentIdle: false, now: start + 1_280)
        XCTAssertEqual(raised.map(\.kind), [.memory])
        XCTAssertTrue(raised[0].message.contains("its usual"), raised[0].message)
    }

    func testARunawayEscalatesWithoutHistoryOrPressure() {
        var tracker = EscalationTracker()
        XCTAssertEqual(tracker.update(sessionID: "a", label: "api", footprint: 13 << 30, cpu: 5, agentIdle: false, now: Date()).map(\.kind), [.memory])
    }

    func testIdleBurningNeedsFiveMinutesWhileIdle() {
        var tracker = EscalationTracker()
        let start = Date()
        XCTAssertTrue(tracker.update(sessionID: "a", label: "api", footprint: 0, cpu: 40, agentIdle: true, now: start).isEmpty)
        XCTAssertTrue(tracker.update(sessionID: "a", label: "api", footprint: 0, cpu: 40, agentIdle: true, now: start + 200).isEmpty)
        let raised = tracker.update(sessionID: "a", label: "api", footprint: 0, cpu: 40, agentIdle: true, now: start + 301)
        XCTAssertEqual(raised.map(\.kind), [.idleBurning])
        XCTAssertEqual(raised.first?.since, start)

        // Working agents may burn CPU; a dip resets the clock.
        var other = EscalationTracker()
        _ = other.update(sessionID: "b", label: "web", footprint: 0, cpu: 90, agentIdle: false, now: start)
        XCTAssertTrue(other.update(sessionID: "b", label: "web", footprint: 0, cpu: 90, agentIdle: false, now: start + 600).isEmpty)
        _ = other.update(sessionID: "b", label: "web", footprint: 0, cpu: 40, agentIdle: true, now: start)
        _ = other.update(sessionID: "b", label: "web", footprint: 0, cpu: 2, agentIdle: true, now: start + 60)
        XCTAssertTrue(other.update(sessionID: "b", label: "web", footprint: 0, cpu: 40, agentIdle: true, now: start + 330).isEmpty)
    }

    func testSandtroutWarnsOnceWhenItsOwnFootprintCrossesTheLine() {
        var sandtrout = SandtroutFootprint()
        let now = Date()
        XCTAssertNil(sandtrout.update(1 << 30, now: now))
        XCTAssertEqual(sandtrout.update(SandtroutFootprint.warnBytes, now: now)?.kind, .takoMemory)
        XCTAssertNil(sandtrout.update(SandtroutFootprint.warnBytes + (1 << 30), now: now))
        // Hovering just under the line doesn't start a new episode.
        XCTAssertNil(sandtrout.update(SandtroutFootprint.warnBytes - (1 << 20), now: now))
        XCTAssertNotNil(sandtrout.warning)
        XCTAssertNil(sandtrout.update(1 << 30, now: now))
        XCTAssertNil(sandtrout.warning)
        XCTAssertNotNil(sandtrout.update(SandtroutFootprint.warnBytes, now: now))
        XCTAssertGreaterThan(SandtroutFootprint.current(), 0)
    }

    @MainActor func testMachineStatusMentionsSandtroutItself() {
        var status = MachineStatus(pressure: .normal, thermal: .nominal, lowPower: false, freeBytes: 0, totalBytes: 0,
                                   admissionOK: true, queuedLaunches: 0, heavySlotsUsed: 0, heavySlotsTotal: 1,
                                   heavyWaiting: 0, sessions: [])
        status.takoBytes = 4 << 30
        let text = ControlHandler.describe(status)
        XCTAssertTrue(text.contains("Sandtrout itself · 4.0 GB · high"), text)
    }

    // MARK: Sleep candidates

    func testSleepCandidateAfterQuietIdleStretch() {
        var tracker = SleepTracker()
        tracker.after = 600
        let start = Date()
        XCTAssertFalse(tracker.update(sessionID: "a", band: .idle, cpu: 0.2, now: start))
        XCTAssertFalse(tracker.update(sessionID: "a", band: .idle, cpu: 0.2, now: start + 599))
        XCTAssertTrue(tracker.update(sessionID: "a", band: .idle, cpu: 0.2, now: start + 600))
        XCTAssertFalse(tracker.update(sessionID: "a", band: .idle, cpu: 0.2, now: start + 900), "reported once")
        XCTAssertFalse(tracker.update(sessionID: "a", band: .focused, cpu: 0, now: start + 901))
        XCTAssertFalse(tracker.update(sessionID: "a", band: .idle, cpu: 0, now: start + 902), "the clock restarts")
        XCTAssertFalse(tracker.update(sessionID: "b", band: .waiting, cpu: 0, now: start + 2000))
    }

    // MARK: Sensors

    func testCPUMeterUsesPerProcessDeltas() {
        var meter = CPUMeter()
        XCTAssertNil(meter.update([1: 1_000_000_000], at: 10))
        // pid 1 used 0.5 s, pid 2 is new with 0.5 s, over 2 s: 50%.
        XCTAssertEqual(meter.update([1: 1_500_000_000, 2: 500_000_000], at: 12) ?? -1, 50, accuracy: 0.01)
    }

    func testSensorsReadThisProcess() {
        let usage = ProcessUsage.read(getpid())
        XCTAssertGreaterThan(usage?.footprint ?? 0, 1 << 20)
        XCTAssertGreaterThan(HostMemory.availableBytes(), 0)
        XCTAssertGreaterThanOrEqual(HostMemory.performanceCores, 1)
    }

    func testPolicyRoundTripsThroughDefaults() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "StewardTests"))
        defaults.removePersistentDomain(forName: "StewardTests")
        XCTAssertEqual(StewardPolicy.load(defaults), StewardPolicy())
        let policy = StewardPolicy(maxActiveAgents: 4, pinned: ["api"])
        policy.save(defaults)
        XCTAssertEqual(StewardPolicy.load(defaults), policy)
    }

    // MARK: Priority experiment

    /// What a same-user, non-root app can set and undo on another process. Background takes and
    /// clears (scheduler priority drops to 4 and comes back); nice goes up but can't come back
    /// down without root, which is why the steward uses background only.
    func testPriorityExperiment() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        let pid = child.processIdentifier
        usleep(100_000)
        let normal = try XCTUnwrap(Priority.schedulerPriority(pid))

        XCTAssertTrue(Priority.lower(pid))
        let lowered = try XCTUnwrap(Priority.schedulerPriority(pid))
        XCTAssertLessThan(lowered, normal)
        XCTAssertTrue(Priority.restore(pid))
        XCTAssertEqual(Priority.schedulerPriority(pid), normal)

        XCTAssertEqual(setpriority(PRIO_PROCESS, id_t(pid), 10), 0, "raising nice is allowed")
        XCTAssertEqual(setpriority(PRIO_PROCESS, id_t(pid), 0), -1, "lowering it again needs root")
        XCTAssertEqual(errno, EACCES)
    }

    func testTheAgentCLIAndItsHelpersAreNotWork() {
        XCTAssertTrue(StewardRules.isAgentMachinery(name: "2.1.289", path: "/Users/u/.local/share/claude/versions/2.1.289"))
        XCTAssertTrue(StewardRules.isAgentMachinery(name: "ht", path: "/Users/u/.sandtrout/bin/ht"))
        XCTAssertFalse(StewardRules.isAgentMachinery(name: "node", path: "/opt/homebrew/bin/node"))
    }
}
