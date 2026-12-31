import AppKit
import IOSurface
import XCTest
@testable import Sandtrout

/// Exercise the real renderer without depending on where WindowServer puts the test runner.
private final class OcclusionWindow: NSWindow {
    private var covered = false
    override var occlusionState: NSWindow.OcclusionState { covered ? [] : [.visible] }

    func cover(_ value: Bool) {
        covered = value
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
    }
}

final class HiddenSurfaceTests: XCTestCase {
    @MainActor
    func testFocusAndMinimizedTilesReportOcclusion() {
        let fixture = MessagingFixture([("one", .working), ("two", .working)])
        let first = fixture["one"], second = fixture["two"]
        defer { first.terminate(); second.terminate() }
        let area = TerminalAreaView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        area.mount(first)
        area.mount(second)
        area.apply(mode: .focus, visible: [first.id], focused: first.id)
        XCTAssertEqual(fixture.surface("one").occluded, false)
        XCTAssertEqual(fixture.surface("two").occluded, true)

        area.apply(mode: .grid, visible: fixture.store.visibleIDs, focused: first.id)
        XCTAssertEqual(fixture.surface("two").occluded, false)
        fixture.store.setMinimized(second, true)
        area.apply(mode: .grid, visible: fixture.store.visibleIDs, focused: first.id)
        XCTAssertEqual(fixture.surface("two").occluded, true)
        XCTAssertEqual(fixture.surface("one").occluded, false)
    }

    /// v1.3.1 took the surface for the text here: what was read leaked, and it freed whatever the
    /// surface held in that place, which ended Sandtrout once its layout changed.
    @MainActor
    func testReadingTheScreenGivesItsMemoryBack() throws {
        let startedHere = GhosttyRuntime.shared.app == nil
        if startedHere { try XCTSkipUnless(GhosttyRuntime.shared.start(), "libghostty didn't start") }
        defer { if startedHere { GhosttyRuntime.shared.stop() } }
        let command = "/bin/sh -c \"printf %01500d 7; read finish\""
        let view = TerminalSurfaceView(launch: SurfaceLaunch(workingDirectory: "/tmp", command: command, environment: [:]))
        defer {
            let freed = expectation(description: "closed")
            view.destroy { freed.fulfill() }
            wait(for: [freed], timeout: 15)
        }
        // From the start: a new terminal's empty screen is read too.
        waitUntil { view.readViewport().contains("0007") }
        func read(_ times: Int) { for _ in 0..<times { autoreleasepool { _ = view.readViewport() } } }
        read(200)
        let before = mstats().bytes_used
        read(10_000)
        let grown = Int(mstats().bytes_used) - Int(before)
        XCTAssertLessThan(grown, 4_000_000, "10,000 reads of 1.5 KB")
    }

    @MainActor
    func testHiddenOutputAndResizeResumeWithoutAnotherKeystroke() throws {
        let startedHere = GhosttyRuntime.shared.app == nil
        if startedHere { try XCTSkipUnless(GhosttyRuntime.shared.start(), "libghostty didn't start") }
        defer { if startedHere { GhosttyRuntime.shared.stop() } }

        let command = "/bin/sh -c \"printf ready; read answer; printf hidden-output; read finish\""
        let view = TerminalSurfaceView(launch: SurfaceLaunch(workingDirectory: "/tmp", command: command, environment: [:]))
        let window = OcclusionWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        defer {
            view.parkOutsideWindow()
            let freed = expectation(description: "closed while hidden")
            view.destroy { freed.fulfill() }
            wait(for: [freed], timeout: 15)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertNil(view.layer?.contents, "no queued presentation after close")
            window.close()
        }

        view.setOccluded(false)
        waitUntil { view.readViewport().contains("ready") && view.layer?.contents != nil }
        window.cover(true)
        view.typeText("go")
        view.typeReturn()
        waitUntil { view.readViewport().contains("hidden-output") }

        // Allow for a second grace period if the initial mount and hide coalesced.
        RunLoop.main.run(until: Date().addingTimeInterval(4.2))
        XCTAssertTrue(view.freezeFrame(), "sleep can still capture the displayed frame after trim")
        view.thawFrame()
        view.layer?.contents = nil
        view.setFrameSize(NSSize(width: 516, height: 332))
        view.increaseFontSize(nil)
        view.layer?.display()
        XCTAssertNil(view.layer?.contents, "AppKit's synchronous resize must not redraw a hidden surface")

        view.setOccluded(true)
        window.cover(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(view.layer?.contents, "uncovering the window must not reveal a parked tile")
        view.setOccluded(false)
        waitUntil { view.layer?.contents != nil }
        let layer = try XCTUnwrap(view.layer)
        let contents = try XCTUnwrap(layer.contents as CFTypeRef?)
        guard CFGetTypeID(contents) == IOSurfaceGetTypeID() else { return XCTFail("missing IOSurface") }
        let frame = unsafeBitCast(contents, to: IOSurfaceRef.self)
        XCTAssertEqual(IOSurfaceGetWidth(frame), Int(516 * layer.contentsScale))
        XCTAssertEqual(IOSurfaceGetHeight(frame), Int(332 * layer.contentsScale))
        XCTAssertTrue(view.readViewport().contains("hidden-output"))
    }

    @MainActor
    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool) {
        let end = Date().addingTimeInterval(8)
        while !ready() {
            guard Date() < end else { return XCTFail("surface did not update", file: file, line: line) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }
}
