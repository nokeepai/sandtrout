import Foundation
import XCTest
@testable import Sandtrout

/// The way to the owner's server: that it opens, what is said when it doesn't, and what the cards
/// claim about agents nobody can hear.
@MainActor
final class ServerLinkTests: XCTestCase {
    private var root: URL!
    /// As long as a dedicated server's ID really is.
    private let serverID = "vm-0123456789abcdef01234567"

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("server-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: - The socket's name

    /// ssh binds "<path>.<16 letters>" first, and macOS takes 103 bytes. With the ID spelled out this
    /// was 112, so the link to a dedicated server never opened.
    func testTheSocketOfADedicatedServerFits() throws {
        let macTemp = "/var/folders/ab/abcdefghijklmnopqrstuvwxyz0123/T/"
        for temp in [macTemp, "/private" + macTemp, FileManager.default.temporaryDirectory.path] {
            let path = ControlLink.socketPath(boxID: serverID, home: "/Users/someone/Library/Application Support/Sandtrout", temp: temp, systemTemp: macTemp)
            XCTAssertLessThanOrEqual(path.utf8.count + 17, 103, path)
        }
        let long = root.path + "/" + String(repeating: "deep/", count: 30)
        let path = ControlLink.socketPath(boxID: serverID, temp: long, systemTemp: macTemp)
        XCTAssertTrue(path.hasPrefix(macTemp), "a TMPDIR too long for any socket is passed over")
        XCTAssertLessThanOrEqual(path.utf8.count + 17, 103)
        let own = try XCTUnwrap(ControlLink.systemTemp)
        XCTAssertLessThanOrEqual(ControlLink.socketPath(boxID: serverID, temp: long).utf8.count + 17, 103, "this Mac's own folder: \(own.count) letters")
    }

    func testSocketNamesAreStableAndNeverShared() {
        func name(_ id: String, _ home: String) -> String { ControlLink.socketPath(boxID: id, home: home, temp: "/t", systemTemp: nil) }
        XCTAssertEqual(name(serverID, "/a"), name(serverID, "/a"))
        XCTAssertEqual(Set([name(serverID, "/a"), name(serverID, "/b"), name("vm-0123456789abcdef01234568", "/a"), name("bx_abcd2345", "/a")]).count, 4)
    }

    func testSocketsOfAnOlderSandtroutAreStillFound() throws {
        let new = ControlLink.socketPath(boxID: serverID, home: "/h", temp: root.path, systemTemp: nil)
        let prefix = (new as NSString).lastPathComponent.prefix("tako-00000000-".count)
        let old = root.appendingPathComponent(prefix + serverID + ".sock").path
        for file in [new, old, root.appendingPathComponent("tako-ffffffff-x.sock").path] { try Data().write(to: URL(fileURLWithPath: file)) }
        XCTAssertEqual(Set(ControlLink.leftoverSockets(home: "/h", temp: root.path, systemTemp: root.path)), [new, old])
    }

    // MARK: - A tunnel left behind

    private func sh(_ script: String) throws -> String {
        let task = Process(), out = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        task.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "TAKO_PROC_DIR": root.path + "/proc"]
        task.standardOutput = out
        try task.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `/proc` as the server has it; this Mac has none.
    private func proc(_ pid: Int32, _ name: String, started: Int) throws {
        for (file, text) in ["\(pid)/comm": name, "\(pid)/stat": "\(pid) (\(name) x) S 1 " + (5...21).map(String.init).joined(separator: " ") + " \(started) 0",
                             "sys/kernel/random/boot_id": "boot-1"] {
            let url = root.appendingPathComponent("proc/" + file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private let owner = "0123456789abcdef"

    func testOnlyTheRecordedTunnelIsEnded() throws {
        func sleeper() throws -> Process {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sleep")
            task.arguments = ["30"]
            try task.run()
            return task
        }
        func record(_ pid: Int32, _ started: Int, _ boot: String) throws {
            let folder = root.appendingPathComponent(".tako/links")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "\(pid) \(started) \(boot)\n".write(to: folder.appendingPathComponent(owner), atomically: true, encoding: .utf8)
        }
        let other = try sleeper()
        defer { other.terminate() }
        let pid = other.processIdentifier
        try proc(pid, "sshd-session", started: 500)
        XCTAssertEqual(try sh(TunnelRecord.free(owner: owner)), "unknown", "nothing recorded, nothing ended")
        try record(pid, 499, "boot-1")
        XCTAssertEqual(try sh(TunnelRecord.free(owner: owner)), "unknown", "the number was given to another process since")
        try record(pid, 500, "boot-0")
        XCTAssertEqual(try sh(TunnelRecord.free(owner: owner)), "unknown", "from before the server restarted")
        try proc(pid, "node", started: 500)
        try record(pid, 500, "boot-1")
        XCTAssertEqual(try sh(TunnelRecord.free(owner: owner)), "unknown", "not an sshd")
        XCTAssertTrue(other.isRunning)

        try proc(pid, "sshd-session", started: 500)
        try record(pid, 500, "boot-1")
        XCTAssertEqual(try sh(TunnelRecord.free(owner: owner)), "freed")
        other.waitUntilExit()
        XCTAssertEqual(try sh(TunnelRecord.free(owner: owner)), "unknown", "a record serves once")
    }

    func testATunnelWritesDownItsOwnSshd() throws {
        try proc(getpid(), "sshd-session", started: 77)
        _ = try sh(TunnelRecord.save(owner: owner))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".tako/links/\(owner)"), encoding: .utf8), "\(getpid()) 77 boot-1\n")
    }

    func testEachMacHasItsOwnName() throws {
        let first = try XCTUnwrap(TunnelRecord.owner(in: root.appendingPathComponent("a")))
        XCTAssertTrue(TunnelRecord.isOwner(first))
        XCTAssertEqual(TunnelRecord.owner(in: root.appendingPathComponent("a")), first)
        XCTAssertNotEqual(TunnelRecord.owner(in: root.appendingPathComponent("b")), first, "the same path on a second Mac")
        try "x; rm -rf ~".write(to: root.appendingPathComponent("a/link-owner"), atomically: true, encoding: .utf8)
        XCTAssertTrue(TunnelRecord.isOwner(try XCTUnwrap(TunnelRecord.owner(in: root.appendingPathComponent("a")))), "it goes into a script")
    }

    // MARK: - Words

    func testWhyTheLinkIsDownIsSaidWithoutTheAddress() {
        XCTAssertTrue(LinkProblem.words("unix_listener: path \"/var/x\" too long for Unix domain socket").contains("too long"))
        XCTAssertTrue(LinkProblem.words("Error: remote port forwarding failed for listen port 47830").contains("47830"))
        for said in ["ssh: connect to host 203.0.113.9 port 22: odd", "kex: user@box.example.com said no", "[2001:db8::2d]:22 went away",
                     "connect to host fd00::2 port 22: odd", "lost 2001:db8:: today", "via ::1 gone"] {
            let words = LinkProblem.words(said)
            for secret in ["203.0.113.9", "example.com", "2001:db8", "fd00", "::"] { XCTAssertFalse(words.contains(secret), words) }
        }
        XCTAssertEqual(LinkProblem.words(""), "the connection ended without a word")
    }

    func testALinkThatFailsKeepsTheReason() async throws {
        let ssh = root.appendingPathComponent("ssh")
        try "#!/bin/sh\necho 'path too long for Unix domain socket' >&2\nexit 255\n".write(to: ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        let endpoint = BoxEndpoint(boxID: serverID, user: "user", ipv6: nil, host4: "203.0.113.9", port4: 22, hostKeyAlias: "tako-" + serverID, knownHostsPath: "/dev/null")
        let link = ControlLink(endpoint: endpoint, configPath: "/none", socketPath: root.path + "/s.sock", localPort: { 1 }, ssh: ssh.path) {}
        defer { link.stop() }
        link.start()
        try await eventually("the reason is kept", timeout: 10) { link.problem != nil }
        XCTAssertEqual(link.problem, "ssh can't make its socket: the temporary folder's path is too long")
        XCTAssertNil(link.lastHeard)
    }

    // MARK: - Agents nobody can hear

    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func silence(_ state: AgentState, linked: Bool = false, hook: TimeInterval?, poll: TimeInterval? = nil) -> Silence? {
        Silence.of(state: state, linked: linked, problem: "this Mac has no network", lastHook: hook.map { now.addingTimeInterval(-$0) } ?? .distantPast,
                   lastPoll: poll.map { now.addingTimeInterval(-$0) }, startedAt: now.addingTimeInterval(-9_600), now: now)
    }

    func testAWorkingAgentWithoutALinkIsUnknown() {
        XCTAssertEqual(silence(.working, hook: 9_600)?.sentence(now: now), "last heard 2 h ago · this Mac has no network")
        XCTAssertEqual(silence(.working, hook: 9_600, poll: 720)?.age(now: now), "last heard 12 min ago", "the server was heard later than the maker")
        XCTAssertEqual(silence(.starting, hook: nil)?.age(now: now), "not heard yet")
        XCTAssertNil(silence(.working, linked: true, hook: 9_600), "a link that is up answers for it")
        XCTAssertNil(silence(.working, hook: 30), "a link that comes right back isn't worth a word")
        for state in [AgentState.idle, .needsInput("Allow?"), .failed("x"), .exited(0)] { XCTAssertNil(silence(state, hook: 9_600), "\(state)") }
    }

    func testUnknownShowsInTheListTheStandupAndTheCard() throws {
        let api = AgentToolFixture.session("api", state: .working)
        let store = SessionStore(previewSessions: [api], previewLayout: .grid)
        XCTAssertEqual(api.info().state, "working")
        api.silence = Silence(lastHeard: Date().addingTimeInterval(-720), reason: "the server doesn't answer")
        XCTAssertEqual(api.statusWord, "Unknown")
        let line = describeSessions([api.info()], selfID: nil)
        XCTAssertTrue(line.contains("unknown (was working, last heard 12 min ago · the server doesn't answer)"), line)
        let row = try XCTUnwrap(store.standupRows().first)
        XCTAssertEqual(row.group, .unknown)
        XCTAssertEqual(row.doing, "the server doesn't answer")
        let standup = store.describeStandup([api], git: [:], now: Date())
        XCTAssertTrue(standup.contains("1 unknown"), standup)
        XCTAssertTrue(standup.contains("UNKNOWN, was working (last heard 12 min ago"), standup)
    }

    // MARK: - Approvals whose hook is gone

    /// "Allow" used to say allowed while the agent went on waiting at its own prompt.
    func testARequestExpiresWhenTheLinkDrops() {
        let api = AgentToolFixture.session("api", state: .working)
        let store = SessionStore(previewSessions: [api], previewLayout: .grid)
        api.store = store
        let payload = #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"make"}}"#
        store.registerApproval(for: api, source: "claude", payload: payload) { _ in }
        store.registerApproval(for: api, source: "claude", payload: payload.replacingOccurrences(of: "make", with: "make two")) { _ in }
        XCTAssertTrue(api.hasHookApproval)
        store.approvalsUnreachable(for: api.id)
        XCTAssertFalse(api.hasHookApproval)
        XCTAssertEqual(api.expiredRequest?.why, .linkLost, "nobody left it unanswered")
        XCTAssertNil(store.approvals[api.id])
        XCTAssertNil(store.queuedApprovals[api.id], "nor does the next in line come up")
    }

    /// The link was dead already when Allow was pressed, and nobody had noticed.
    func testAnAnswerJustBeforeTheLinkDropsIsNotCalledAllowed() {
        func dropped(hookAfter: Bool = false, serverHeard: TimeInterval?) -> TerminalSession {
            var spec = LaunchSpec(label: "api", kind: .claude, cwd: root.path)
            spec.cloud = true
            let api = TerminalSession(spec: spec, resume: false)
            let store = SessionStore(previewSessions: [api], previewLayout: .grid)
            api.store = store
            api.apply(.processStarted, source: "test", force: .working)
            store.registerApproval(for: api, source: "claude", payload: #"{"tool_name":"Bash","tool_input":{"command":"make"}}"#) { _ in }
            _ = store.answer(api, .approve)
            XCTAssertEqual(api.state, .working)
            if hookAfter { api.lastHookAt = Date().addingTimeInterval(1) }
            store.approvalsUnreachable(for: api.id, serverHeard: serverHeard.map { Date().addingTimeInterval($0) })
            return api
        }
        let lost = dropped(serverHeard: -5)
        XCTAssertTrue(lost.state.needsAttention)
        XCTAssertEqual(lost.expiredRequest?.why, .answerMayBeLost)
        XCTAssertEqual(dropped(hookAfter: true, serverHeard: -5).state, .working, "the maker went on, so it arrived")
        XCTAssertEqual(dropped(serverHeard: 60).state, .working, "the server answered long after it")
    }

    // MARK: - Doctor

    func testDoctorSaysWhichPartOfTheWayIsBroken() {
        func line(_ output: String, wants: Bool = true, _ problem: String? = nil) -> String {
            ServerLinkCheck.line(ServerLinkCheck.finding(probe: output), wantsLink: wants, linkProblem: problem)
        }
        XCTAssertTrue(line("401").hasPrefix("✓"))
        XCTAssertTrue(line("000", wants: false).hasPrefix("✓"), "no maker there, so no tunnel either")
        XCTAssertTrue(line("000").hasPrefix("!"))
        XCTAssertTrue(line("200").contains("other than Sandtrout"))
        XCTAssertTrue(line("000", "the server refused this Mac's SSH key").contains("refused this Mac's SSH key"))
        XCTAssertTrue(ServerLinkCheck.line(.unreachable("no"), wantsLink: false, linkProblem: nil).hasPrefix("!"))
        XCTAssertFalse(CloudDoctor.lines(CloudDoctor.Facts(hasHost: true, hasSSHKey: true)).joined().contains("not tested"))
    }

    func testDoctorCountsMessagesUnderTheNamesTheyAreLoggedWith() {
        func event(_ outcome: MessageOutcome) -> LoggedEvent {
            LoggedEvent(date: now, kind: "message", session: "a", text: "", fields: ["outcome": outcome.title])
        }
        let report = Doctor.report(Doctor.Snapshot(now: now), events: [event(.stillWaiting(.working)), event(.channelUnconfirmed)])
        XCTAssertTrue(report.contains("1 that had to wait"), report)
        XCTAssertTrue(report.contains("1 channel pushes not confirmed"), report)
    }

    // MARK: - The server's own numbers

    func testThePollReadsTheProcessorAndTheDisk() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("proc"), withIntermediateDirectories: true)
        try "cpu  100 0 50 800 50 0 0 0 0 0\ncpu0 50 0 25 400 25 0 0 0 0 0\ncpu1 50 0 25 400 25 0 0 0 0 0\nintr 5\n"
            .write(to: root.appendingPathComponent("proc/stat"), atomically: true, encoding: .utf8)
        let snapshot = try XCTUnwrap(BoxSnapshot("now 5\n" + sh(BoxLoad.script)))
        XCTAssertEqual(snapshot.cpu, BoxCPU(busy: 150, total: 1_000, cores: 2))
        XCTAssertGreaterThan(try XCTUnwrap(snapshot.disk).totalMB, 1_000)
        XCTAssertEqual(BoxCPU(busy: 250, total: 1_200, cores: 2).percent(since: snapshot.cpu), 50)
        XCTAssertNil(snapshot.cpu?.percent(since: nil), "one look is no percentage")
        XCTAssertNil(BoxCPU(busy: 1, total: 2, cores: 2).percent(since: snapshot.cpu), "the server restarted")
        XCTAssertNil(BoxSnapshot("now 5\ndisk 10 20\ncpu 9 5 1\n")?.disk, "more free than there is")
    }

    func testTheServersNumbersGoStaleInsteadOfStaying() throws {
        let monitor = ServerMonitor()
        let first = try XCTUnwrap(BoxSnapshot("now 5\npane tako-a 0 1 1\npane tako-b 1 1 1\npane mine 0 1 1\ncpu 0 100 4\nmem 8000 6000\ndisk 100000 50000"))
        monitor.note(first, now: now)
        XCTAssertNil(monitor.stats?.cpuPercent)
        monitor.note(try XCTUnwrap(BoxSnapshot("now 20\ncpu 25 200 4\npane tako-a 0 1 1")), now: now)
        XCTAssertEqual(monitor.stats?.cpuPercent, 25)
        XCTAssertEqual(monitor.stats?.agents, 1, "ended makers and the owner's own tmux don't count")
        XCTAssertTrue(try XCTUnwrap(monitor.stats).isFresh(now: now))
        monitor.lost("this Mac has no network")
        XCTAssertFalse(try XCTUnwrap(monitor.stats).isFresh(now: now))
        XCTAssertEqual(monitor.stats?.cpuPercent, 25, "kept, and shown with its age")
        monitor.note(first, now: now)
        XCTAssertNil(monitor.stats?.problem)
    }

    func testAFullServerDiskIsNoticedOnceAndDoesNotBlink() {
        XCTAssertFalse(BoxDisk(totalMB: 1_000_000, freeMB: 11_000).isShort(was: false))
        XCTAssertTrue(BoxDisk(totalMB: 1_000_000, freeMB: 10_000).isShort(was: false))
        XCTAssertTrue(BoxDisk(totalMB: 1_000_000, freeMB: 15_000).isShort(was: true))
        XCTAssertFalse(BoxDisk(totalMB: 20_000, freeMB: 2_000).isShort(was: false))
    }
}
