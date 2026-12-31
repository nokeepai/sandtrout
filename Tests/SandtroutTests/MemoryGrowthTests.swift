import AppKit
import XCTest
@testable import Sandtrout

/// Regressions from the memory soak (scripts/soak.sh): what grew without bound over a long run.
final class MemoryGrowthTests: XCTestCase {
    // MARK: - Scrollback

    func testUserScrollbackAboveCapIsCapped() {
        let config = "font-size = 13\nscrollback-limit = 100000000\n"
        XCTAssertEqual(ScrollbackCap.cappedLimit(configText: config), ScrollbackCap.maxBytes)
    }

    func testLastScrollbackSettingWins() {
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = 100_000_000\nscrollback-limit = 2000000"))
        XCTAssertNotNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit=5000000\nscrollback-limit = 50_000_000"))
    }

    func testSmallOrMissingScrollbackIsLeftAlone() {
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = 1000000"))
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: "# scrollback-limit = 100000000\ntheme = dark"))
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: ""))
    }

    func testValuesAreReadAsGhosttyReadsThem() {
        XCTAssertNotNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = \"50000000\""), "quoted")
        XCTAssertNotNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = 0x5F5E100"))
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = 100000000\nscrollback-limit ="), "back to the default")
        // Ghostty has no trailing comments: it refuses the value and keeps the one before.
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = 100000000 # lots"))
        XCTAssertNotNil(ScrollbackCap.cappedLimit(configText: "scrollback-limit = 100000000\nscrollback-limit = 5000 # less"))
    }

    /// Lays `files` out in a folder of their own; the first is the config Ghostty starts from.
    private func configText(_ files: [(name: String, text: String)]) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tako-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for file in files {
            let url = folder.appendingPathComponent(file.name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
        }
        return ScrollbackCap.configText(startingAt: [folder.appendingPathComponent(files[0].name)], home: folder.appendingPathComponent("home"))
    }

    func testTheCapHoldsForIncludedFiles() throws {
        let nested = try configText([("config", "config-file = more/a.conf\nscrollback-limit = 1000"),
                                     ("more/a.conf", "config-file = ?\"b.conf\"\nconfig-file = ?missing.conf"),
                                     ("more/b.conf", "\u{FEFF}scrollback-limit = 100000000")])
        XCTAssertEqual(ScrollbackCap.cappedLimit(configText: nested), ScrollbackCap.maxBytes, "an included file loads after the one that names it")
        let home = try configText([("config", "config-file = ~/x.conf"), ("home/x.conf", "scrollback-limit = 100000000")])
        XCTAssertNotNil(ScrollbackCap.cappedLimit(configText: home))
        let lower = try configText([("config", "scrollback-limit = 100000000\nconfig-file = a"), ("a", "scrollback-limit = 2000000")])
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: lower), "theirs is lower in the end")
        let dropped = try configText([("config", "config-file = a\nconfig-file ="), ("a", "scrollback-limit = 100000000")])
        XCTAssertNil(ScrollbackCap.cappedLimit(configText: dropped), "never loaded")
        let droppedLater = try configText([("config", "config-file = a\nconfig-file = b"), ("a", "config-file =\nconfig-file = c"),
                                           ("b", "scrollback-limit = 1000"), ("c", "scrollback-limit = 100000000")])
        XCTAssertNotNil(ScrollbackCap.cappedLimit(configText: droppedLater), "one named after the list was cleared still loads")
    }

    func testFilesThatIncludeEachOtherLoadOnce() throws {
        let text = try configText([("config", "config-file = a"), ("a", "config-file = b\nscrollback-limit = 1"), ("b", "config-file = a\nscrollback-limit = 2")])
        XCTAssertEqual(text.components(separatedBy: "scrollback-limit").count - 1, 2)
    }

    // MARK: - Closed sessions

    @MainActor
    func testClosedSessionIsFreed() {
        weak var closed: TerminalSession?
        weak var closedSurface: NSView?
        let keep = TerminalSession(spec: LaunchSpec(label: "keep", kind: .shell, cwd: "/tmp"), resume: false)
        defer { keep.terminate() }
        let store: SessionStore = autoreleasepool {
            let agent = TerminalSession(spec: LaunchSpec(label: "gone", kind: .claude, cwd: "/tmp"), resume: false)
            let store = SessionStore(previewSessions: [keep, agent], previewLayout: .grid)
            agent.record(.prompt, "a turn")
            store.select(agent)
            store.close(agent)
            closed = agent
            closedSurface = agent.surface
            return store
        }
        // The surface is freed on the next main-queue turn.
        let drained = expectation(description: "main queue turn")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)

        XCTAssertEqual(store.sessions.map(\.label), ["keep"])
        XCTAssertNil(closed, "a closed session must not outlive its close")
        XCTAssertNil(closedSurface, "nor its terminal view")
    }

    @MainActor
    func testDestroyedSurfaceDropsItsLastFrame() {
        let view = TerminalSurfaceView(launch: SurfaceLaunch(workingDirectory: "/tmp", command: nil, environment: [:]))
        view.layer?.contents = NSImage(size: NSSize(width: 8, height: 8))
        let sub = CALayer()
        sub.contents = NSImage(size: NSSize(width: 8, height: 8))
        view.layer?.addSublayer(sub)

        view.dropLastFrame()

        XCTAssertNil(view.layer?.contents)
        XCTAssertTrue(view.layer?.sublayers?.isEmpty ?? true)
        view.destroy()
    }

    func testConfigFilesFollowXDG() {
        let files = ScrollbackCap.userConfigFiles(environment: ["XDG_CONFIG_HOME": "/x"], home: URL(fileURLWithPath: "/h"))
        XCTAssertEqual(files.first?.path, "/x/ghostty/config")
        XCTAssertEqual(files.last?.path, "/h/Library/Application Support/com.mitchellh.ghostty/config.ghostty")
    }
}
