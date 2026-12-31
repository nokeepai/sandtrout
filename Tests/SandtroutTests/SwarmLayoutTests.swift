import Foundation
import XCTest
@testable import Sandtrout

/// The swarm's map: nothing covers anything, nothing moves without need, and it is quick with 1,000 agents.
final class SwarmLayoutTests: XCTestCase {
    private let window = CGSize(width: 1200, height: 800)

    private func snapshot(_ sizes: [Int], state: SwarmState = .working, states: [Int: SwarmState] = [:], isGroup: Bool = true,
                          projects: Set<Int> = []) -> SwarmSnapshot {
        var pools: [SwarmPool] = [], agents: [String: SwarmAgent] = [:]
        for (index, size) in sizes.enumerated() {
            let isGroup = isGroup && !projects.contains(index)
            let id = "g\(index)", members = (0..<size).map { "\(id)-\($0)" }
            pools.append(SwarmPool(id: id, name: id, agentIDs: members, isGroup: isGroup, isPaused: false))
            for (place, member) in members.enumerated() {
                agents[member] = SwarmAgent(id: member, label: member, kind: .claude, state: states[index] ?? state, doing: "",
                                            isLead: isGroup && place == 0, poolID: id)
            }
        }
        return SwarmSnapshot(pools: pools, agents: agents)
    }

    /// 60 groups, 1,000 agents, from 2 to 80 in a group.
    private var large: SwarmSnapshot {
        var sizes = (0..<59).map { 2 + ($0 * 7) % 24 }
        sizes.append(1000 - sizes.reduce(0, +))
        return snapshot(sizes, states: [3: .asks, 9: .done, 10: .done, 11: .failed, 12: .resting])
    }

    /// With room for rounding far from zero, which `CGRect.contains` doesn't have everywhere.
    private func holds(_ outer: CGRect?, _ inner: CGRect) -> Bool {
        guard let outer = outer?.insetBy(dx: -0.01, dy: -0.01) else { return false }
        return outer.minX <= inner.minX && outer.minY <= inner.minY && outer.maxX >= inner.maxX && outer.maxY >= inner.maxY
    }

    private func assertNothingOverlaps(_ layout: SwarmLayout, _ snapshot: SwarmSnapshot, line: UInt = #line) {
        let live = snapshot.pools.filter { layout.doneScales[$0.id] == nil }.compactMap { layout.pools[$0.id] }
        for (index, a) in live.enumerated() {
            let zoom = layout.fit(in: window).zoom
            XCTAssertGreaterThan((hypot(a.midX - layout.naib.x, a.midY - layout.naib.y) - a.width / 2) * zoom, 64, "too near Naib", line: line)
            for b in live[(index + 1)...] {
                XCTAssertGreaterThan(hypot(a.midX - b.midX, a.midY - b.midY), (a.width + b.width) / 2, line: line)
            }
            if let done = layout.doneArea { XCTAssertFalse(a.intersects(done), line: line) }
        }
        for pool in snapshot.pools where layout.doneScales[pool.id] == nil {
            let points = pool.agentIDs.compactMap { layout.agents[$0] }
            XCTAssertEqual(points.count, pool.agentIDs.count, line: line)
            // A hair smaller, so that boxes which only touch don't count.
            let boxes = points.map { SwarmLayout.agentBox.offsetBy(dx: $0.x, dy: $0.y).insetBy(dx: 0.01, dy: 0.01) }
            // Name and count have the top to themselves.
            let label = (layout.pools[pool.id]?.minY ?? 0) + layout.labelRoom
            for (index, box) in boxes.enumerated() {
                XCTAssertGreaterThan(box.minY, label, line: line)
                XCTAssertTrue(holds(layout.pools[pool.id], box), line: line)
                for other in boxes[(index + 1)...] { XCTAssertFalse(box.intersects(other), line: line) }
            }
        }
        for rect in layout.pools.values { XCTAssertTrue(holds(layout.bounds, rect), line: line) }
    }

    func testNothingOverlapsFromOneGroupToSixty() {
        for value in [snapshot([]), snapshot([1]), snapshot([8, 3]), snapshot([0, 1, 7, 8, 19, 20, 200]), snapshot([1, 4], isGroup: false), large] {
            assertNothingOverlaps(SwarmLayout.make(value, keeping: nil, in: window), value)
        }
    }

    func testTheLeadIsInTheMiddle() throws {
        // Three stand close together, with the lead above the other two.
        let few = SwarmLayout.make(snapshot([3]), keeping: nil, in: window), top = try XCTUnwrap(few.agents["g0-0"])
        XCTAssertEqual(top.x, few.pools["g0"]?.midX ?? 0, accuracy: 0.01)
        for id in 1...2 { XCTAssertGreaterThan(few.agents["g0-\(id)"]?.y ?? 0, top.y) }

        let layout = SwarmLayout.make(snapshot([7]), keeping: nil, in: window)
        let lead = try XCTUnwrap(layout.agents["g0-0"]), pool = try XCTUnwrap(layout.pools["g0"])
        XCTAssertEqual(lead.x, pool.midX, accuracy: 0.01)
        XCTAssertEqual(lead.y, pool.midY + layout.labelRoom / 2 - 16, accuracy: 0.01)
        for id in 1...6 {
            let point = try XCTUnwrap(layout.agents["g0-\(id)"])
            XCTAssertEqual(hypot(point.x - lead.x, point.y - lead.y), 140, accuracy: 0.01)
        }
    }

    /// As in the first real picture: two groups stood in a column, and half of the map was empty.
    func testAFewGroupsUseTheShapeOfTheSpace() {
        let value = snapshot([3, 6]), insets = SwarmInsets(top: 150, left: 16, bottom: 70, right: 16)
        for (size, least) in [(CGSize(width: 1300, height: 820), 0.95), (CGSize(width: 840, height: 1010), 0.85), (CGSize(width: 500, height: 1100), 0.6)] {
            let layout = SwarmLayout.make(value, keeping: nil, in: size, insets: insets), fit = layout.fit(in: size, insets: insets)
            XCTAssertGreaterThan(fit.zoom, least, "\(size)")
            let shown = CGRect(x: layout.bounds.minX * fit.zoom + fit.offset.x, y: layout.bounds.minY * fit.zoom + fit.offset.y,
                               width: layout.bounds.width * fit.zoom, height: layout.bounds.height * fit.zoom)
            XCTAssertTrue(holds(CGRect(x: 16, y: 150, width: size.width - 32, height: size.height - 220), shown), "under the search or the buttons")
        }
    }

    /// The most common case: beside the chat the map is about 700 x 780, with the search row over its top.
    func testTwoGroupsBesideTheChatAreLargeAndTheirNamesFit() throws {
        let swarm = snapshot([6, 3, 1], projects: [2]), size = CGSize(width: 700, height: 780)
        let insets = SwarmInsets(top: 46, left: 12, bottom: 62, right: 12)
        // Also when the window was smaller, or the chat hidden, before.
        for before in [nil, CGSize(width: 350, height: 390), CGSize(width: 480, height: 700), CGSize(width: 1000, height: 780)] {
            let old = before.map { SwarmLayout.make(swarm, keeping: nil, in: $0, insets: insets) }
            let layout = SwarmLayout.make(swarm, keeping: old, in: size, insets: insets), fit = layout.fit(in: size, insets: insets)
            XCTAssertGreaterThan(fit.zoom, 0.6)
            let first = try XCTUnwrap(layout.pools["g0"]), second = try XCTUnwrap(layout.pools["g1"])
            XCTAssertGreaterThan(abs(first.midX - second.midX), first.width / 2, "in one column")
            for rect in layout.pools.values { XCTAssertGreaterThanOrEqual(rect.minY * fit.zoom + fit.offset.y, insets.top - 0.01) }
            for pool in swarm.pools {
                let rooms = SwarmRooms(pool, in: swarm, layout, zoom: fit.zoom)
                // "price-review" is 73 points wide.
                for id in pool.agentIDs { XCTAssertGreaterThan(rooms[id].name, 80, id) }
            }
        }
    }

    func testAPoolIsAsLargeAsItsAgentsNeed() throws {
        let layout = SwarmLayout.make(snapshot([7, 3, 1], projects: [2]), keeping: nil, in: window)
        let widths = try ["g0", "g1", "g2"].map { try XCTUnwrap(layout.pools[$0]).width }
        XCTAssertGreaterThan(widths[0], widths[1] * 1.2)
        XCTAssertGreaterThan(widths[1], widths[2] * 1.2)
    }

    func testNaibIsBetweenTheGroupsOrAboveThem() {
        for sizes in [[3], [6, 3], [7, 7], [6, 3, 1], [3, 3, 3], [7, 7, 7, 7]] {
            for size in [CGSize(width: 700, height: 780), CGSize(width: 1080, height: 740)] {
                let layout = SwarmLayout.make(snapshot(sizes), keeping: nil, in: size), naib = layout.naib
                XCTAssertLessThan(abs(naib.x - layout.bounds.midX), layout.bounds.width * 0.35, "\(sizes)")
                let isAbove = layout.pools.values.allSatisfy { $0.midY > naib.y }
                XCTAssertTrue(isAbove || abs(naib.y - layout.bounds.midY) < layout.bounds.height * 0.35, "\(sizes)")
            }
        }
    }

    func testWordsFitWhenEverythingIsShown() {
        for value in [snapshot([3, 6]), snapshot([5, 9, 3, 12, 4, 7, 2]), large] {
            let layout = SwarmLayout.make(value, keeping: nil, in: window), zoom = layout.fit(in: window).zoom
            XCTAssertGreaterThan(layout.labelRoom * zoom, 32)
            if layout.doneArea != nil { XCTAssertGreaterThan(layout.doneLabelRoom * zoom, 18) }
        }
    }

    func testAskingAndWorkingGroupsAreNearestTheCentre() throws {
        let layout = SwarmLayout.make(snapshot(Array(repeating: 5, count: 20), state: .resting, states: [13: .asks, 17: .working]), keeping: nil, in: window)
        // As the layout counts it: in a wide window, sideways is nearer.
        func distance(_ id: String) throws -> CGFloat {
            let point = try XCTUnwrap(layout.point(of: .pool(id)))
            return hypot((point.x - layout.naib.x) / 1.5.squareRoot(), (point.y - layout.naib.y) * 1.5.squareRoot())
        }
        let others = try (0..<20).filter { $0 != 13 && $0 != 17 }.map { try distance("g\($0)") }
        XCTAssertLessThanOrEqual(try distance("g13"), try distance("g17") + 0.01)
        XCTAssertLessThanOrEqual(try distance("g17"), try XCTUnwrap(others.min()) + 0.01)
    }

    func testAnAgentsStateOrALittleResizeMovesNothing() {
        let first = SwarmLayout.make(snapshot([8, 3, 5]), keeping: nil, in: window)
        XCTAssertEqual(SwarmLayout.make(snapshot([8, 3, 5], states: [1: .asks]), keeping: first, in: window), first)
        XCTAssertEqual(SwarmLayout.make(snapshot([8, 3, 5]), keeping: first, in: CGSize(width: 1120, height: 800)), first)
        XCTAssertNotEqual(SwarmLayout.make(snapshot([8, 3, 5]), keeping: first, in: CGSize(width: 500, height: 900)), first)
    }

    func testOthersStayWhenGroupsComeGrowAndGo() {
        let before = snapshot([8, 3, 5, 6]), first = SwarmLayout.make(before, keeping: nil, in: window)
        let after = snapshot([8, 19, 5, 6, 12]), second = SwarmLayout.make(after, keeping: first, in: window)
        assertNothingOverlaps(second, after)
        for id in ["g0", "g2", "g3"] { XCTAssertEqual(second.pools[id], first.pools[id]) }
        for id in ["g0-7", "g2-4", "g3-1"] { XCTAssertEqual(second.agents[id], first.agents[id]) }

        let fewer = SwarmSnapshot(pools: after.pools.filter { $0.id != "g0" }, agents: after.agents)
        let third = SwarmLayout.make(fewer, keeping: second, in: window)
        XCTAssertNil(third.pools["g0"])
        XCTAssertNil(third.agents["g0-1"])
        for id in ["g1", "g2", "g3", "g4"] { XCTAssertEqual(third.pools[id], second.pools[id]) }
    }

    func testAGroupBeingCreatedMovesNobody() {
        var layout = SwarmLayout.make(snapshot([4, 1]), keeping: nil, in: window)
        for size in 2...7 {
            let value = snapshot([4, size]), next = SwarmLayout.make(value, keeping: layout, in: window)
            assertNothingOverlaps(next, value)
            XCTAssertEqual(next.pools["g0"], layout.pools["g0"])
            for id in 0..<4 { XCTAssertEqual(next.agents["g0-\(id)"], layout.agents["g0-\(id)"]) }
            layout = next
        }
    }

    func testAnAgentThatLeavesMovesNoOneAndANewLeadTakesTheMiddle() {
        let before = snapshot([7]), first = SwarmLayout.make(before, keeping: nil, in: window)
        var agents = before.agents
        agents["g0-0"] = nil
        agents["g0-4"] = SwarmAgent(id: "g0-4", label: "", kind: .claude, state: .working, doing: "", isLead: true, poolID: "g0")
        let pool = SwarmPool(id: "g0", name: "", agentIDs: before.pools[0].agentIDs.filter { $0 != "g0-0" }, isGroup: true, isPaused: false)
        let second = SwarmLayout.make(SwarmSnapshot(pools: [pool], agents: agents), keeping: first, in: window)
        XCTAssertEqual(second.agents["g0-4"], first.agents["g0-0"])
        for id in ["g0-1", "g0-2", "g0-3", "g0-5", "g0-6"] { XCTAssertEqual(second.agents[id], first.agents[id]) }
    }

    func testFinishedGroupsShrinkAtTheEdgeAndComeBack() throws {
        let sizes = Array(repeating: 6, count: 16), first = SwarmLayout.make(snapshot(sizes), keeping: nil, in: window)
        let finished = snapshot(sizes, states: Dictionary(uniqueKeysWithValues: (0..<13).map { ($0, .done) }))
        let second = SwarmLayout.make(finished, keeping: first, in: window)
        assertNothingOverlaps(second, finished)
        XCTAssertEqual(second.doneScales.count, 13)
        let area = try XCTUnwrap(second.doneArea), small = (0..<13).compactMap { second.pools["g\($0)"] }
        for (index, rect) in small.enumerated() {
            XCTAssertTrue(holds(area, rect))
            for other in small[(index + 1)...] { XCTAssertFalse(rect.intersects(other)) }
        }
        for id in ["g13", "g14", "g15"] { XCTAssertEqual(second.pools[id], first.pools[id]) }
        XCTAssertEqual(SwarmLayout.make(snapshot(sizes), keeping: second, in: window).pools, first.pools)
    }

    func testOnlyAGroupWithSomebodyDoneAndNobodyBusyIsFinished() {
        let value = snapshot([2, 2, 2, 2], states: [0: .done, 1: .resting, 2: .failed])
        XCTAssertEqual(Set(SwarmLayout.make(value, keeping: nil, in: window).doneScales.keys), ["g0"])
        XCTAssertTrue(SwarmLayout.make(snapshot([2], state: .done, isGroup: false), keeping: nil, in: window).doneScales.isEmpty)
    }

    func testAThousandAgentsAreQuick() {
        let value = large, clock = ContinuousClock()
        XCTAssertEqual(value.agents.count, 1000)
        var layout: SwarmLayout?
        // The best of a few, so a busy Mac doesn't fail it.
        let first = (0..<10).map { _ in clock.measure { layout = SwarmLayout.make(value, keeping: nil, in: window) } }.min()
        XCTAssertLessThan(first ?? .seconds(1), .milliseconds(10))
        let again = (0..<10).map { _ in clock.measure { _ = SwarmLayout.make(value, keeping: layout, in: window) } }.min()
        XCTAssertLessThan(again ?? .seconds(1), .milliseconds(3))
    }
}
