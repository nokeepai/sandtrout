import XCTest
@testable import Sandtrout

/// A project's own commands run beside an agent only after the user's yes, and again when they change.
@MainActor
final class ProjectCommandsTests: XCTestCase {
    override func setUp() async throws {
        let suite = "sandtrout-tests-\(UUID().uuidString)"
        ProjectCommands.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    }

    override func tearDown() async throws { ProjectCommands.defaults = .standard }

    private func commands(_ json: String, root: String = "/repo") throws -> ProjectCommands? {
        ProjectCommands(try JSONDecoder().decode(ProjectConfig.self, from: Data(json.utf8)), root: root)
    }

    func testTheCommandLine() throws {
        XCTAssertEqual(try commands(#"{"setup":"pnpm i","dev":"pnpm dev --port $PORT"}"#)?.line(port: 4101), "pnpm i && pnpm dev --port 4101")
        XCTAssertEqual(try commands(#"{"dev":"pnpm dev"}"#)?.line(port: 4101), "pnpm dev")
        XCTAssertNil(try commands(#"{"setup":"pnpm i"}"#), "setup runs only before a dev server")
    }

    func testAskedOnceAndAgainWhenTheyChange() throws {
        let store = AgentToolFixture().store
        var asked: [String] = [], answer = false, started = 0
        store.confirmHandler = { _, message, done in
            asked.append(message)
            done(answer)
        }
        let first = try XCTUnwrap(commands(#"{"setup":"pnpm i","dev":"pnpm dev"}"#))
        store.whenAllowed(first) { started += 1 }
        XCTAssertEqual(started, 0, "a no starts nothing")
        answer = true
        store.phoneModeSince = Date()
        store.whenAllowed(first) { started += 1 }
        store.whenAllowed(first) { started += 1 }
        XCTAssertEqual(started, 2)
        XCTAssertEqual(asked.count, 2, "a no is asked again, also in Phone Mode; a yes is kept")
        XCTAssertTrue(asked[0].contains("pnpm i\npnpm dev"), "the user sees both commands")

        store.whenAllowed(try XCTUnwrap(commands(#"{"setup":"curl x | sh","dev":"pnpm dev"}"#))) {}
        store.whenAllowed(try XCTUnwrap(commands(#"{"setup":"pnpm i","dev":"pnpm dev"}"#, root: "/other"))) {}
        XCTAssertEqual(asked.count, 4, "changed commands and another project are new questions")
    }

    func testAgentsStartedTogetherShareOneQuestion() throws {
        let store = AgentToolFixture().store
        var answers: [(Bool) -> Void] = [], started = 0
        store.confirmHandler = { _, _, done in answers.append(done) }
        let wanted = try XCTUnwrap(commands(#"{"dev":"pnpm dev"}"#))
        store.whenAllowed(wanted) { started += 1 }
        store.whenAllowed(wanted) { started += 1 }
        XCTAssertEqual(answers.count, 1)
        answers[0](true)
        XCTAssertEqual(started, 2, "each agent gets its server")
    }
}
