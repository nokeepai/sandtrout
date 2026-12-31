import AppKit
import XCTest
@testable import Sandtrout

/// An agent restored asleep has no terminal, pty or shell until something needs them.
@MainActor
final class SleeperSurfaceTests: XCTestCase {
    private var made: [FakeSurface] = []

    override func setUp() async throws {
        made = []
        TerminalSessionFactory.surfaceOverride = { [weak self] _ in
            let surface = FakeSurface()
            self?.made.append(surface)
            return surface
        }
    }

    override func tearDown() async throws { TerminalSessionFactory.surfaceOverride = nil }

    private func sleeper(_ change: (inout LaunchSpec) -> Void = { _ in }) -> TerminalSession {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/tmp")
        spec.asleep = true
        change(&spec)
        return TerminalSession(spec: spec, resume: true)
    }

    func testLookingAtASleeperMakesNoTerminal() {
        let session = sleeper()
        XCTAssertTrue(session.isAsleep)
        XCTAssertFalse(session.hasTerminal)
        XCTAssertFalse(session.dialogOnScreen)
        XCTAssertEqual(session.surface.readText(lastLines: 50), "")
        session.cliExitSeen()
        session.surface.setOccluded(true)
        XCTAssertTrue(made.isEmpty)
    }

    func testOnlyALocalSleeperGoesWithoutOne() {
        XCTAssertTrue(sleeper { $0.asleep = nil }.hasTerminal)
        XCTAssertTrue(sleeper { $0.cloud = true }.hasTerminal)
        XCTAssertTrue(sleeper { $0.naib = true }.hasTerminal)
    }

    func testWakingMakesTheTerminalAndResumesAtItsFirstPrompt() throws {
        let session = sleeper(), store = SessionStore(previewSessions: [session], previewLayout: .focus)
        session.store = store
        _ = session.deliver("rebase please", from: nil)
        XCTAssertFalse(session.isAsleep)
        XCTAssertTrue(session.isWaking)
        XCTAssertEqual(session.pendingMessages, ["rebase please"])
        let terminal = try XCTUnwrap(made.first)
        XCTAssertTrue(session.surface === terminal)
        XCTAssertTrue(terminal.events === session)
        XCTAssertEqual(terminal.typed, [], "the shell isn't up yet")
        session.surfacePwdChanged("/tmp")
        XCTAssertEqual(terminal.typed.count, 1)
        XCTAssertTrue(terminal.typed.first?.contains("claude") == true)
        XCTAssertEqual(made.count, 1)
        // The session holds it weakly.
        withExtendedLifetime(store) {}
    }

    func testShowingItMakesTheTerminalInItsPlaceAndLeavesItAsleep() throws {
        let session = sleeper(), store = SessionStore(previewSessions: [session], previewLayout: .focus)
        session.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView), standIn = session.surface
        content.addSubview(standIn)
        standIn.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        XCTAssertTrue(window.makeFirstResponder(standIn))
        store.onSurfaceChange = { content.addSubview($0.surface) }
        standIn.setOccluded(false)
        let terminal = try XCTUnwrap(made.first)
        XCTAssertTrue(session.surface === terminal)
        XCTAssertEqual(terminal.frame.size, NSSize(width: 320, height: 200))
        XCTAssertNil(standIn.superview)
        XCTAssertTrue(session.isAsleep)
        standIn.setOccluded(false)
        XCTAssertEqual(made.count, 1, "only once")
        withExtendedLifetime(store) {}
    }

    func testWhatIsTypedReachesTheTerminalItMakes() {
        let session = sleeper()
        session.surface.sendText("ls")
        XCTAssertEqual(made.map(\.typed), [["ls"]])
    }

    func testPastingIntoItMakesTheTerminal() throws {
        let session = sleeper()
        try XCTUnwrap(session.surface as? SleeperSurface).paste(nil)
        XCTAssertEqual(made.count, 1)
        XCTAssertTrue(session.hasTerminal)
    }

    func testAClosedSleeperNeverStartsAShell() {
        let session = sleeper(), standIn = session.surface
        session.terminate()
        standIn.setOccluded(false)
        session.wakeUp()
        XCTAssertTrue(made.isEmpty)
    }

    func testAMoveEndsItWithoutATerminalAndRestartMakesOne() async {
        let session = sleeper(), ended = expectation(description: "ended")
        session.endForMove { ended.fulfill() }
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertFalse(session.surface.pressKey(named: "esc"), "nothing is typed mid-move")
        XCTAssertTrue(made.isEmpty)
        session.restart()
        XCTAssertEqual(made.count, 1)
        XCTAssertTrue(session.hasTerminal)
    }
}
