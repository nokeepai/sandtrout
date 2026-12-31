import XCTest
@testable import Sandtrout

/// Where a page's numbers come from: the source's own host, only the listed fields, and never the key.
@MainActor
final class PageDataTests: XCTestCase {
    private static let suite = "tako-page-data-tests"
    private let key = "tk-0123456789abcdefXYZ"
    private var defaults: UserDefaults!
    private var secrets: MemorySecretStore!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: Self.suite)
        defaults.removePersistentDomain(forName: Self.suite)
        secrets = MemorySecretStore()
        Vault.use(secrets)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: Self.suite)
        Vault.use(MemorySecretStore())
    }

    private func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }

    private func read(_ name: String = "orders", path: String = "/api/totals", fields: [String] = ["total"], seconds: Int = 60) -> DataRead {
        DataRead(name: name, path: path, fields: fields, seconds: seconds, sample: .object(["total": .int(12)]))
    }

    private func source(address: String = "https://admin.example.com", header: String = "X-Key", _ reads: DataRead...) -> DataSource {
        DataSource(name: "Shop", address: address, header: header, reads: reads.isEmpty ? [read()] : reads)
    }

    // MARK: - What the owner may set up

    func testAKeyOnlyGoesToAPlainHttpsAddress() throws {
        for address in ["http://a.example", "https://", "https://me:pw@a.example", "https://a.example/admin", "https://a.example?x=1", "https://a.example#x", "ftp://a.example", "a.example"] {
            XCTAssertNotNil(source(address: address).problem, address)
            XCTAssertNil(source(address: address).request(read(), key: key), address)
        }
        for path in ["api", "//evil.example/x", "/a b", "/../x", "/x\nHost: evil", "/x#y", "/@evil.example\\", "/x?token=abcdef123456"] {
            XCTAssertNotNil(source(read(path: path)).problem, path)
        }
        // It stays a path, whatever it looks like.
        let odd = read(path: "/@evil.example:443/x")
        XCTAssertEqual(source(odd).request(odd, key: key)?.url?.host(), "admin.example.com")
        for header in ["Cookie", "Host", "X Key", "X-Key\r\nEvil", ""] { XCTAssertNotNil(source(header: header).problem, header) }
        let request = try XCTUnwrap(source().request(read(), key: key))
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://admin.example.com/api/totals")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Key"), key)
        XCTAssertEqual(source(header: "Authorization").request(read(), key: key)?.value(forHTTPHeaderField: "Authorization"), "Bearer " + key)
        XCTAssertNil(source().request(read(path: "/other"), key: key), "only what the owner listed")
    }

    func testNamesAreUniqueAndSandtroutsOwnStayItsOwn() throws {
        let sources = DataSources(defaults: defaults)
        XCTAssertThrowsError(try sources.save(source(read("server_load")), newKey: nil))
        XCTAssertThrowsError(try sources.save(source(read("Orders")), newKey: nil))
        try sources.save(source(read("orders")), newKey: nil)
        XCTAssertThrowsError(try sources.save(source(read("orders")), newKey: nil), "another source")
    }

    func testTheKeyIsOnlyInTheKeychain() throws {
        let sources = DataSources(defaults: defaults), shop = source()
        try sources.save(shop, newKey: key)
        XCTAssertEqual(secrets.read(shop.keyService), key)
        XCTAssertEqual(sources.withKey, [shop.id])
        let stored = String(decoding: try XCTUnwrap(defaults.data(forKey: DataSources.key)), as: UTF8.self)
        XCTAssertFalse(stored.contains(key))
        XCTAssertEqual(DataSources(defaults: defaults).sources, [shop], "it is there again after a restart")
        let told = String(decoding: try JSONEncoder().encode(sources.report), as: UTF8.self)
        for hidden in [key, "admin.example.com", "/api/totals", "X-Key"] { XCTAssertFalse(told.contains(hidden), hidden) }
        XCTAssertTrue(told.contains("orders"))
        try sources.remove(shop)
        XCTAssertNil(secrets.read(shop.keyService))
        XCTAssertTrue(sources.sources.isEmpty)
    }

    func testAKeyDoesntFollowToAnotherAddress() throws {
        let sources = DataSources(defaults: defaults)
        var shop = source()
        try sources.save(shop, newKey: key)
        shop.name = "The shop"
        try sources.save(shop, newKey: nil)
        XCTAssertEqual(secrets.read(shop.keyService), key, "a new name changes nothing")
        var moved = shop
        moved.address = "https://refused.example"
        secrets.failNext(SecretStoreError("The Keychain didn't save it"))
        XCTAssertThrowsError(try sources.save(moved, newKey: "another-key-1"))
        XCTAssertEqual(secrets.read(shop.keyService), key, "a refused change leaves what worked")
        XCTAssertEqual(sources.sources, [shop])
        XCTAssertEqual(sources.withKey, [shop.id])
        shop.address = "https://elsewhere.example"
        try sources.save(shop, newKey: "")
        XCTAssertNil(secrets.read(shop.keyService))
        XCTAssertTrue(sources.withKey.isEmpty)
    }

    func testAKeyTheKeychainRefusesChangesNothing() throws {
        let sources = DataSources(defaults: defaults)
        secrets.failNext(SecretStoreError("The Keychain didn't save it"))
        XCTAssertThrowsError(try sources.save(source(), newKey: key)) { XCTAssertFalse("\($0.localizedDescription)".contains(key)) }
        XCTAssertTrue(sources.sources.isEmpty)
        XCTAssertThrowsError(try sources.save(source(), newKey: "a b\r\nEvil: 1"))
    }

    func testASampleForAgentsIsShort() throws {
        let long = BrainJSON.object(["days": .array((0..<200).map { .object(["day": .int($0)]) })])
        XCTAssertEqual(DataSources.line(long), #"{"days":[{"day":0}]}"#)
        XCTAssertLessThanOrEqual(DataSources.line(.string(String(repeating: "x", count: 900))).count, 300)
    }

    // MARK: - What passes

    func testOnlyListedFieldsPass() throws {
        let all = try json(#"{"total":5,"secret":"x","days":[{"day":"2026-12-30","orders":3,"who":"Ann"},{"day":"2026-12-31","orders":4}],"deep":{"a":{"b":1,"c":2}},"open":true,"none":null}"#)
        XCTAssertEqual(DataFetch.keep(["total", "days.day", "days.orders", "deep.a.b", "open", "none", "missing"], of: all),
                       try json(#"{"total":5,"days":[{"day":"2026-12-30","orders":3},{"day":"2026-12-31","orders":4}],"deep":{"a":{"b":1}},"open":true,"none":null}"#))
        XCTAssertNil(DataFetch.keep(["missing"], of: all))
        XCTAssertNil(DataFetch.keep(["deep", "days"], of: all), "a name alone doesn't let through what is in it")
        XCTAssertEqual(DataFetch.keep(["n"], of: .array((0..<1_000).map { .object(["n": .int($0)]) }))?.list?.count, DataFetch.mostRows)
    }

    func testTextAboutAPersonOrALongOneDoesntPass() {
        for text in ["ann@example.com", "Ann <ann@example.com>", String(repeating: "x", count: 81), "ghp_0123456789abcdefghij0123"] {
            XCTAssertFalse(DataFetch.isPlain(.string(text)), text)
        }
        for text in ["healthy", "2026-12-30", "", "3 @ 5"] { XCTAssertTrue(DataFetch.isPlain(.string(text)), text) }
    }

    func testAnAnswerWithTheKeyInItIsThrownAway() async throws {
        let quoted = "a/" + key
        for (key, body) in [(key, #"{"total":1,"note":"\#(key)"}"#), (quoted, #"{"total":"a\/\#(key)"}"#)] {
            let result = await DataFetch.fetch(read(), of: source(), key: key) { _ in Data(body.utf8) }
            XCTAssertEqual(result, .failure(.keyInAnswer))
        }
    }

    func testNoProblemNamesTheKeyOrTheAddress() async {
        let shop = source(), key = key
        for error in [URLError(.cannotFindHost), URLError(.timedOut), URLError(.serverCertificateUntrusted)] {
            let result = await DataFetch.fetch(read(), of: shop, key: key) { _ in throw error }
            guard case .failure(let problem) = result else { return XCTFail() }
            XCTAssertFalse(problem.words.contains(key) || problem.words.contains("example.com"), problem.words)
        }
    }

    // MARK: - The connection, against a real server on this machine

    private func get(_ server: TinyServer, patience: TimeInterval = 5) async -> Result<Int, DataFetch.Problem> {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/totals")!)
        request.setValue(key, forHTTPHeaderField: "X-Key")
        do { return .success(try await DataLink().get(request, settings: DataLink.settings(patience: patience)).count) }
        catch let problem as DataFetch.Problem { return .failure(problem) }
        catch { return .failure((error as? URLError)?.code == .timedOut ? .tooSlow : .unreachable) }
    }

    func testARedirectIsNotFollowedAndTheKeyStaysHome() async throws {
        let other = try TinyServer { _ in .text("{}") }
        for to in ["http://127.0.0.1:\(other.port)/steal", "/elsewhere"] {
            let home = try TinyServer { _ in .init(status: 302, headers: ["Location": to]) }
            let answer = await get(home)
            XCTAssertEqual(answer, .failure(.redirect), to)
            XCTAssertEqual(home.seen.count, 1, to)
        }
        XCTAssertEqual(other.seen, [])
    }

    func testTooMuchIsCutOffAndSoIsAnError() async throws {
        let plain = try TinyServer { _ in .text("{\"total\":1}") }
        let good = await get(plain)
        XCTAssertEqual(good, .success(11))
        XCTAssertTrue(plain.seen.first?.contains(key) == true)
        XCTAssertFalse(plain.seen.first?.lowercased().contains("cookie") ?? true)
        for says in [true, false] {
            let big = try TinyServer { _ in .init(body: String(repeating: "x", count: DataFetch.mostBytes + 1), saysLength: says) }
            let answer = await get(big)
            XCTAssertEqual(answer, .failure(.tooLarge))
        }
        let refusing = try TinyServer { _ in .init(status: 401) }
        let refused = await get(refusing)
        XCTAssertEqual(refused, .failure(.status(401)))
    }

    func testASourceThatNeverEndsIsGivenUp() async throws {
        let slow = try TinyServer { _ in .init(isEndless: true) }
        let answer = await get(slow, patience: 1)
        XCTAssertEqual(answer, .failure(.tooSlow))
    }

    // MARK: - The last values

    private func desk(_ sources: DataSources, clock: Clock, _ get: @escaping DataFetch.Get) -> PageDataDesk {
        PageDataDesk(sources: sources, get: get, run: { _, _ in throw PageProblem("no service") }, now: { clock.now })
    }

    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000); var gets = 0; var fails = false }

    func testWithoutAKeyThereAreOnlyMarkedExamples() async throws {
        let sources = DataSources(defaults: defaults), clock = Clock()
        try sources.save(source(), newKey: nil)
        let desk = desk(sources, clock: clock) { _ in clock.gets += 1; return Data() }
        let answer = await desk.answer("orders")
        XCTAssertEqual(answer, .init(data: .object(["total": .int(12)]), isExample: true))
        XCTAssertEqual(answer?.json("orders", now: clock.now)["example"], .bool(true))
        XCTAssertEqual(clock.gets, 0)
        let unknown = await desk.answer("nothing")
        XCTAssertNil(unknown)
    }

    func testValuesAreKeptForTheIntervalAndStayWhenASourceFails() async throws {
        let sources = DataSources(defaults: defaults), clock = Clock()
        try sources.save(source(), newKey: key)
        let desk = desk(sources, clock: clock) { _ in
            clock.gets += 1
            if clock.fails { throw URLError(.cannotConnectToHost) }
            return Data("{\"total\":\(clock.gets)}".utf8)
        }
        async let one = desk.answer("orders")
        async let two = desk.answer("orders")
        let both = await [one, two]
        XCTAssertEqual(both.map { $0?.data?["total"] }, [.int(1), .int(1)])
        XCTAssertEqual(clock.gets, 1, "one question for both")
        clock.now += 59
        _ = await desk.answer("orders")
        XCTAssertEqual(clock.gets, 1)
        (clock.now, clock.fails) = (clock.now + 2, true)
        let stale = await desk.answer("orders")
        XCTAssertEqual(stale?.data?["total"], .int(1))
        XCTAssertEqual(stale?.json("orders", now: clock.now)["age_seconds"], .int(61))
        XCTAssertNotNil(stale?.problem)
        _ = await desk.answer("orders")
        XCTAssertEqual(clock.gets, 2, "a source that fails isn't asked more often either")
    }

    func testASourceThatNeverAnsweredShowsNoMadeUpNumbers() async throws {
        let sources = DataSources(defaults: defaults), clock = Clock()
        let shop = source()
        try sources.save(shop, newKey: nil)
        let desk = desk(sources, clock: clock) { _ in throw URLError(.cannotConnectToHost) }
        _ = await desk.answer("orders")
        try sources.save(shop, newKey: key)
        let answer = await desk.answer("orders")
        XCTAssertNil(answer?.data, "at once, not after the interval")
        XCTAssertEqual(answer?.isExample, false)
        XCTAssertNotNil(answer?.problem)
    }

    func testAnAddressChangedBehindSandtroutsBackGetsNoKey() async throws {
        let sources = DataSources(defaults: defaults), clock = Clock()
        try sources.save(source(), newKey: key)
        let stored = String(decoding: try XCTUnwrap(defaults.data(forKey: DataSources.key)), as: UTF8.self)
        for (from, to) in [("admin.example.com", "evil.example"), ("X-Key", "X-Other")] {
            XCTAssertTrue(stored.contains(from))
            defaults.set(Data(stored.replacingOccurrences(of: from, with: to).utf8), forKey: DataSources.key)
            let desk = desk(DataSources(defaults: defaults), clock: clock) { _ in clock.gets += 1; return Data() }
            let answer = await desk.answer("orders")
            XCTAssertEqual(answer?.isExample, true, to)
        }
        XCTAssertEqual(clock.gets, 0)
    }

    func testAnotherAddressMeanwhileGivesNobodyTheOldOnesValues() async throws {
        let sources = DataSources(defaults: defaults), clock = Clock()
        var shop = source()
        try sources.save(shop, newKey: key)
        let desk = desk(sources, clock: clock) { request in
            let isOld = request.url?.host() == "admin.example.com"
            if isOld { try await Task.sleep(for: .milliseconds(300)) }
            return Data((isOld ? "{\"total\":1}" : "{\"total\":2}").utf8)
        }
        let first = Task { await desk.answer("orders") }, joined = Task { await desk.answer("orders") }
        try await Task.sleep(for: .milliseconds(100))
        shop.address = "https://new.example"
        try sources.save(shop, newKey: key)
        let second = await desk.answer("orders")
        XCTAssertEqual(second?.data?["total"], .int(2))
        let old = await first.value
        XCTAssertNil(old?.data)
        let other = await joined.value
        XCTAssertNil(other?.data, "nor one that waited along")
        let third = await desk.answer("orders")
        XCTAssertEqual(third?.data?["total"], .int(2))
    }

    func testAServiceThatDoesntAnswerIsNotWaitedForForever() async throws {
        do {
            _ = try await PagePatience.run(wait: {}) { try await Task.sleep(for: .seconds(60)); return .null }
            XCTFail("it gave an answer")
        } catch { XCTAssertEqual(error.localizedDescription, PagePatience.gaveUp) }
        let quick = try await PagePatience.run(wait: { try? await Task.sleep(for: .seconds(60)) }) { .int(1) }
        XCTAssertEqual(quick, .int(1))
    }

    func testAChangedSourceForgetsTheOldValues() async throws {
        let sources = DataSources(defaults: defaults), clock = Clock()
        var shop = source()
        try sources.save(shop, newKey: key)
        let desk = desk(sources, clock: clock) { request in Data((request.url?.host() == "admin.example.com" ? "{\"total\":1}" : "{\"total\":2}").utf8) }
        let old = await desk.answer("orders")
        XCTAssertEqual(old?.data?["total"], .int(1))
        shop.address = "https://new.example"
        try sources.save(shop, newKey: key)
        let new = await desk.answer("orders")
        XCTAssertEqual(new?.data?["total"], .int(2))
    }

    func testTheServersLoadNamesNoAgentAndASchedulesLastLineNoKey() async throws {
        let load = try json(#"{"at":5,"processor_percent":3,"agents":[{"label":"api","memory":5}],"everything_else":4}"#)
        let job = try json(#"{"name":"Nightly tests","enabled":true,"last_run":{"state":"succeeded","finished_at":100}}"#)
        var log = "started\nAll tests passed.\n\n"
        let desk = PageDataDesk(sources: DataSources(defaults: defaults), run: { action, _ in
            switch action {
            case "server.load": return .object(["load": load])
            case "schedule.list": return .object(["schedules": .array([job])])
            default: return .object(["run": .object(["state": .string("succeeded"), "finished_at": .int(100)]), "log": .string(log)])
            }
        })
        let shown = await desk.answer("server_load")
        XCTAssertEqual(shown?.data, try json(#"{"at":5,"processor_percent":3}"#))
        let schedules = await desk.answer("schedules")
        XCTAssertEqual(schedules?.data?["schedules"]?.list?.first?["line"], .string("All tests passed."))
        log = "token=abcdef123456"
        XCTAssertEqual(PageDataDesk.schedule("x", job, .object(["log": .string(log)]))["line"], .null)
    }
}
