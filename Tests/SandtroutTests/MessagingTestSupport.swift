import AppKit
import XCTest
@testable import Sandtrout

/// A terminal whose screen a test scripts, and which remembers what was typed into it.
@MainActor
final class FakeSurface: NSView, SessionSurface {
    weak var events: TerminalSurfaceEvents?
    /// What the CLI draws; nil draws a Claude prompt holding whatever was typed and not submitted.
    var screen: String?
    private(set) var typed: [String] = []
    private(set) var returns = 0
    var unsent = ""
    /// How often the screen was read.
    private(set) var looks = 0

    func destroy() {}
    func sendText(_ text: String) { typed.append(text); unsent += text }
    func sendReturn() { returns += 1; unsent = "" }
    private(set) var pressedKeys: [String] = []
    func pressKey(named raw: String) -> Bool { pressedKeys.append(raw); return true }
    func readViewport() -> String {
        looks += 1
        return screen ?? "────\n❯ \(unsent)\n────"
    }
    func readText(lastLines lines: Int) -> String { readViewport() }
    func performBinding(_ action: String) {}
    private(set) var occluded: Bool?
    func setOccluded(_ occluded: Bool) { self.occluded = occluded }

    static let dialog = "Bash command\n  rm -rf build\nDo you want to proceed?\n❯ 1. Yes\n  2. No, and tell Claude what to do\n"
}

/// A store of agents on fake terminals.
@MainActor
struct MessagingFixture {
    let store: SessionStore
    let sessions: [String: TerminalSession]

    init(_ agents: [(String, AgentState)], kind: SessionKind = .claude) {
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let made = agents.map { label, _ in
            TerminalSession(spec: LaunchSpec(label: label, kind: kind, cwd: "/workspace/atlas"), resume: false)
        }
        store = SessionStore(previewSessions: made, previewLayout: .grid)
        for (session, agent) in zip(made, agents) {
            session.store = store
            session.apply(.processStarted, source: "test", force: agent.1)
        }
        sessions = Dictionary(uniqueKeysWithValues: made.map { ($0.label, $0) })
    }

    subscript(_ label: String) -> TerminalSession { sessions[label]! }
    func surface(_ label: String) -> FakeSurface { sessions[label]!.surface as! FakeSurface }

    func send(_ text: String, to target: String, from sender: TerminalSession) -> Answer {
        var request = ControlRequest(cmd: .send)
        request.target = target
        request.text = text
        return handle(request, as: sender)
    }

    func wait(for target: String, as caller: TerminalSession) -> Answer {
        var request = ControlRequest(cmd: .wait)
        request.target = target
        return handle(request, as: caller)
    }

    func hook(_ event: String, _ session: TerminalSession, _ extra: [String: Any] = [:]) {
        store.applyHook(source: session.kind.rawValue, session: session, json: extra.merging(["hook_event_name": event]) { _, new in new }, sentAt: nil)
    }

    private func handle(_ request: ControlRequest, as caller: TerminalSession) -> Answer {
        let answer = Answer()
        ControlHandler(store: store, caller: .session(caller.id.uuidString)).handle(request) { answer.response = $0 }
        return answer
    }
}

final class Answer: @unchecked Sendable {
    var response: ControlResponse?
    var text: String? { response?.text }
    var error: String? { response?.error }
}

/// Lets the main queue run until `done`, or fails after `timeout` seconds.
@MainActor
func eventually(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                _ done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(timeout)
    while !done() {
        guard Date() < end else { return XCTFail("never happened: \(what)", file: file, line: line) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// @api on a server beside a local @web. Temporary attach markers stand in for the SSH loop: no shell
/// or connection is opened. `check` gets the marker whose removal is a lost link.
@MainActor
func withCloudPane(kind: SessionKind = .claude, _ check: (MessagingFixture, URL) throws -> Void) throws {
    let old = ProcessInfo.processInfo.environment["HT_HOME"]
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString)")
    setenv("HT_HOME", home.path, 1)
    defer {
        if let old { setenv("HT_HOME", old, 1) } else { unsetenv("HT_HOME") }
        try? FileManager.default.removeItem(at: home)
    }
    let dir = CloudSessions.directory.appendingPathComponent("sessions")
    guard dir.path.hasPrefix(home.path + "/") else { return XCTFail("fixture requires its own home") }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let f = MessagingFixture([("api", .idle), ("web", .working)], kind: kind)
    let api = f["api"]
    api.spec.cloud = true
    api.recordAgentSessionId("original-conversation")
    let pane = dir.appendingPathComponent(api.id.uuidString)
    try attach(pane.appendingPathExtension("pid"))
    let marker = pane.appendingPathExtension("attached")
    try attach(marker)
    XCTAssertTrue(api.reachable)
    try check(f, marker)
}

func attach(_ file: URL) throws {
    try "\(getpid())\n".write(to: file, atomically: true, encoding: .utf8)
}
