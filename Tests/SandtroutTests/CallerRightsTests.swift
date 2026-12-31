import XCTest
@testable import Sandtrout

/// Who counts as the user on the control socket: only a shell they opened and programs outside
/// Sandtrout. Everything else reads at most, unless it is an agent, which has its own rules.
@MainActor
final class CallerRightsTests: XCTestCase {
    /// What only the user may ask for. Each is refused before it does anything.
    private static let usersOwn: [ControlCommand] = [
        .key, .approve, .layout, .focus, .close, .send, .rename, .restart, .new, .notify, .quit, .link, .browser, .doctor,
        .naib, .delegate, .phoneMode, .detach, .status,
    ]

    private func terminal(_ label: String, _ kind: SessionKind, command: String? = nil) -> TerminalSession {
        AgentToolFixture.session(label, kind, command: command, state: .running)
    }

    private func ask(_ store: SessionStore, _ caller: CallerIdentity, _ request: ControlRequest) -> ControlResponse? {
        let box = ReplyBox()
        ControlHandler(store: store, caller: caller).handle(request, reply: box.add)
        _ = box.wait(for: 1)
        return box.all.first
    }

    private func request(_ command: ControlCommand, target: String? = nil) -> ControlRequest {
        var request = ControlRequest(cmd: command)
        request.target = target
        return request
    }

    // MARK: - The allow-list

    func testOnlyAShellTheUserOpenedCountsAsThem() {
        for kind in SessionKind.allCases {
            XCTAssertEqual(LaunchSpec(label: "x", kind: kind, cwd: "/tmp").countsAsUser, kind == .shell, kind.rawValue)
        }
        XCTAssertTrue(LaunchSpec(label: "", kind: .shell, cwd: "/tmp").countsAsUser, "a shell nobody named")
        XCTAssertTrue(LaunchSpec(label: "x", kind: .shell, cwd: "/tmp", command: "htop").countsAsUser, "a command the user gave")
    }

    func testAShellRunningAProjectsCommandDoesNotCount() throws {
        var action = LaunchSpec(label: "api-test", kind: .shell, cwd: "/tmp", command: "npm test")
        action.projectCommand = true
        XCTAssertFalse(action.countsAsUser)
        let saved = try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(action))
        XCTAssertFalse(saved.countsAsUser, "nor after a restart")
        var older = LaunchSpec(label: "api-test", kind: .shell, cwd: "/tmp", command: "npm test")
        older.labelSource = .auto
        XCTAssertFalse(older.countsAsUser, "one saved before Sandtrout noted it")
    }

    func testAProjectActionOpensAShellWithoutRights() throws {
        let fixture = AgentToolFixture(folder: "/tmp")
        fixture.store.run(ProjectAction(name: "Test", command: "true"), for: fixture.me)
        let opened = try XCTUnwrap(fixture.store.sessions.first { $0.kind == .shell })
        XCTAssertFalse(opened.spec.countsAsUser)
    }

    // MARK: - Each kind of caller

    func testCallersThatAreNotTheUserOnlyRead() {
        let server = terminal("web", .server, command: "npm run dev"), browser = terminal("page", .browser)
        let action = terminal("api-test", .shell, command: "npm test"), shell = terminal("mine", .shell)
        action.spec.projectCommand = true
        let store = AgentToolFixture(extra: [server, browser, action, shell]).store
        var quits = 0
        store.onQuit = { quits += 1 }
        store.confirmHandler = { _, _, _ in XCTFail("nothing here is worth a question") }
        let callers: [CallerIdentity] = [server, browser, action].map { .session($0.id.uuidString) } + [.detachedInside, .unknown]
        let count = store.sessions.count
        for caller in callers {
            for command in Self.usersOwn {
                var asked = request(command, target: "api")
                asked.text = command == .naib ? "start" : command == .link ? "on" : "approve"
                asked.label = "other"
                asked.keys = ["enter"]
                let answer = ask(store, caller, asked)
                XCTAssertEqual(answer?.ok, false, "\(command) by \(caller)")
            }
            XCTAssertEqual(ask(store, caller, request(.list))?.ok, true, "\(caller) still lists")
            XCTAssertEqual(ask(store, caller, request(.logs, target: "web"))?.ok, true, "\(caller) still reads a server")
            XCTAssertEqual(ask(store, caller, request(.read, target: "mine"))?.ok, false, "\(caller) reads no shell of the user's")
        }
        XCTAssertEqual(quits, 0)
        XCTAssertEqual(store.sessions.count, count)
        XCTAssertNotNil(store.find("api"), "not renamed")
    }

    func testTheUsersShellAndProgramsOutsideKeepTheirRights() {
        let shell = terminal("mine", .shell), web = terminal("web", .server, command: "npm run dev")
        let store = AgentToolFixture(extra: [shell, web]).store
        for (caller, name) in [(CallerIdentity.session(shell.id.uuidString), "web-one"), (.external, "web-two")] {
            XCTAssertTrue(ControlHandler(store: store, caller: caller).isUser)
            var rename = request(.rename, target: web.id.uuidString)
            rename.label = name
            XCTAssertEqual(ask(store, caller, rename)?.ok, true, name)
            XCTAssertEqual(web.label, name)
        }
    }

    func testAnAgentAndASessionThatIsGoneAreNotTheUser() {
        let fixture = AgentToolFixture()
        for caller in [CallerIdentity.session(fixture.me.id.uuidString), .session(UUID().uuidString)] {
            XCTAssertFalse(ControlHandler(store: fixture.store, caller: caller).isUser)
            XCTAssertEqual(ask(fixture.store, caller, request(.approve, target: "api"))?.ok, false)
        }
    }

    func testAServerReportsNothingAsAnAgent() {
        let server = terminal("web", .server, command: "npm run dev"), shell = terminal("mine", .shell)
        let store = AgentToolFixture(extra: [server, shell]).store
        for session in [server, shell] {
            store.applyHook(source: "claude", session: session, json: ["hook_event_name": "SessionStart"], sentAt: nil)
        }
        XCTAssertEqual(server.lastHookAt, .distantPast)
        XCTAssertNotEqual(shell.lastHookAt, .distantPast, "a CLI the user runs in a shell still does")
    }

    // MARK: - The terminal decides, not the environment

    func testACallerIsTheSessionWhoseTerminalItIsOn() {
        XCTAssertEqual(CallerTerminal.settle(claimed: "shell", isAgent: false, hasTerminal: true, holder: "server"), .session("server"),
                       "a server's program that names the user's shell")
        XCTAssertEqual(CallerTerminal.settle(claimed: "shell", isAgent: false, hasTerminal: true, holder: "shell"), .session("shell"))
    }

    func testWithoutATerminalNobodyPassesForTheUserOrForAnAgentThatSitsElsewhere() {
        XCTAssertEqual(CallerTerminal.settle(claimed: "shell", isAgent: false, hasTerminal: true, holder: nil), .detachedInside)
        XCTAssertEqual(CallerTerminal.settle(claimed: "shell", isAgent: false, hasTerminal: false, holder: nil), .detachedInside)
        XCTAssertEqual(CallerTerminal.settle(claimed: "naib", isAgent: true, hasTerminal: true, holder: nil), .detachedInside)
        XCTAssertEqual(CallerTerminal.settle(claimed: "api", isAgent: true, hasTerminal: false, holder: nil), .session("api"),
                       "an agent whose terminal Sandtrout missed keeps its tools")
    }

    func testAKnownTerminalNamesACallerWhoseEnvironmentCouldNotBeRead() {
        XCTAssertEqual(CallerTerminal.unnamed(.detachedInside, holder: "api"), .session("api"))
        XCTAssertEqual(CallerTerminal.unnamed(.detachedInside, holder: nil), .detachedInside)
        for caller in [CallerIdentity.external, .unknown] { XCTAssertEqual(CallerTerminal.unnamed(caller, holder: "api"), caller) }
    }

    // MARK: - Which terminal is whose

    private func pty(_ number: Int32) -> PtyMaster { PtyMaster(fd: number, tty: 100 + number) }

    func testATerminalThatOpensLateIsNeverTakenForTheNextOnes() {
        let now = Date()
        var overdue = OverduePtys()
        XCTAssertEqual(overdue.own(among: [pty(1)], now: now), pty(1), "nothing is overdue")
        overdue.add(before: [pty(1)], now: now)
        overdue.settle(with: [pty(1)])
        XCTAssertNil(overdue.own(among: [pty(2)], now: now), "it may be the late one's")
        overdue.settle(with: [pty(1), pty(2), pty(3)])
        XCTAssertEqual(overdue.count, 0, "both have opened")
        XCTAssertEqual(overdue.own(among: [pty(4)], now: now), pty(4))
    }

    func testALateTerminalThatOpenedInTimeOrNeverHoldsNothingUp() {
        let now = Date()
        var overdue = OverduePtys()
        overdue.add(before: [], now: now)
        overdue.settle(with: [pty(1)])
        XCTAssertEqual(overdue.own(among: [pty(2)], now: now), pty(2), "it opened before the next was made")
        overdue.add(before: [pty(1), pty(2)], now: now)
        XCTAssertNil(overdue.own(among: [pty(3), pty(4)], now: now), "both at once")
        XCTAssertEqual(overdue.count, 0)
        overdue.add(before: [pty(1), pty(2), pty(3), pty(4)], now: now)
        XCTAssertEqual(overdue.own(among: [pty(5)], now: now + OverduePtys.patience), pty(5), "one that failed is forgotten")
    }

    func testCallersThatClaimNoSessionStayWhatTheyAre() {
        let store = AgentToolFixture().store
        for caller in [CallerIdentity.external, .detachedInside, .unknown] {
            XCTAssertEqual(CallerTerminal.confirm(caller, on: nil, in: store), caller)
        }
        XCTAssertEqual(CallerTerminal.confirm(.session(UUID().uuidString), on: nil, in: store), .detachedInside)
    }
}
