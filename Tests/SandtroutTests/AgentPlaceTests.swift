import XCTest
@testable import Sandtrout

/// "New agents run on": the default, a project's own choice, and what the user is told about it.
final class AgentPlaceTests: XCTestCase {
    private let keys = [CloudSettings.projectsKey, CloudSettings.macProjectsKey, CloudSettings.defaultKey]
    nonisolated(unsafe) private var saved: [String: Any] = [:]
    nonisolated(unsafe) private var hadKey: (@Sendable () -> Bool)!

    override func setUp() {
        super.setUp()
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key); UserDefaults.standard.removeObject(forKey: key) }
        hadKey = CloudStart.hasKey
        CloudStart.hasKey = { true }
    }

    override func tearDown() {
        CloudStart.hasKey = hadKey
        for key in keys { UserDefaults.standard.set(saved[key], forKey: key) }
        super.tearDown()
    }

    private func onGitHub() throws -> GitFixture {
        let fixture = try GitFixture()
        _ = runGit(["-C", fixture.root, "remote", "add", "origin", "git@github.com:acme/shop.git"])
        return fixture
    }

    func testAnUpgradeChangesNothing() throws {
        let one = try onGitHub(), two = try onGitHub()
        UserDefaults.standard.set([one.root], forKey: CloudSettings.projectsKey)
        XCTAssertEqual(CloudSettings.place(folder: one.root), AgentPlace(isCloud: true, why: .project), "switched before the update")
        XCTAssertEqual(CloudSettings.place(folder: two.root), AgentPlace(isCloud: false, why: .standard), "also with a server set up")
    }

    func testTheDefaultReachesEveryProjectWithoutAChoice() throws {
        let one = try onGitHub(), two = try onGitHub()
        CloudSettings.prefersServer = true
        XCTAssertTrue(CloudSettings.anyCloud)
        XCTAssertEqual(CloudSettings.place(folder: one.root), AgentPlace(isCloud: true, why: .standard))
        XCTAssertTrue(CloudSettings.isCloud(projectRoot: one.root))

        CloudSettings.setCloud(false, projectRoot: two.root)
        XCTAssertEqual(CloudSettings.place(folder: two.root), AgentPlace(isCloud: false, why: .project))
        XCTAssertEqual(CloudSettings.projectChoices, [CloudSettings.ProjectChoice(root: two.root, isCloud: false)])
        CloudSettings.useDefault(projectRoot: two.root)
        XCTAssertEqual(CloudSettings.place(folder: two.root), AgentPlace(isCloud: true, why: .standard))
    }

    func testStartsThatNameNoPlaceFollowTheDefault() throws {
        let fixture = try onGitHub()
        CloudSettings.prefersServer = true
        func launched(_ change: (inout LaunchSpec) -> Void = { _ in }) -> LaunchSpec {
            var spec = LaunchSpec(label: "api", kind: .claude, cwd: fixture.root)
            change(&spec)
            return SessionLaunchPreparation.synchronous(spec, resume: false, worktree: false).spec
        }
        XCTAssertTrue(launched().isCloud)
        XCTAssertFalse(launched { $0.cloud = false }.isCloud, "asked for this Mac")
        XCTAssertFalse(launched { $0.forkOf = "conversation" }.isCloud, "the conversation is on this Mac")
    }

    func testWithoutAServerOrAGitHubProjectItIsThisMac() throws {
        let plain = try GitFixture(), fixture = try onGitHub()
        CloudSettings.prefersServer = true
        XCTAssertEqual(CloudSettings.place(folder: plain.root), AgentPlace(isCloud: false, why: .cannotGo))
        XCTAssertEqual(CloudSettings.place(folder: plain.folder), AgentPlace(isCloud: false, why: .cannotGo))
        CloudStart.hasKey = { false }
        XCTAssertEqual(CloudSettings.place(folder: fixture.root), AgentPlace(isCloud: false, why: .notReady))
        XCTAssertFalse(CloudSettings.anyCloud)
    }

    func testTheLabelAndTheReason() {
        func label(agent: Bool = true, cloud: Bool = false, naib: Bool = false, server: Bool = true) -> String? {
            PlaceLabel.mac(isAgent: agent, isCloud: cloud, isNaib: naib, serverIsDefault: server)
        }
        XCTAssertEqual(label(), "Mac")
        XCTAssertNil(label(server: false))
        XCTAssertNil(label(cloud: true))
        XCTAssertNil(label(agent: false))
        XCTAssertNil(label(naib: true))

        let server = AgentPlace(isCloud: true, why: .standard), mac = AgentPlace(isCloud: false, why: .project)
        XCTAssertEqual(PlaceLabel.explanation(server, picked: nil), "Runs on your server: your default for new makers.")
        XCTAssertEqual(PlaceLabel.explanation(mac, picked: nil), "Runs on this Mac: this project's setting.")
        XCTAssertEqual(PlaceLabel.explanation(mac, picked: true), "Runs on your server: your choice for this maker.")
    }
}
