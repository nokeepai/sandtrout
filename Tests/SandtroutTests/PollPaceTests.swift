import Darwin
import XCTest
@testable import Sandtrout

/// What the process poll reads, how often, and that an agent's exit doesn't wait for it.
final class PollPaceTests: XCTestCase {
    private func interval(active: Bool = false, visible: Bool = false, pending: Bool = false, saving: Bool = false) -> TimeInterval {
        PollPace.interval(.init(active: active, visible: visible, pending: pending, savingPower: saving))
    }

    func testPollsSlowOnlyWhileNobodyLooksOrWaits() {
        XCTAssertEqual(interval(active: true, visible: true), 2.5)
        XCTAssertEqual(interval(active: true, visible: true, saving: true), 2.5, "in front it never slows")
        XCTAssertEqual(interval(visible: true), 5)
        XCTAssertEqual(interval(), 15)
        XCTAssertEqual(interval(visible: true, saving: true), 10)
        XCTAssertEqual(interval(saving: true), 30)
        XCTAssertEqual(interval(pending: true, saving: true), 5)
    }

    func testOrphansAreFoundByTheTerminalTheyStillHold() {
        func entry(_ pid: pid_t, parent: pid_t, tty: dev_t) -> ProcessInspector.ProcessEntry {
            .init(pid: pid, ppid: parent, name: "sleep", startSeconds: 0, start: 0, tty: tty)
        }
        let index = OrphanIndex([entry(10, parent: 1, tty: 5), entry(11, parent: 1, tty: 6), entry(12, parent: 1, tty: 5),
                                 entry(13, parent: 9, tty: 5), entry(14, parent: 1, tty: -1)])
        XCTAssertEqual(index.holding([5]).map(\.pid), [10, 12], "a process whose parent runs is no orphan")
        XCTAssertEqual(Set(index.holding([5, 6]).map(\.pid)), [10, 11, 12])
        XCTAssertTrue(index.holding([7]).isEmpty)
        XCTAssertTrue(index.holding([]).isEmpty)
    }

    /// Counting polls made "once a minute" 12 minutes while hidden on battery.
    func testDiffNumbersGoByTheClockWhateverThePollsPace() {
        func turns(every poll: TimeInterval) -> (shown: [TimeInterval], active: [TimeInterval], every: [TimeInterval]) {
            var pace = DiffPace()
            var shown: [TimeInterval] = [], active: [TimeInterval] = [], every: [TimeInterval] = []
            for now in stride(from: 0, through: 240, by: poll) {
                switch pace.next(at: now) {
                case .shownAgents?: shown.append(now)
                case .activeAgents?: active.append(now)
                case .everyAgent?: every.append(now)
                case nil: break
                }
            }
            return (shown, active, every)
        }
        XCTAssertEqual(turns(every: 2.5).shown.prefix(4), [10, 30, 50, 70])
        XCTAssertEqual(turns(every: 2.5).active.prefix(4), [20, 40, 80, 100])
        XCTAssertEqual(turns(every: 2.5).every, [60, 120, 180, 240])
        XCTAssertEqual(turns(every: 15).shown.prefix(3), [15, 45, 75])
        XCTAssertEqual(turns(every: 15).active.prefix(2), [30, 90])
        XCTAssertEqual(turns(every: 15).every, [60, 120, 180, 240])
        XCTAssertEqual(turns(every: 30).active, [30, 90, 150, 210])
        XCTAssertEqual(turns(every: 30).every, [60, 120, 180, 240])
        XCTAssertEqual(turns(every: 2.49).every.count, 4, "a poll just short of the minute counts")
    }

    func testPortsAreReadLessOftenOnceAProcessHasSettled() {
        var scan = PortScan()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let key = ProcessKey(pid: 5, start: 1_700_000_000_000_000, name: "node")
        var reads = 0
        func ports(_ after: TimeInterval, _ key: ProcessKey) -> [Int] {
            scan.ports(of: key, now: start + after) { reads += 1; return [3000 + reads] }
        }
        XCTAssertEqual(ports(1, key), [3001])
        XCTAssertEqual(ports(3.5, key), [3002], "a young server is about to listen")
        XCTAssertEqual(ports(61, key), [3003])
        XCTAssertEqual(ports(63.5, key), [3003])
        XCTAssertEqual(ports(71, key), [3004])
        XCTAssertEqual(ports(72, ProcessKey(pid: 5, start: key.start, name: "ruby")), [3005], "another program since")
        scan.forget(except: [])
        XCTAssertEqual(ports(73, key), [3006])
    }

    func testTheCrashListIsRewrittenAtOnceForTerminalsAndRarelyForCommands() {
        func process(_ pid: pid_t, _ session: String = "a") -> TrackedProcess { .init(pid: pid, start: 1, session: session) }
        var ledger = LedgerThrottle()
        let now = Date()
        XCTAssertFalse(ledger.isDue([], now: now))
        XCTAssertTrue(ledger.isDue([process(1)], now: now))
        ledger.wrote([process(1)], now: now)
        XCTAssertFalse(ledger.isDue([process(1)], now: now + 60))
        XCTAssertFalse(ledger.isDue([process(1), process(2)], now: now + 5))
        XCTAssertTrue(ledger.isDue([process(1), process(2)], now: now + 10), "no job goes unrecorded for longer")
        XCTAssertTrue(ledger.isDue([process(1), process(3, "b")], now: now + 1), "a new terminal")
        ledger.wrote([process(1), process(2), process(3, "b")], now: now + 10)
        XCTAssertFalse(ledger.isDue([process(1), process(3, "b")], now: now + 60), "one that ended can stay on it")
        XCTAssertTrue(ledger.isDue([process(1), process(2)], now: now + 11), "a closed terminal's jobs come off")
    }

    /// Polling once a minute, the inspector still says within a moment that the agent has quit.
    func testAnAgentsExitIsSeenWithoutWaitingForThePoll() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("cli.c"), cli = folder.appendingPathComponent("claude").path
        try "#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
        XCTAssertNotNil(runProcess("/usr/bin/clang", [source.path, "-o", cli], timeout: 60), "couldn't build the stand-in")
        let session = UUID().uuidString
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\"$0\"; sleep 60", cli]
        shell.environment = ["HT_SESSION_ID": session, "PATH": "/bin:/usr/bin"]
        try shell.run()
        defer { ProcessGroup.terminate(leader: shell.processIdentifier, grace: 1) }

        let inspector = ProcessInspector()
        let running = expectation(description: "seen running"), quit = expectation(description: "seen to quit")
        let lock = NSLock()
        var agent: pid_t?
        var hasQuit = false
        inspector.start(interval: 60) { snapshots in
            lock.lock()
            defer { lock.unlock() }
            guard let snapshot = snapshots[session] else { return }
            if snapshot.agentCLIs.contains("claude") {
                if agent == nil { running.fulfill() }
                agent = snapshot.pids.first { ProcessInspector.shared.arguments($0)?.first == cli }
            } else if agent != nil, !hasQuit {
                hasQuit = true
                quit.fulfill()
            }
        }
        wait(for: [running], timeout: 15)
        lock.lock()
        let pid = agent
        lock.unlock()
        kill(try XCTUnwrap(pid), SIGKILL)
        wait(for: [quit], timeout: 5)
    }
}
