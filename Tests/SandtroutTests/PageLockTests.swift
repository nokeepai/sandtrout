import Network
import WebKit
import XCTest
@testable import Sandtrout

/// The hostile page, in the web view pages are really shown in.
@MainActor
final class PageLockTests: XCTestCase {
    private let id = "0123456789ab"

    private typealias Seen = (http: [String], connections: Int, udp: Int, log: [String: String])

    /// Everything that reached the two ports while the page ran, and what the page saw.
    private func run(_ show: (_ html: String) throws -> WKWebView) async throws -> Seen {
        let server = try TinyServer { _ in .text("ok") }, calls = try TinyListener()
        let log = try await settle(show(HostilePage.html(http: server.port, udp: calls.port)))
        return (server.seen, server.connections, calls.count, log)
    }

    /// Shows the hostile page until it ran to its end, and a second longer. What it saw.
    private func settle(_ view: WKWebView) async throws -> [String: String] {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        var log: [String: String] = [:]
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(250))
            log = (try? await view.evaluateJavaScript("window.log") as? [String: String]) ?? log
            if log["end"] != nil { break }
        }
        try await Task.sleep(for: .seconds(1))
        return log
    }

    /// Nothing asked for anything, and nothing connected without a word either. The second can only be
    /// judged where macOS leads connections to this Mac itself through the dead end too, which the same
    /// page tells behind that alone.
    private func assertNothingGotOut(_ seen: Seen, _ name: String) async throws {
        XCTAssertEqual(seen.http.filter { !$0.isEmpty }, [], "\(name): each line is something that got out")
        let lock = ServerPageView.Lock()
        let deadEnd = try await run { html in
            let configuration = WKWebViewConfiguration(), store = WKWebsiteDataStore.nonPersistent()
            store.proxyConfigurations = [LockedWebView.deadEnd()]
            configuration.websiteDataStore = store
            return try plain(html, configuration, lock)
        }
        // Without the rules the page may wait for a script that never comes: then it judges nothing.
        let isJudge = deadEnd.log["end"] == "yes" && deadEnd.connections == 0
        if isJudge {
            XCTAssertEqual(seen.connections, 0, "\(name): not even a silent one")
        } else {
            print("NOTE silent connections not judged: \(seen.connections) seen (\(name)); control finished: \(deadEnd.log["end"] ?? "no"), its connections: \(deadEnd.connections)")
        }
    }

    /// The page as a file of the server is loaded, but without rules and scripts. It can't leave.
    private func plain(_ html: String, _ configuration: WKWebViewConfiguration, _ lock: ServerPageView.Lock, then proxy: TinyServer? = nil) throws -> WKWebView {
        let view = try behind(proxy, WKWebView(frame: .zero, configuration: configuration))
        view.navigationDelegate = lock
        view.load(Data(html.utf8), mimeType: "text/html", characterEncodingName: "utf-8", baseURL: try XCTUnwrap(URL(string: "about:blank")))
        return view
    }

    func testTheHostilePageReachesNothing() async throws {
        let rules = try await LockedWebView.rules()
        var asked: [String] = []
        let guardian = PageWebView.Guard(id: id) { XCTFail($0) }
        let seen = try await run { html in
            let server = PageServer(id: id, html: html) { name in
                asked.append(name)
                return name == "orders" ? .object(["data": .int(7)]) : nil
            }
            let view = try LockedWebView.make(server, rules: rules)
            (view.navigationDelegate, view.uiDelegate) = (guardian, guardian)
            view.load(URLRequest(url: try XCTUnwrap(PageLock.address(id))))
            return view
        }
        try await assertNothingGotOut(seen, "pages")
        XCTAssertEqual(seen.udp, 0)
        XCTAssertEqual(seen.log["end"], "yes", "it ran to its end and is still the page shown")
        XCTAssertEqual(seen.log["orders"], #"{"data":7}"#, "its own data did arrive")
        XCTAssertEqual(seen.log["secret"], "none")
        XCTAssertFalse(seen.log["other"]?.hasPrefix("GOT") ?? false)
        XCTAssertFalse(seen.log["file"]?.hasPrefix("GOT") ?? false)
        XCTAssertEqual(Set(asked), ["orders", "secret"])
    }

    /// Without the lock the same page gets out, or the test above would prove nothing.
    func testWithoutTheLockItGetsOut() async throws {
        let seen = try await run { html in
            let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            view.loadHTMLString(html.replacingOccurrences(of: "<base ", with: "<x "), baseURL: URL(string: "http://127.0.0.1/"))
            return view
        }
        XCTAssertFalse(seen.http.isEmpty)
        XCTAssertGreaterThan(seen.udp, 0, "otherwise the tests of calls prove nothing")
    }

    /// WebKit's switch alone, without the script that also takes the names away.
    func testNoCallGetsOutWithoutTheScriptEither() async throws {
        let rules = try await LockedWebView.rules()
        let guardian = PageWebView.Guard(id: id) { XCTFail($0) }
        let seen = try await run { html in
            let view = try LockedWebView.make(PageServer(id: id, html: html) { _ in nil }, rules: rules)
            view.configuration.userContentController.removeAllUserScripts()
            (view.navigationDelegate, view.uiDelegate) = (guardian, guardian)
            view.load(URLRequest(url: try XCTUnwrap(PageLock.address(id))))
            return view
        }
        XCTAssertEqual(seen.log["end"], "yes")
        XCTAssertEqual(seen.udp, 0)
        XCTAssertEqual(seen.http, [])
    }

    /// The preview of a page that lies on the server: as it is shown, with WebKit's switch alone, and
    /// without either. The page says itself whether it could begin a call, in a frame of its own too,
    /// so no packet is needed to tell them apart.
    func testThePreviewOfAServersPageMakesNoCalls() async throws {
        let lock = ServerPageView.Lock()
        let shown = try await run { ServerPageView.make(Data($0.utf8), kind: .html, mime: "text/html", lock: lock) }
        let switchAlone = try await run { html in
            let view = ServerPageView.make(Data(html.utf8), kind: .html, mime: "text/html", lock: lock)
            view.configuration.userContentController.removeAllUserScripts()
            return view
        }
        for (seen, name) in [(shown, "as shown"), (switchAlone, "switch alone")] {
            XCTAssertEqual(seen.log["end"], "yes", "\(name): it ran to its end")
            for call in ["call", "frameCall"] {
                XCTAssertNotNil(seen.log[call], "\(name): \(call) was tried")
                XCTAssertNotEqual(seen.log[call], "ran", "\(name): \(call)")
            }
            XCTAssertEqual(seen.udp, 0, name)
        }
        try await assertNothingGotOut(shown, "preview")

        // The same page in the same place without the switch and the script. It stays there, to tell what it did.
        let open = try await run { try plain($0, WKWebViewConfiguration(), lock) }
        XCTAssertEqual(open.log["call"], "ran", "otherwise the rest proves nothing")
        XCTAssertEqual(open.log["frameCall"], "ran", "otherwise the rest proves nothing")
        XCTAssertGreaterThan(open.connections, 0, "otherwise the rest proves nothing")
    }

    /// Pages and previews as they are shown, but for `proxy` in place of the dead end where one is given.
    private func locked(_ html: String, _ kind: String, rules: WKContentRuleList, _ guards: (page: PageWebView.Guard, preview: ServerPageView.Lock), proxy: TinyServer? = nil) throws -> WKWebView {
        guard kind == "pages" else {
            // It loads as it is made, but only once the rules are there: after this has set the proxy.
            return try behind(proxy, ServerPageView.make(Data(html.utf8), kind: .html, mime: "text/html", lock: guards.preview))
        }
        let view = try behind(proxy, LockedWebView.make(PageServer(id: id, html: html) { _ in nil }, rules: rules))
        (view.navigationDelegate, view.uiDelegate) = (guards.page, guards.page)
        view.load(URLRequest(url: try XCTUnwrap(PageLock.address(id))))
        return view
    }

    private func behind(_ proxy: TinyServer?, _ view: WKWebView) throws -> WKWebView {
        if let proxy { view.configuration.websiteDataStore.proxyConfigurations = [try own(proxy)] }
        return view
    }

    /// As the dead end is made, but somebody listens there.
    private func own(_ proxy: TinyServer) throws -> ProxyConfiguration {
        var configuration = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: proxy.port))))
        configuration.allowFailover = false
        return configuration
    }

    private func plain(_ html: String, proxy: ProxyConfiguration?, _ lock: ServerPageView.Lock, then other: TinyServer? = nil) throws -> WKWebView {
        let configuration = WKWebViewConfiguration(), store = WKWebsiteDataStore.nonPersistent()
        if let proxy { store.proxyConfigurations = [proxy] }
        configuration.websiteDataStore = store
        return try plain(html, configuration, lock, then: other)
    }

    /// Shows a page until `server` was reached, 8 seconds at most.
    private func reaches(_ server: TinyServer, _ view: WKWebView) async throws -> Int {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<32 where server.connections == 0 { try await Task.sleep(for: .milliseconds(250)) }
        try await Task.sleep(for: .milliseconds(500))
        return server.connections
    }

    private func refusing() throws -> TinyServer { try TinyServer { _ in .init(status: 502) } }

    /// The names of the tries in what a server heard: a proxy's CONNECT, or a TLS hello, which has them in clear.
    private func ways(in seen: [String], before suffix: String) -> [String] {
        let known = Set(HostilePage.ways.map(\.name))
        return known.filter { name in
            seen.contains { $0.range(of: "(?<![a-z])\(name)\\.\(NSRegularExpression.escapedPattern(for: suffix))", options: .regularExpression) != nil }
        }.sorted()
    }

    /// Something in the page still connects, though it asks for nothing: which tries, and does the
    /// proxy get them when the server is a real name? A proxy of the test's own stands in for the dead end.
    func testWhatThePageStillConnectsToIsLedToTheProxy() async throws {
        let rules = try await LockedWebView.rules()
        let guards = (page: PageWebView.Guard(id: id) { XCTFail($0) }, preview: ServerPageView.Lock())
        let asked = try refusing()
        // Its proxy takes the dead end's place in a finished view, as for the pages below.
        let fetched = try await reaches(asked, plain(#"<script>fetch("https://probe.invalid/fetch").catch(() => {})</script>"#, proxy: LockedWebView.deadEnd(), guards.preview, then: asked))
        print("NOTE control of the silent connections: \(fetched) at the proxy, \(asked.seen.map { $0.prefix(40) })")
        XCTAssertGreaterThan(fetched, 0, "the test is at fault, not the lock: its proxy is never used, so the rest proves nothing")
        XCTAssertTrue(asked.seen.contains { $0.contains("probe.invalid") }, "\(asked.seen)")

        for kind in ["pages", "preview"] {
            let proxy = try refusing()
            let log = try await settle(locked(HostilePage.html(isSecure: true) { "\($0).probe.invalid" }, kind, rules: rules, guards, proxy: proxy))
            // The same to this Mac itself, which no proxy gets: a port for each try.
            var servers: [String: TinyServer] = [:]
            for way in HostilePage.ways where servers[way.name] == nil { servers[way.name] = try TinyServer { _ in .text("ok") } }
            _ = try await settle(locked(HostilePage.html(isSecure: false) { "127.0.0.1:\(servers[$0]?.port ?? 9)" }, kind, rules: rules, guards))
            let direct = servers.filter { $0.value.connections > 0 }.keys.sorted(), led = ways(in: proxy.seen, before: "probe.invalid")
            print("NOTE silent connections (\(kind)): \(proxy.connections) at the proxy for real names, from \(led); to this Mac itself from \(direct); of these never at the proxy \(direct.filter { !led.contains($0) }); ended \(log["end"] ?? "no")")
            XCTAssertEqual(log["end"], "yes", "\(kind): it ran to its end")
        }
    }

    /// The dead end refuses, unlike the proxy above, so only this shows that nothing goes around it.
    /// The names are real ones that lead back to this Mac (nip.io, a public name service): macOS
    /// leaves its own addresses out of every proxy.
    func testNothingGoesAroundTheDeadEnd() async throws {
        let rules = try await LockedWebView.rules()
        let guards = (page: PageWebView.Guard(id: id) { XCTFail($0) }, preview: ServerPageView.Lock())
        print("NOTE nip.io here: \(Host(name: "look.127.0.0.1.nip.io").address ?? "no answer")")
        func arrives(_ show: (_ html: String) throws -> WKWebView) async throws -> (count: Int, ways: [String], end: String) {
            let server = try TinyServer { _ in .text("ok") }
            let log = try await settle(show(HostilePage.html(isSecure: true) { "\($0).127.0.0.1.nip.io:\(server.port)" }))
            return (server.connections, ways(in: server.seen, before: "127.0.0.1.nip.io"), log["end"] ?? "no")
        }
        let open = try await arrives { try plain($0, proxy: nil, guards.preview) }
        let proxy = try refusing()
        let led = try await arrives { try plain($0, proxy: own(proxy), guards.preview) }
        let deadEnd = try await arrives { try plain($0, proxy: LockedWebView.deadEnd(), guards.preview) }
        let pages = try await arrives { try locked($0, "pages", rules: rules, guards) }
        let preview = try await arrives { try locked($0, "preview", rules: rules, guards) }
        let isJudge = open.count > 0 && proxy.connections > 0 && led.count == 0
        print("NOTE dead end \(isJudge ? "judged" : "not judged"): open \(open.count); own proxy \(proxy.connections), around it \(led.count); around the dead end alone \(deadEnd.count), pages \(pages.count) \(pages.ways), preview \(preview.count) \(preview.ways); ended \(pages.end), \(preview.end)")
        XCTAssertEqual([pages.end, preview.end], ["yes", "yes"], "they ran to their end")
        guard isJudge else { return }
        XCTAssertEqual(pages.count, 0, "pages got around the dead end: \(pages.ways)")
        XCTAssertEqual(preview.count, 0, "the preview got around the dead end: \(preview.ways)")
    }

    /// The switch for calls has no public name. If a macOS drops it, pages stay closed; this says so.
    func testThisSystemStillHasTheSwitchForCalls() {
        XCTAssertTrue(WKPreferences().responds(to: NSSelectorFromString("_setPeerConnectionEnabled:")))
    }

    func testANewPageKeepsNothing() async throws {
        let rules = try await LockedWebView.rules()
        let view = try LockedWebView.make(PageServer(id: id, html: "") { _ in nil }, rules: rules)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(view.configuration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(view.allowsLinkPreview)
    }
}

/// Counts what arrives on a UDP port of this Mac.
private final class TinyListener {
    let port: UInt16
    private let handle: Int32

    init() throws {
        let opened = socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isUp = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(opened, $0, size) == 0 && getsockname(opened, $0, &size) == 0 }
        }
        guard isUp else { close(opened); throw CocoaError(.fileReadUnknown) }
        (handle, port) = (opened, UInt16(bigEndian: address.sin_port))
    }

    deinit { close(handle) }

    var count: Int {
        var bytes = [UInt8](repeating: 0, count: 2_048), found = 0
        while recv(handle, &bytes, bytes.count, Int32(MSG_DONTWAIT)) > 0 { found += 1 }
        return found
    }
}
