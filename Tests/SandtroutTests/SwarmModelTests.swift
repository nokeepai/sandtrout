import XCTest
@testable import Sandtrout

/// The swarm map's data: who is in which pool, and which messages fly.
final class SwarmModelTests: XCTestCase {
    private func seat(_ id: String, _ state: SwarmState = .working, project: String = "atlas", startedBy: String? = nil,
                      group: String? = nil, speaksFor: String? = nil) -> SwarmSeat {
        SwarmSeat(id: id, label: id, kind: .claude, state: state, doing: id + " does", project: project, startedBy: startedBy, group: group, speaksFor: speaksFor)
    }

    // MARK: - Pools

    func testGroupsComeFirstAndTheRestIsOnePoolPerProject() {
        let all = SwarmSnapshot.make([seat("a"), seat("b"), seat("c"), seat("d", project: "shop"), seat("e")],
                                     groups: [SwarmGroupSeat(id: "g", name: "glow", members: ["c", "a", "gone"], lead: "a", isPaused: true),
                                              SwarmGroupSeat(id: "empty", name: "empty", members: ["gone"])])
        XCTAssertEqual(all.pools.map(\.name), ["glow", "atlas", "shop"], "a ring nobody is in has no pool")
        XCTAssertEqual(all.pools.map(\.agentIDs), [["c", "a"], ["b", "e"], ["d"]], "a ring keeps the owner's order")
        XCTAssertEqual(all.pools.map(\.isGroup), [true, false, false])
        XCTAssertEqual(all.pools.map(\.isPaused), [true, false, false])
        XCTAssertEqual(all.agents.values.filter(\.isLead).map(\.id), ["a"])
        XCTAssertEqual(all.agents["d"]?.poolID, all.pools[2].id)
    }

    func testAHelperIsWhereItsAgentIsWhicheverComesFirst() {
        let all = SwarmSnapshot.make([seat("deep", project: "tmp", startedBy: "helper"), seat("helper", project: "tmp", startedBy: "lead"), seat("lead"),
                                      seat("own", startedBy: "lead", group: "g"), seat("x"), seat("orphan", project: "shop", startedBy: "gone")],
                                     groups: [SwarmGroupSeat(id: "g", name: "glow", members: ["x"])])
        XCTAssertEqual(all.pools.map(\.name), ["glow", "atlas", "shop"])
        XCTAssertEqual(all.pools.map(\.agentIDs), [["x", "own"], ["deep", "helper", "lead"], ["orphan"]])
    }

    func testAgentsThatNameEachOtherAreStillShown() {
        let all = SwarmSnapshot.make([seat("a", startedBy: "b"), seat("b", startedBy: "a")], groups: [])
        XCTAssertEqual(all.pools.map(\.agentIDs), [["a", "b"]])
    }

    func testAQuestionOfAChromeHelperShowsAtItsAgent() {
        let all = SwarmSnapshot.make([seat("a"), seat("chrome", .asks, speaksFor: "a"), seat("lost", .asks, speaksFor: "gone")], groups: [])
        XCTAssertEqual(all.agents["a"]?.state, .asks)
        XCTAssertEqual(all.agents["a"]?.doing, "chrome does")
        XCTAssertNil(all.agents["chrome"])
        XCTAssertEqual(all.agents["lost"]?.state, .asks, "a question is never hidden")
    }

    func testAThousandAgentsAreQuick() {
        let seats = (0..<1_000).map { seat("a\($0)", startedBy: $0 % 5 == 0 ? nil : "a\($0 - 1)") }
        let groups = (0..<60).map { group in SwarmGroupSeat(id: "g\(group)", name: "g\(group)", members: (0..<15).map { "a\(group * 15 + $0)" }) }
        let began = Date()
        let all = SwarmSnapshot.make(seats, groups: groups)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.1)
        XCTAssertEqual(all.agents.count, 1_000)
        XCTAssertEqual(all.pools.reduce(0) { $0 + $1.agentIDs.count }, 1_000)
    }

    // MARK: - Messages

    private let start = Date(timeIntervalSince1970: 1_000)
    private func post(_ key: String, _ from: SwarmPlace = .naib, _ to: SwarmPlace = .agent("a")) -> SwarmPost { SwarmPost(key: key, from: from, to: to, text: key) }

    /// Connected, and past what the service tells first.
    private func settled(_ old: [SwarmPost] = []) -> SwarmTraffic {
        var traffic = SwarmTraffic()
        traffic.take(old, isLive: true, now: start) { _ in nil }
        traffic.take(old, isLive: true, now: start + SwarmTraffic.settling) { _ in nil }
        return traffic
    }

    private func take(_ traffic: inout SwarmTraffic, _ posts: [SwarmPost], at seconds: Double, isLive: Bool = true, pools: [String: String] = [:]) -> [SwarmFlight] {
        traffic.take(posts, isLive: isLive, now: start + seconds) { pools[$0] }
        return traffic.flights
    }

    func testAMessageFliesOnceAndOldOnesNever() {
        var traffic = settled([post("old")])
        XCTAssertEqual(traffic.flights, [])
        XCTAssertEqual(take(&traffic, [post("old"), post("new")], at: 10).map(\.id), ["new"])
        XCTAssertEqual(take(&traffic, [post("old"), post("new")], at: 11).map(\.id), ["new"], "still in the air")
        XCTAssertEqual(take(&traffic, [post("old"), post("new")], at: 13), [])
        XCTAssertEqual(take(&traffic, [], at: 14), [])
        XCTAssertEqual(take(&traffic, [post("new")], at: 15), [], "back with its ring, it is no news")
    }

    func testWhatHappenedWhileTheConnectionWasDownDoesNotFly() {
        var traffic = settled()
        _ = take(&traffic, [], at: 10, isLive: false)
        XCTAssertEqual(take(&traffic, [post("missed")], at: 20), [])
        XCTAssertEqual(take(&traffic, [post("missed"), post("late")], at: 21), [])
        XCTAssertEqual(take(&traffic, [post("missed"), post("late"), post("new")], at: 23).map(\.id), ["new"])
    }

    func testManyBetweenTheSameTwoAreOneLightWithANumber() {
        var traffic = settled()
        XCTAssertEqual(take(&traffic, [post("1"), post("2"), post("back", .agent("a"), .naib)], at: 10).map(\.count), [2, 1])
        let more = take(&traffic, [post("1"), post("2"), post("3")], at: 11)
        XCTAssertEqual(more.first, SwarmFlight(id: "1", from: .naib, to: .agent("a"), text: "3", count: 3), "the same light, with the newest words")
        XCTAssertEqual(take(&traffic, [post("self", .agent("a"), .agent("a"))], at: 20), [])
    }

    func testAtMostSixteenLightsAndTheRestJoinsItsPools() {
        var traffic = settled()
        let direct = (0..<15).map { post("m\($0)", .owner, .agent("x\($0)")) }
        let toPool = post("pool", .pool("p"), .pool("q"))
        let extra = [post("e1", .agent("a"), .agent("b")), post("e2", .agent("a"), .agent("a2")), post("e3", .naib, .agent("b"))]
        let shown = take(&traffic, direct + [toPool] + extra, at: 10, pools: ["a": "p", "a2": "p", "b": "q"])
        XCTAssertEqual(shown.count, SwarmTraffic.most)
        XCTAssertEqual(shown.last?.count, 2, "from one pool to the other, as the light there says")
    }

    func testOnlyWhatLeftItsQueueIsAMessageOnItsWay() throws {
        func message(_ id: String, _ state: String, sender: String, more: String = "") -> String {
            #"{"id":"\#(id)","state":"\#(state)","text":"hello\nthere","target":"T","target_label":"t","created_at":5,"sender":\#(sender)\#(more)}"#
        }
        let naib = #"{"kind":"agent","id":"S","label":"naib"}"#, group = "00000000-0000-4000-8000-00000000000a"
        let list = [message("m1", "queued", sender: naib), message("m2", "refused", sender: naib), message("m3", "delivered", sender: naib),
                    message("m4", "read", sender: #"{"kind":"tako","id":null,"label":"Sandtrout"}"#),
                    message("m5", "sending", sender: naib, more: #","group":"\#(group)","post_id":"p1""#),
                    message("m6", "delivered", sender: naib, more: #","group":"\#(group)","post_id":"p1""#)]
        let json = #"{"epoch":"e","seq":1,"agents":[{"id":"S","label":"naib","kind":"claude","organizer":true},{"id":"T","label":"t","kind":"claude","organizer":true}],"messages":[\#(list.joined(separator: ","))]}"#
        let state = try XCTUnwrap(BrainState(snapshot: try JSONDecoder().decode(BrainJSON.self, from: Data(json.utf8))))
        let pool = try XCTUnwrap(UUID(uuidString: group)).uuidString
        let posts = MainActor.assumeIsolated { SwarmPlaces([], state) }.posts(in: state, pools: [pool])
        XCTAssertEqual(posts, [SwarmPost(key: "m3", from: .naib, to: .naib, text: "hello"), SwarmPost(key: "p1", from: .naib, to: .pool(pool), text: "hello")])
        XCTAssertEqual(MainActor.assumeIsolated { SwarmPlaces([], state) }.posts(in: state, pools: []).map(\.key), ["m3"], "nobody of that ring is here")
    }

    // MARK: - From the store

    @MainActor func testTheFeedIsReadyAtOnceAndFollowsTheStore() async throws {
        let f = MessagingFixture([("a", .working), ("b", .needsInput("Bash: make")), ("c", .failed("no disk")), ("d", .idle)])
        let group = try XCTUnwrap(f.store.createGroup("glow", of: [f["a"], f["b"]]))
        let feed = SwarmFeed(store: f.store)
        let pool = try XCTUnwrap(feed.snapshot.pools.first)
        XCTAssertEqual(pool.id, group.id.uuidString)
        XCTAssertEqual(feed.group(pool.id)?.id, group.id)
        XCTAssertTrue(feed.session(f["b"].id.uuidString) === f["b"])
        XCTAssertEqual(["a", "b", "c"].map { feed.snapshot.agents[f[$0].id.uuidString]?.state }, [.working, .asks, .failed])
        XCTAssertEqual(feed.snapshot.agents[f["b"].id.uuidString]?.doing, "Bash: make")
        f["a"].activity = "Bash: swift build"
        for _ in 0..<100 where feed.snapshot.agents[f["a"].id.uuidString]?.doing != "Bash: swift build" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(feed.snapshot.agents[f["a"].id.uuidString]?.doing, "Bash: swift build")
    }
}
