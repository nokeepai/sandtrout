import Foundation
import XCTest
@testable import Sandtrout

/// Tunnels to the brain's agents: opened by a click only, listed with their owner, back after a
/// dropped link, and no connection kept that nobody needs.
@MainActor
final class ServerTunnelsTests: XCTestCase {
    private final class Server {
        var starts = 0, stops = 0
        var log: [String] = []
        var refuses = false
    }

    private let server = Server()
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var tunnels = makeTunnels()

    private func makeTunnels() -> ServerTunnels {
        let server = server
        return ServerTunnels(wire: .init(start: { server.starts += 1 }, stop: { server.stops += 1 }, forward: { action, forward in
            server.log.append(action.rawValue + " " + forward.spec)
            return action == .cancel || !server.refuses
        }, problem: { "the network is away" }), isFree: { _ in true }, isShared: { _ in false }, wait: 0.6, now: { [weak self] in self?.clock ?? Date() })
    }

    override func tearDown() async throws {
        tunnels.dropped()
        TunnelList.shared.set([], box: ServerTunnels.box)
        ForwardedPorts.set([:], box: ServerTunnels.box)
    }

    private func agent(_ label: String, _ folder: String = "/home/user/work/web") -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: folder)
        spec.cloud = true
        spec.brain = BrainSeat(agent: label, tmux: label)
        return TerminalSession(spec: spec, resume: false)
    }

    private func hear(_ ports: [UInt16]) { tunnels.heard(ports.map { BoxListener(owner: "", port: $0) }) }

    private func settle() async { for _ in 0..<500 { await Task.yield() } }

    func testAClickOpensOneTunnelOnThisMacOnly() async {
        let web = agent("web")
        tunnels.report([5173, 6000], of: web)
        XCTAssertEqual(server.starts, 0, "nobody asked")
        XCTAssertEqual(web.ports, [])
        XCTAssertEqual(web.boxPorts.map(\.remote), [5173, 6000], "a click away")
        async let opened = tunnels.open(5173, for: web)
        await settle()
        hear([5173, 6000, 5432])
        let result = await opened
        XCTAssertEqual(result, .success(5173))
        XCTAssertEqual(server.log, ["forward 127.0.0.1:5173:127.0.0.1:5173"])
        XCTAssertEqual(web.ports, [5173])
        XCTAssertEqual(web.boxPorts.map(\.remote), [6000])
        XCTAssertEqual(TunnelList.shared.tunnels, [OpenTunnel(port: BoxPort(box: ServerTunnels.box, remote: 5173), local: 5173, project: "web", agents: [web.id])])
    }

    /// The page of an agent's browser: its number is only for the browser, and on no card.
    func testABrowsersPortIsNobodysTunnelAndKeepsTheConnection() async {
        let web = agent("web")
        tunnels.report([5173], of: web)
        hear([5173, 5432])
        let stops = server.stops
        let local = await tunnels.browse(5173)
        XCTAssertNotNil(local)
        XCTAssertEqual(web.ports, [])
        XCTAssertEqual(TunnelList.shared.tunnels, [])
        XCTAssertEqual(server.stops, stops, "the page needs the connection")
        tunnels.stopBrowsing()
        XCTAssertEqual(server.stops, stops + 1)
    }

    func testABrowserOpensNoPortThatNoAgentListensOn() async {
        tunnels.report([5173], of: agent("web"))
        hear([5173, 5432])
        let local = await tunnels.browse(5432)
        XCTAssertNil(local, "the server's own database")
        XCTAssertEqual(server.log, [])
    }

    func testATunnelComesBackByItself() async {
        let web = agent("web")
        tunnels.report([5173], of: web)
        hear([5173])
        _ = await tunnels.open(5173, for: web)
        tunnels.dropped()
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.local), [nil], "it waits, and stays in the list")
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.agents), [[web.id]])
        XCTAssertEqual(web.ports, [])
        let stops = server.stops
        hear([5173])
        await settle()
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.local), [5173])
        XCTAssertEqual(server.stops, stops, "the connection is kept while a tunnel is open")
        tunnels.close(5173)
        XCTAssertEqual(TunnelList.shared.tunnels, [])
        XCTAssertEqual(server.stops, stops + 1, "and no longer")
    }

    /// A dev server that restarts is gone from the brain's list for a second.
    func testARestartOfTheDevServerKeepsItsTunnel() async {
        let web = agent("web")
        tunnels.report([5173], of: web)
        hear([5173])
        _ = await tunnels.open(5173, for: web)
        tunnels.report([], of: web)
        hear([])
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.local), [5173], "still there")
        clock += 30
        tunnels.report([5173], of: web)
        hear([5173])
        clock += 59
        hear([])
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.agents), [[web.id]], "counted from when it was last there")
        tunnels.report([], of: web)
        clock += 61
        hear([])
        XCTAssertEqual(TunnelList.shared.tunnels, [], "one that ended closes after a minute")
        XCTAssertEqual(server.log.count { $0.hasPrefix("forward") }, 1, "and nothing was opened twice")
    }

    /// After a restart of the server ssh answers before the dev server does.
    func testATunnelWaitsForItsServerAfterTheLinkIsBack() async {
        let web = agent("web")
        tunnels.report([3000], of: web)
        hear([3000])
        _ = await tunnels.open(3000, for: web)
        tunnels.dropped()
        tunnels.report([], of: web)
        clock += 3600
        hear([22022])
        XCTAssertEqual(TunnelList.shared.tunnels.count, 1)
        clock += 20
        tunnels.report([3000], of: web)
        hear([3000])
        await settle()
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.local), [3000])
        tunnels.dropped()
        tunnels.close(3000)
        XCTAssertEqual(TunnelList.shared.tunnels, [], "closing one that waits works too")
    }

    /// The brain may not know yet whose a new dev server is: the link's agent stands in.
    func testALinkToAPortTheBrainDoesNotKnow() async {
        let web = agent("web")
        hear([4321])
        let opened = await tunnels.open(4321, for: web)
        XCTAssertEqual(opened, .success(4321))
        XCTAssertEqual(web.ports, [4321])
        tunnels.report([4321], of: web)
        hear([4321])
        await settle()
        XCTAssertEqual(TunnelList.shared.tunnels.map(\.local), [4321])
    }

    func testWhyItDidNotOpen() async {
        let web = agent("web")
        let away = await tunnels.open(5173, for: web)
        XCTAssertEqual(away, .failure(.unreachable("the network is away")))
        async let nothing = tunnels.open(5173, for: web)
        await settle()
        hear([8000])
        let silent = await nothing
        XCTAssertEqual(silent, .failure(.nothingListens))
        server.refuses = true
        async let refused = tunnels.open(8000, for: web)
        await settle()
        hear([8000])
        let answer = await refused
        XCTAssertEqual(answer, .failure(.refused))
        XCTAssertEqual(TunnelList.shared.tunnels, [])
    }

    func testAPortThatWentToAnotherProjectCloses() async {
        let web = agent("web"), api = agent("api", "/home/user/work/api")
        tunnels.report([5173], of: web)
        hear([5173])
        _ = await tunnels.open(5173, for: web)
        tunnels.report([], of: web)
        tunnels.report([5173], of: api)
        await settle()
        XCTAssertEqual(TunnelList.shared.tunnels, [], "the page that was opened is not the one that would answer now")
    }

    func testTheServersWordsComeInPieces() {
        let words = ServerWireWords()
        XCTAssertNil(words.take(Data("127.0.0.1:51".utf8)))
        XCTAssertNil(words.take(Data("73\n0.0.0.0:22\n".utf8)))
        XCTAssertEqual(words.take(Data("[::1]:3000\n10.0.0.4:9000\n.\n127".utf8)), [.init(owner: "", port: 5173), .init(owner: "", port: 3000, ipv6Only: true)])
        XCTAssertEqual(words.take(Data(".0.0.1:4000\n.\n*:4001\n.\n".utf8)), [.init(owner: "", port: 4001)], "the newest counts")
        XCTAssertEqual(words.take(Data(".\n".utf8)), [])
    }
}
