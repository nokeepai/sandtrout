import AppKit
import SwiftUI
import XCTest
@testable import Sandtrout

/// The sidebar observes the whole store, so any store change re-runs its body. Rows must not
/// follow: each redraws for its own session, or when its selection or store-derived facts change.
@MainActor
final class SidebarRenderTests: XCTestCase {
    private func session(_ label: String) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas")
        spec.baseBranch = "main"
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "render test", force: .idle)
        session.git = GitInfo(project: "atlas", branch: "feat/" + label, root: "/workspace/atlas", isWorktree: true, mainRoot: "/workspace/atlas")
        return session
    }

    private func settle(_ view: NSView) {
        for _ in 0..<8 {
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testTheGroupsBuiltOncePerRefreshMatchTheStoresLookups() {
        func other(_ label: String, _ kind: SessionKind, _ change: (inout LaunchSpec) -> Void = { _ in }) -> TerminalSession {
            var spec = LaunchSpec(label: label, kind: kind, cwd: "/tmp")
            change(&spec)
            return TerminalSession(spec: spec, resume: false)
        }
        let one = session("one"), two = session("two")
        let naib = other("naib", .claude) { $0.naib = true }
        let helper = other("helper", .claude) { $0.chromeHelperFor = one.id }
        let sessions = [
            other("loose", .browser), one, other("ones", .browser) { $0.owner = one.id }, helper, two, naib,
            other("naibs", .browser) { $0.owner = naib.id }, other("orphan", .browser) { $0.owner = UUID() },
            other("again", .browser) { $0.owner = one.id }, other("web", .server) { $0.owner = two.id }, other("shell", .shell),
        ]
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        let groups = store.sidebarGroups
        XCTAssertEqual(groups.projects.map(\.name), store.projects.map(\.name))
        XCTAssertEqual(groups.projects.flatMap(\.agents).map(\.id), [one.id, two.id])
        for agent in [one, two, naib, helper] {
            XCTAssertEqual(groups.chromeHelpers(of: agent).map(\.id), store.chromeHelpers(ownedBy: agent).map(\.id))
            XCTAssertEqual(groups.browsers(of: agent).map(\.id), store.browsers(ownedBy: agent).map(\.id))
        }
        XCTAssertEqual(groups.browsers(of: one).map(\.label), ["ones", "again"])
        XCTAssertEqual(groups.looseBrowsers.map(\.id), store.looseBrowsers.map(\.id))
        XCTAssertEqual(groups.utilities.map(\.id), store.utilities.map(\.id))
        XCTAssertEqual(store.navigationOrder.map(\.label), ["one", "helper", "ones", "again", "two", "web", "shell", "loose", "naibs", "orphan"])
    }

    func testElapsedLabelsAreDrawnAgainWhenTheirTextChanges() {
        let since = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func ages(from age: TimeInterval, step: TimeInterval = 1, count: Int) -> [Int] {
            ElapsedSchedule(since: since, step: step).entries(from: since.addingTimeInterval(age), mode: .normal)
                .prefix(count).map { Int($0.timeIntervalSince(since)) }
        }
        XCTAssertEqual(ages(from: 0, step: 15, count: 7), [0, 15, 30, 45, 60, 120, 180])
        XCTAssertEqual(ages(from: 57.5, count: 5), [57, 58, 59, 60, 120])
        XCTAssertEqual(ages(from: 100, count: 3), [100, 120, 180], "in step with the start, not with when it was drawn")
        let ticks = ElapsedSchedule(since: since).entries(from: since.addingTimeInterval(90), mode: .normal).prefix(4)
        XCTAssertEqual(ticks.map { elapsed(since: since, now: $0) }, ["1m", "2m", "3m", "4m"])
        XCTAssertEqual(Array(ElapsedSchedule(since: nil).entries(from: since, mode: .normal)), [since], "a label without the time never ticks")
    }

    func testAStoreChangeOnlyRedrawsTheRowsItConcerns() throws {
        let sessions = ["one", "two", "three", "four", "five", "six"].map(session)
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        let actions = SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in },
                                     close: { _ in }, review: { _ in })
        let host = NSHostingView(rootView: SidebarView(store: store, actions: actions).environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: 336, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        settle(host)
        XCTAssertGreaterThanOrEqual(SidebarRenderCounter.agentRows, sessions.count, "every row drew once")

        // Something no row shows: the inspector's tab.
        SidebarRenderCounter.agentRows = 0
        store.inspectorTab = store.inspectorTab == .info ? .activity : .info
        settle(host)
        let unrelated = SidebarRenderCounter.agentRows
        print("SidebarRenderTests: rows redrawn after an unrelated store change: \(unrelated) of \(sessions.count)")
        XCTAssertEqual(unrelated, 0, "a store change no row reads redrew rows")

        // A new selection: the row losing it and the row gaining it.
        store.select(sessions[0])
        settle(host)
        SidebarRenderCounter.agentRows = 0
        store.select(sessions[3])
        settle(host)
        let selection = SidebarRenderCounter.agentRows
        print("SidebarRenderTests: rows redrawn after a selection change: \(selection) of \(sessions.count)")
        XCTAssertLessThanOrEqual(selection, 2 * 2, "a selection change redrew rows it doesn't concern")

        // One session's own change: only its row.
        SidebarRenderCounter.agentRows = 0
        sessions[5].agentStatus = "Reading the tests"
        settle(host)
        let own = SidebarRenderCounter.agentRows
        print("SidebarRenderTests: rows redrawn after one session changed: \(own) of \(sessions.count)")
        XCTAssertGreaterThanOrEqual(own, 1, "the changed row redrew")
        XCTAssertLessThanOrEqual(own, 2, "another session's change redrew unrelated rows")

        // What an agent is doing concerns neither the composer nor the footer; the layout does.
        SidebarRenderCounter.chrome = 0
        sessions[5].summary = "Read the tests"
        store.objectWillChange.send()
        settle(host)
        XCTAssertEqual(SidebarRenderCounter.chrome, 0, "a maker's own news redrew the composer or the footer")
        let savedLayout = UserDefaults.standard.string(forKey: "layout")
        defer { UserDefaults.standard.set(savedLayout, forKey: "layout") }
        store.setLayout(store.layout == .grid ? .split : .grid)
        settle(host)
        XCTAssertGreaterThanOrEqual(SidebarRenderCounter.chrome, 1, "the layout picker follows the layout")

        // A whole request laid out in one row leaves the others alone.
        SidebarRenderCounter.agentRows = 0
        let call = PendingToolCall(tool: "Bash", input: ["command": "make\nmake test"], cwd: nil, workspace: nil)
        sessions[4].pendingRequest = call.summary
        sessions[4].pendingCall = call
        settle(host)
        XCTAssertLessThanOrEqual(SidebarRenderCounter.agentRows, 2, "one session's request redrew unrelated rows")
    }

    /// The bar that names who waits is only there while the card itself, with its buttons, isn't.
    func testACardIsInSightWithItsButtons() {
        func sees(_ y: CGFloat, _ height: CGFloat) -> Bool {
            WaitingCards.isInSight(CGRect(x: 0, y: y, width: 300, height: height), height: 500)
        }
        XCTAssertTrue(sees(100, 160))
        XCTAssertTrue(sees(340, 160), "just fits at the end")
        XCTAssertFalse(sees(400, 160), "its buttons are below the end")
        XCTAssertTrue(sees(-60, 160), "its name is cut off, its buttons are not")
        XCTAssertFalse(sees(-150, 160), "scrolled away above")
        XCTAssertTrue(sees(-50, 700), "longer than the list")
        XCTAssertFalse(WaitingCards.isInSight(nil, height: 500), "not drawn")
    }
}
