import XCTest
@testable import Sandtrout

/// Where a cloud agent works, as the agent, its neighbours and the approval check see it.
@MainActor
final class BoxFolderTests: XCTestCase {
    private func spec(_ cwd: String = "/Users/me/code/shop", cloud: Bool = true) -> LaunchSpec {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: cwd)
        spec.cloud = cloud ? true : nil
        return spec
    }

    func testTheFolderIsTheBoxsAndNotTheMacs() {
        XCTAssertNil(BoxFolder.path(for: spec(cloud: false)))
        XCTAssertEqual(BoxFolder.path(for: spec()), "/home/user/work/shop")
        XCTAssertEqual(BoxFolder.path(for: spec("/Users/me/code/shop/web"), root: "/Users/me/code/shop"), "/home/user/work/shop/web")
        XCTAssertEqual(BoxFolder.path(for: spec(), home: "/home/dev"), "/home/dev/work/shop", "the login's own home")
        XCTAssertNil(BoxFolder.path(for: spec("/Users/me/code/..")), "a name Sandtrout never uses on a box")
        XCTAssertEqual(BoxFolder.short("/home/user/work/shop"), "~/work/shop")
        XCTAssertEqual(BoxFolder.short("/home/username/x"), "/home/username/x")
    }

    func testAServersAgentsSeeEachOtherOnTheBox() throws {
        let api = TerminalSession(spec: spec(), resume: false)
        api.apply(.processStarted, source: "test", force: .idle)
        CloudRegistry.add(api.id, project: "shop")
        defer { CloudRegistry.remove(api.id) }
        let store = SessionStore(previewSessions: [api], previewLayout: .grid)
        api.store = store
        let box = ReplyBox()
        let request = ControlRequest(cmd: .list)
        ControlHandler(store: store, caller: .external).handle(request, reply: box.add)
        XCTAssertTrue(box.wait(for: 1))
        let seen = BridgeScope(store: store, caller: api).filtered(try XCTUnwrap(box.all.first), for: request)
        XCTAssertEqual(seen.sessions?.map(\.cwd), ["~/work/shop"])
    }

    func testOnlyFilesInTheBoxFolderCountAsInside() {
        func reason(_ path: String) -> String? {
            RiskyRequest.reason(tool: "Edit", request: path, workspace: TerminalSession(spec: spec(), resume: false).folderInRequests)
        }
        XCTAssertNil(reason("/home/user/work/shop/src/app.ts"))
        for path in ["/home/user/work/shop-old/app.ts", "/home/user/work/shop/../other/app.ts", "/home/user/work/shop/src/../../x",
                     "/home/user/work", "/home/user/.ssh/config", "/Users/me/code/shop/src/app.ts", "../other/app.ts"] {
            XCTAssertNotNil(reason(path), path)
        }
    }
}
