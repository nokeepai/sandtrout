import XCTest
@testable import Sandtrout

/// Both names lead to the user's organizer, nobody else gets either, and no name makes anybody the organizer.
// rebrand:keep-start: the tests are about the former name beside the new one
@MainActor
final class NaibNameTests: XCTestCase {
    private let names = ["naib", "sumi", "@naib", "@Sumi", " naib "]

    private func scene(_ others: [(String, AgentState)], organizer label: String? = "naib") -> (SessionStore, TerminalSession?) {
        let fixture = MessagingFixture(others)
        guard let label else { return (fixture.store, nil) }
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas")
        spec.naib = true
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let organizer = TerminalSession(spec: spec, resume: false)
        let store = SessionStore(previewSessions: fixture.store.sessions + [organizer], previewLayout: .grid)
        store.sessions.forEach { $0.store = store }
        organizer.apply(.processStarted, source: "test", force: .idle)
        return (store, organizer)
    }

    func testBothNamesLeadToTheOrganizerWhateverItWasSavedAs() {
        for saved in ["naib", "sumi"] {
            let (store, organizer) = scene([("api", .idle)], organizer: saved)
            for name in names { XCTAssertTrue(store.find(name) === organizer, "\(name), saved as \(saved)") }
            XCTAssertEqual(store.find("api")?.label, "api")
        }
    }

    func testAnAgentWithTheNameIsNeverTheOrganizer() throws {
        for taken in ["naib", "sumi"] {
            let (store, organizer) = scene([(taken, .idle)])
            for name in names { XCTAssertTrue(store.find(name) === organizer, "\(name) beside an agent called \(taken)") }
            let (alone, _) = scene([(taken, .idle)], organizer: nil)
            XCTAssertNil(alone.naib)
            for name in names { XCTAssertNil(alone.find(name), "nobody is better than the wrong one") }
            // By its id it is still there, and still at work.
            let agent = try XCTUnwrap(alone.sessions.first)
            XCTAssertTrue(alone.find(agent.id.uuidString) === agent)
            XCTAssertFalse(agent.isNaib)
        }
    }

    func testAnAgentThatHadTheNameOnceIsNotFoundByIt() throws {
        let (store, _) = scene([("api", .idle)], organizer: nil)
        store.sessions[0].spec.previousLabels = ["naib", "sumi"]
        for name in names { XCTAssertNil(store.find(name), name) }
    }

    func testOnlyTheOrganizerMayHaveTheNames() {
        let (store, organizer) = scene([("api", .idle)], organizer: nil)
        XCTAssertNil(organizer)
        XCTAssertTrue(store.labelsInUse(excluding: nil).isSuperset(of: ["naib", "sumi"]), "also while it doesn't run")
        var spec = LaunchSpec(label: "x", kind: .claude, cwd: "/workspace/atlas")
        XCTAssertEqual(store.allowedLabel("naib", for: spec), "naib-2")
        XCTAssertEqual(store.allowedLabel("Sumi", for: spec), "sumi-2")
        XCTAssertEqual(store.allowedLabel("web", for: spec), "web")
        spec.naib = true
        XCTAssertEqual(store.allowedLabel("sumi", for: spec), "naib", "a saved one gets its new name")
    }

    func testNobodyIsRenamedToIt() throws {
        let (store, organizer) = scene([("api", .idle)])
        let api = try XCTUnwrap(store.find("api"))
        api.spec.labelSource = .agent
        for name in names {
            var request = ControlRequest(cmd: .rename)
            request.label = name
            let answer = Answer()
            ControlHandler(store: store, caller: .session(api.id.uuidString)).handle(request) { answer.response = $0 }
            XCTAssertNotNil(answer.error, name)
            XCTAssertEqual(api.label, "api")
        }
        XCTAssertEqual(store.rename(api, to: "naib"), "naib-2", "the user's own rename gets the next free name, as with any taken one")
        XCTAssertEqual(organizer.flatMap { store.rename($0, to: "boss") }, "naib")
        XCTAssertTrue(store.find("@naib") === organizer)
    }

    func testAnAgentWritesToTheOrganizerByEitherName() throws {
        let (store, organizer) = scene([("api", .idle), ("naib", .idle)])
        let api = try XCTUnwrap(store.find("api")), other = try XCTUnwrap(store.sessions.first { $0.label == "naib" && !$0.isNaib })
        for (index, name) in ["@sumi", "@naib"].enumerated() {
            var request = ControlRequest(cmd: .send)
            (request.target, request.text) = (name, "done \(index)")
            let answer = Answer()
            ControlHandler(store: store, caller: .session(api.id.uuidString)).handle(request) { answer.response = $0 }
            XCTAssertNil(answer.error, name)
        }
        let heard = { (session: TerminalSession?) in (session?.surface as? FakeSurface)?.typed.joined() ?? "" }
        XCTAssertTrue(heard(organizer).contains("done 0"))
        XCTAssertEqual(heard(other), "", "whoever is only called so hears nothing")
    }
}
// rebrand:keep-end
