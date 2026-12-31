import Foundation

/// What lies over the map's edges, in points on screen: the search field, a card, the zoom buttons.
struct SwarmInsets: Equatable {
    var top: CGFloat = 0
    var left: CGFloat = 0
    var bottom: CGFloat = 0
    var right: CGFloat = 0
}

/// Where everything on the swarm's map is. Pure, so it can be tested without a window.
///
/// Places are in the map's own points, y down. At zoom 1 there is room for each agent's mark,
/// name and activity. The map moves and scales the whole; `bounds` is what "Fit" shows.
struct SwarmLayout: Equatable {
    /// The square around each pool's circle.
    private(set) var pools: [String: CGRect] = [:]
    /// The middle of each agent's mark. Its name and activity go under it.
    private(set) var agents: [String: CGPoint] = [:]
    private(set) var naib = CGPoint.zero
    /// The height at the top inside each full-size pool that is free for its name and count. Words keep their size on
    /// screen, so the smaller "Fit" makes the map, the more of it they need.
    private(set) var labelRoom: CGFloat = 0
    /// Finished groups, drawn small. How much smaller than at zoom 1, so the map knows that names don't fit.
    private(set) var doneScales: [String: CGFloat] = [:]
    /// The area of the finished groups. `doneLabelRoom` at its top is free for "12 done".
    private(set) var doneArea: CGRect?
    private(set) var doneLabelRoom: CGFloat = 0
    private(set) var bounds = CGRect.zero

    /// What decides the places. While it stays the same, so does the layout.
    private var shape: [Shape] = []
    private var slots: [String: [String: Int]] = [:]
    /// The highest seat each pool has room for. It doesn't shrink when somebody leaves.
    private var reaches: [String: Int] = [:]
    private var doneSlots: [String: Int] = [:]
    /// The last place of each pool at full size, so a group that goes on after "done" comes back to it.
    private var homes: [String: CGPoint] = [:]
    /// The free space this was made for.
    private var space = CGSize.zero
    private var naibReach: CGFloat = 0
    private var doneColumns = 11

    private struct Shape: Equatable {
        let id: String
        let agentIDs: [String]
        let lead: String?
        let isGroup: Bool
        let isDone: Bool
    }

    private struct Circle {
        var center: CGPoint
        let radius: CGFloat
        /// To any other circle. The larger one of two counts.
        var gap = SwarmLayout.gap

        var rect: CGRect { CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2) }
    }

    /// An agent's mark, name and activity, from its place in `agents`.
    static let agentBox = CGRect(x: -56, y: -26, width: 112, height: 84)
    /// The diagonal of `agentBox`: two agents this far apart never cover each other, whatever the direction.
    private static let step: CGFloat = 140
    /// From the outer ring to where the last agent's words end.
    private static let margin: CGFloat = 84
    private static let gap: CGFloat = 28
    /// Words go under a mark, so agents sit this much above the middle of their circle.
    private static let lift: CGFloat = 16
    /// On screen: a pool's name and count, "12 done", Naib with its name when the map is small, and the free space round it.
    private static let labelHeight: CGFloat = 40
    private static let doneLabelHeight: CGFloat = 26
    private static let naibSide: CGFloat = 64
    private static let naibGap: CGFloat = 40
    /// Up to this many groups, each place is chosen so that the whole gets as large as possible on screen.
    private static let fewPools = 14
    /// How much smaller everything may get to have Naib between the groups instead of at an edge.
    private static let asideCost: CGFloat = 0.35
    /// How much larger a few groups must get in a resized window to be worth new places.
    private static let worthMoving: CGFloat = 1.15

    /// `keeping` is the layout before this one: what is in it stays where it is, also when the window changes size,
    /// unless a few groups would then stay much smaller than they need to be.
    static func make(_ snapshot: SwarmSnapshot, keeping: SwarmLayout?, in size: CGSize, insets: SwarmInsets = SwarmInsets()) -> SwarmLayout {
        let shape = snapshot.pools.map { pool in
            Shape(id: pool.id, agentIDs: pool.agentIDs, lead: pool.agentIDs.first { snapshot.agents[$0]?.isLead == true },
                  isGroup: pool.isGroup, isDone: isDone(pool, in: snapshot))
        }
        let space = space(size, insets)
        let keeping = keeping.flatMap { $0.fits(space) ? $0 : nil }
        if let keeping, keeping.shape == shape { return keeping.orLarger(snapshot, in: size, insets: insets) }
        var layout = SwarmLayout()
        layout.shape = shape
        layout.space = keeping?.space ?? space
        for pool in shape {
            layout.slots[pool.id] = seats(pool, before: keeping?.slots[pool.id] ?? [:])
            layout.reaches[pool.id] = reach(of: layout.slots[pool.id] ?? [:], isGroup: pool.isGroup, before: keeping?.reaches[pool.id])
        }
        layout.measure(keeping: keeping)
        // Words that no longer fit would lie over the neighbours. This happens when the swarm has grown to a multiple.
        if let keeping, layout.labelRoom > keeping.labelRoom * 1.5 { return make(snapshot, keeping: nil, in: size, insets: insets) }
        if let keeping { layout.labelRoom = keeping.labelRoom }
        let ranks = Dictionary(snapshot.pools.map { ($0.id, rank($0, in: snapshot)) }, uniquingKeysWith: { first, _ in first })
        let live = layout.placeLive(ranks: ranks, keeping: keeping)
        layout.placeDone(under: live, keeping: keeping)
        layout.placeAgents()
        return layout
    }

    /// A window often opens small and grows, and the places from then would leave half of it empty.
    private func orLarger(_ snapshot: SwarmSnapshot, in size: CGSize, insets: SwarmInsets) -> SwarmLayout {
        guard space != Self.space(size, insets), shape.count <= Self.fewPools else { return self }
        let fresh = Self.make(snapshot, keeping: nil, in: size, insets: insets)
        return fresh.fit(in: size, insets: insets).zoom > fit(in: size, insets: insets).zoom * Self.worthMoving ? fresh : self
    }

    /// "Fit": everything as large as the free space allows, in its middle. On screen a place is at `point * zoom + offset`.
    func fit(in size: CGSize, insets: SwarmInsets = SwarmInsets()) -> (zoom: CGFloat, offset: CGPoint) {
        let space = Self.space(size, insets)
        let zoom = min(space.width / max(bounds.width, 1), space.height / max(bounds.height, 1), 1)
        return (zoom, CGPoint(x: insets.left + space.width / 2 - bounds.midX * zoom, y: insets.top + space.height / 2 - bounds.midY * zoom))
    }

    /// What is free. Never less than a small square, however little the window leaves.
    private static func space(_ size: CGSize, _ insets: SwarmInsets) -> CGSize {
        CGSize(width: max(size.width - insets.left - insets.right, 80), height: max(size.height - insets.top - insets.bottom, 80))
    }

    /// Nil for the owner, who isn't on the map, and for what isn't there any more.
    func point(of place: SwarmPlace) -> CGPoint? {
        switch place {
        case .naib: naib
        case .owner: nil
        case .agent(let id): agents[id]
        case .pool(let id): pools[id].map { CGPoint(x: $0.midX, y: $0.midY) }
        }
    }

    /// A group in which somebody is done and the others rest. If all only rest, nothing is finished: it may just have
    /// been created. One that failed or asks keeps its size.
    private static func isDone(_ pool: SwarmPool, in snapshot: SwarmSnapshot) -> Bool {
        let states = pool.agentIDs.map { snapshot.agents[$0]?.state }
        return pool.isGroup && states.contains(.done) && states.allSatisfy { $0 == .done || $0 == .resting }
    }

    /// Lower is nearer the centre.
    private static func rank(_ pool: SwarmPool, in snapshot: SwarmSnapshot) -> Int {
        var isWorking = false
        for id in pool.agentIDs {
            switch snapshot.agents[id]?.state {
            case .asks: return 0
            case .working: isWorking = true
            default: break
            }
        }
        return isWorking ? 1 : 2
    }

    private var aspect: CGFloat { min(max(space.width / max(space.height, 1), 0.4), 2.5) }

    /// Whether these places still suit the free space. Only a very different shape is worth moving everything.
    private func fits(_ new: CGSize) -> Bool {
        let old = space.width / max(space.height, 1), ratio = (new.width / new.height) / max(old, 0.01)
        return ratio < 1.5 && ratio > 1 / 1.5
    }

    /// How much words need, from a guess at how small "Fit" will be: the pools' own size depends on it in turn.
    private mutating func measure(keeping: SwarmLayout?) {
        let rings = shape.filter { !$0.isDone }.map { clusterRadius($0) }
        var zoom: CGFloat = 1
        for _ in 0..<8 {
            labelRoom = Self.labelHeight / zoom
            let used = rings.reduce(0) { $0 + pow(2 * $1 + labelRoom + Self.gap, 2) } + pow((Self.naibSide + Self.naibGap) / zoom, 2)
            // Circles never fill a space: about half of it is a good packing.
            zoom = (zoom + min(1, (space.width * space.height * 0.52 / used).squareRoot())) / 2
        }
        labelRoom = Self.labelHeight / zoom
        doneLabelRoom = keeping?.doneLabelRoom ?? Self.doneLabelHeight / zoom
        naibReach = keeping?.naibReach ?? max(80, Self.naibSide / 2 / zoom)
    }
}

// MARK: - Agents in a pool

/// Seat 0 is the middle, then come rings of 6, 12, 18 and so on. A seat has one place for good, so nobody moves
/// when somebody comes or goes.
extension SwarmLayout {
    private static func ring(ofSeat seat: Int) -> Int {
        Int(((Double(9 + 12 * seat).squareRoot() - 3) / 6).rounded(.up))
    }

    private static func lastSeat(ofRing ring: Int) -> Int { 3 * ring * (ring + 1) }

    /// From the pool's middle.
    private static func offset(ofSeat seat: Int) -> CGPoint {
        guard seat > 0 else { return .zero }
        let ring = ring(ofSeat: seat), index = seat - lastSeat(ofRing: ring - 1) - 1
        // The first two sit side by side under the lead, and the others close to them. In rows, each has the
        // whole step's width for its name.
        if ring == 1 {
            let angle = CGFloat([1, 2, 0, 3, 4, 5][index]) / 3 * .pi
            return CGPoint(x: cos(angle) * step, y: sin(angle) * step)
        }
        // Round the ring in six steps, so that few agents are spread out too.
        let spoke = [0, 2, 4, 1, 3, 5][index % 6]
        let angle = CGFloat(spoke * ring + index / 6) / CGFloat(6 * ring) * 2 * .pi - .pi / 2
        let radius = step * CGFloat(ring)
        return CGPoint(x: cos(angle) * radius, y: sin(angle) * radius)
    }

    private static func seats(_ pool: Shape, before: [String: Int]) -> [String: Int] {
        // Whoever sits in a ring that is no longer needed moves in; the others stay.
        let last = lastSeat(ofRing: ring(ofSeat: max(pool.agentIDs.count - 1, 0)))
        var seats: [String: Int] = [:]
        for id in pool.agentIDs { if let seat = before[id], seat <= last { seats[id] = seat } }
        var taken = Set(seats.values), next = 0
        // A lead that is new comes first, and so gets the middle if it is free.
        for id in [pool.lead].compactMap({ $0 }) + pool.agentIDs where seats[id] == nil {
            while taken.contains(next) { next += 1 }
            seats[id] = next
            taken.insert(next)
        }
        if let lead = pool.lead, let seat = seats[lead], seat != 0 {
            if let other = seats.first(where: { $0.value == 0 })?.key { seats[other] = seat }
            seats[lead] = 0
        }
        return seats
    }

    /// A group has room for three from the start, so it doesn't grow with each agent that is being created.
    private static func reach(of seats: [String: Int], isGroup: Bool, before: Int?) -> Int {
        let last = max(seats.values.max() ?? 0, isGroup ? 2 : 0)
        guard let before, before > last, ring(ofSeat: before) == ring(ofSeat: last) else { return last }
        return before
    }

    /// The smallest circle round seat 0 up to this one, from seat 0. From the fifth agent on it is the whole ring.
    private static func cluster(upTo seat: Int) -> (middle: CGPoint, radius: CGFloat) {
        let row = step * 0.75.squareRoot()
        switch seat {
        case 0: return (.zero, 0)
        case 1: return (CGPoint(x: step / 4, y: row / 2), step / 2)
        case 2: return (CGPoint(x: 0, y: row * 2 / 3), row * 2 / 3)
        case 3: return (CGPoint(x: step / 4, y: row / 2), row)
        default: return (.zero, step * CGFloat(ring(ofSeat: seat)))
        }
    }

    private func cluster(_ id: String) -> (middle: CGPoint, radius: CGFloat) { Self.cluster(upTo: reaches[id] ?? 0) }

    private func clusterRadius(_ pool: Shape) -> CGFloat { cluster(pool.id).radius + Self.margin }

    /// The agents and, above them, the label.
    private func radius(_ pool: Shape) -> CGFloat { clusterRadius(pool) + labelRoom / 2 }

    private mutating func placeAgents() {
        agents.reserveCapacity(shape.reduce(0) { $0 + $1.agentIDs.count })
        for pool in shape {
            guard let rect = pools[pool.id], let seats = slots[pool.id] else { continue }
            let middle = cluster(pool.id).middle
            let scale = doneScales[pool.id] ?? 1, down = doneScales[pool.id] == nil ? labelRoom / 2 - Self.lift : 0
            for (id, seat) in seats {
                let offset = Self.offset(ofSeat: seat)
                agents[id] = CGPoint(x: rect.midX + (offset.x - middle.x) * scale, y: rect.midY + down + (offset.y - middle.y) * scale)
            }
        }
    }
}

// MARK: - Pools on the map

extension SwarmLayout {
    /// First those that can stay, then those that grew into a neighbour, then the new ones.
    private mutating func placeLive(ranks: [String: Int], keeping: SwarmLayout?) -> [Circle] {
        let ids = Set(shape.map(\.id))
        homes = (keeping?.homes ?? [:]).filter { ids.contains($0.key) }
        var placed: [Circle] = [], grown: [Waiting] = [], waiting: [Waiting] = []
        if let keeping {
            naib = keeping.naib
            placed.append(naibCircle(at: naib))
        }
        for pool in shape where !pool.isDone {
            let radius = radius(pool)
            guard let old = keeping?.pools[pool.id], keeping?.doneScales[pool.id] == nil, let home = homes[pool.id] else {
                waiting.append(Waiting(id: pool.id, radius: radius, home: homes[pool.id], rank: ranks[pool.id] ?? 2))
                continue
            }
            if radius > old.width / 2 + 0.001 {
                // Round the agents that are there, so that they only move if a neighbour is in the way.
                let before = Self.cluster(upTo: keeping?.reaches[pool.id] ?? 0).middle, now = cluster(pool.id).middle
                let around = CGPoint(x: home.x + now.x - before.x, y: home.y + now.y - before.y)
                grown.append(Waiting(id: pool.id, radius: radius, home: around, rank: 0))
            } else {
                placed.append(Circle(center: home, radius: radius))
                settle(pool.id, Circle(center: home, radius: radius))
            }
        }
        waiting.sort { ($0.rank, -$0.radius, $0.id) < ($1.rank, -$1.radius, $1.id) }
        if keeping == nil, waiting.count <= Self.fewPools { return arrange(waiting) }
        if keeping == nil { placed.append(naibCircle(at: naib)) }
        for pool in grown + waiting {
            let circle = Circle(center: pool.home ?? naib, radius: pool.radius)
            let isFew = keeping != nil && pool.home == nil && placed.count <= Self.fewPools
            let place = isFew ? largest(circle, among: placed) : Self.freeCircle(circle, among: placed, aspect: aspect)
            placed.append(place)
            settle(pool.id, place)
        }
        return placed
    }

    private struct Waiting {
        let id: String
        let radius: CGFloat
        let home: CGPoint?
        let rank: Int
    }

    private func naibCircle(at point: CGPoint) -> Circle {
        // Its reach is on the map, the free space round it on screen.
        Circle(center: point, radius: naibReach, gap: max(Self.naibGap, Self.naibGap * labelRoom / Self.labelHeight))
    }

    /// One way to place a few pools and Naib. `turn` is Naib's index among the places.
    private struct Attempt {
        var places: [Circle]
        let order: [Waiting]
        let turn: Int
    }

    /// A few pools from nothing: tries some orders, Naib among them, in their middle and above them, and takes
    /// what gets largest on screen without leaving Naib at an edge.
    private mutating func arrange(_ pools: [Waiting]) -> [Circle] {
        let bySize = pools.sorted { ($0.radius, $1.id) > ($1.radius, $0.id) }
        var best: (worth: CGFloat, attempt: Attempt)?
        for order in [pools, bySize] {
            for attempt in attempts(order) {
                let worth = min(scale(of: attempt.places), 1) * (1 - Self.asideCost * Self.aside(attempt))
                // Asking and working ones come first in the first order, so another has to be clearly better.
                if worth > (best?.worth ?? 0) * 1.03 { best = (worth, attempt) }
            }
        }
        guard let attempt = best?.attempt else { return [] }
        let places = spread(attempt.places)
        naib = places[attempt.turn].center
        for (index, pool) in attempt.order.enumerated() { settle(pool.id, places[index < attempt.turn ? index : index + 1]) }
        return places
    }

    private func attempts(_ order: [Waiting]) -> [Attempt] {
        let circles = order.map { Circle(center: .zero, radius: $0.radius) }, naib = naibCircle(at: .zero)
        let among = Set([1, 2, order.count].filter { $0 <= order.count }).sorted().map { turn in
            var all = circles
            all.insert(naib, at: turn)
            return Attempt(places: all.reduce(into: []) { $0.append(largest($1, among: $0)) }, order: order, turn: turn)
        }
        let around = circles.reduce(into: [naib]) { $0.append(largest($1, among: $0, around: naib.center)) }
        let below = circles.reduce(into: [Circle]()) { $0.append(largest($1, among: $0)) }
        return among + [Attempt(places: around, order: order, turn: 0),
                        Attempt(places: below + [Self.above(below, naib)], order: order, turn: order.count)]
    }

    /// Over the middle of all, as near as they let it.
    private static func above(_ circles: [Circle], _ naib: Circle) -> Circle {
        guard !circles.isEmpty else { return naib }
        let x = edge(of: circles).midX
        let y = circles.compactMap { circle -> CGFloat? in
            let reach = circle.radius + naib.radius + max(circle.gap, naib.gap), aside = circle.center.x - x
            return abs(aside) < reach ? circle.center.y - (reach * reach - aside * aside).squareRoot() : nil
        }.min() ?? 0
        return Circle(center: CGPoint(x: x, y: y), radius: naib.radius, gap: naib.gap)
    }

    /// 0 with Naib in the middle or over the middle of all groups, 1 at an edge.
    private static func aside(_ attempt: Attempt) -> CGFloat {
        let edge = edge(of: attempt.places), naib = attempt.places[attempt.turn]
        let across = abs(naib.center.x - edge.midX) / (edge.width / 2), along = abs(naib.center.y - edge.midY) / (edge.height / 2)
        let isAbove = attempt.places.enumerated().allSatisfy { $0.offset == attempt.turn || $0.element.center.y > naib.rect.maxY }
        return max(across, isAbove ? 0 : along)
    }

    /// Where the whole stays largest on screen, and of those places the one nearest its middle. With `around`, that
    /// point stays the middle: what is on one side of it needs as much room on the other.
    private func largest(_ circle: Circle, among placed: [Circle], around hub: CGPoint? = nil) -> Circle {
        guard !placed.isEmpty else { return circle }
        let edge = Self.edge(of: placed), middle = CGPoint(x: edge.midX, y: edge.midY)
        var best = circle, bestCost = CGFloat.infinity
        for other in placed {
            let reach = other.radius + circle.radius + max(other.gap, circle.gap)
            for direction in Self.directions {
                var next = circle
                next.center = CGPoint(x: other.center.x + direction.x * reach, y: other.center.y + direction.y * reach)
                let whole = edge.union(next.rect), aim = hub.map { CGPoint(x: whole.midX - $0.x, y: whole.midY - $0.y) }
                let side = aim.map { CGSize(width: whole.width + 2 * abs($0.x), height: whole.height + 2 * abs($0.y)) } ?? whole.size
                let off = aim.map { hypot($0.x, $0.y) * 5 } ?? hypot(next.center.x - middle.x, next.center.y - middle.y)
                let cost = max(side.width / space.width, side.height / space.height) + off / (space.width + space.height) * 0.02
                guard cost < bestCost, placed.allSatisfy({ Self.isFree(next, beside: $0) }) else { continue }
                (best, bestCost) = (next, cost)
            }
        }
        return best
    }

    private static func isFree(_ one: Circle, beside other: Circle) -> Bool {
        hypot(one.center.x - other.center.x, one.center.y - other.center.y) > one.radius + other.radius + max(one.gap, other.gap) - 0.01
    }

    private static func edge(of circles: [Circle]) -> CGRect { circles.reduce(CGRect.null) { $0.union($1.rect) } }

    private func scale(of circles: [Circle]) -> CGFloat {
        let edge = Self.edge(of: circles)
        return min(space.width / max(edge.width, 1), space.height / max(edge.height, 1))
    }

    /// What one side has left over goes between the pools. They only get further apart, so none can touch.
    private func spread(_ circles: [Circle]) -> [Circle] {
        let edge = Self.edge(of: circles), scale = min(scale(of: circles), 1)
        func factor(_ side: CGFloat, _ length: CGFloat, _ centers: [CGFloat]) -> CGFloat {
            let span = (centers.max() ?? 0) - (centers.min() ?? 0)
            return span < 1 ? 1 : min(max(1 + (side / scale * 0.94 - length) / span, 1), 1.4)
        }
        let x = factor(space.width, edge.width, circles.map(\.center.x)), y = factor(space.height, edge.height, circles.map(\.center.y))
        return circles.map { circle in
            var moved = circle
            moved.center = CGPoint(x: circle.center.x * x, y: circle.center.y * y)
            return moved
        }
    }

    private mutating func settle(_ id: String, _ circle: Circle) {
        pools[id] = circle.rect
        homes[id] = circle.center
    }

    private static let directions: [CGPoint] = (0..<24).map {
        let angle = CGFloat($0) / 24 * 2 * .pi
        return CGPoint(x: cos(angle), y: sin(angle))
    }

    /// The nearest free place, looking from the circle's own in every direction. In a wide window, sideways counts as nearer.
    private static func freeCircle(_ circle: Circle, among placed: [Circle], aspect: CGFloat) -> Circle {
        let home = circle.center
        var best = home, bestCost = CGFloat.infinity
        for direction in directions {
            let cost = hypot(direction.x / aspect.squareRoot(), direction.y * aspect.squareRoot())
            var distance: CGFloat = 0, isBlocked = true
            while isBlocked, distance * cost < bestCost {
                isBlocked = false
                for other in placed {
                    guard let exit = exit(from: other, reach: circle.radius + other.radius + max(circle.gap, other.gap), at: distance, along: direction, home: home) else { continue }
                    distance = exit
                    isBlocked = true
                }
            }
            guard !isBlocked, distance * cost < bestCost else { continue }
            bestCost = distance * cost
            best = CGPoint(x: home.x + direction.x * distance, y: home.y + direction.y * distance)
        }
        return Circle(center: best, radius: circle.radius)
    }

    /// How far to go on until `other` is no longer in the way, or nil if it isn't.
    private static func exit(from other: Circle, reach: CGFloat, at distance: CGFloat, along direction: CGPoint, home: CGPoint) -> CGFloat? {
        let x = other.center.x - home.x, y = other.center.y - home.y
        let along = x * direction.x + y * direction.y
        let under = along * along - (x * x + y * y - reach * reach)
        guard under > 0 else { return nil }
        let half = under.squareRoot()
        return distance > along - half + 0.0001 && distance < along + half - 0.0001 ? along + half : nil
    }
}

// MARK: - Finished groups

extension SwarmLayout {
    private static let doneRadius: CGFloat = 44
    private static let doneCell = CGSize(width: 120, height: 124)

    /// In rows under all the others, from the middle outwards.
    private mutating func placeDone(under live: [Circle], keeping: SwarmLayout?) {
        let edge = Self.edge(of: live)
        bounds = edge
        let done = shape.filter(\.isDone)
        guard !done.isEmpty else { return }
        // As wide as what is above, and an odd number, so that one is in the middle.
        doneColumns = keeping?.doneArea == nil ? min(max(Int(edge.width / Self.doneCell.width), 3), 31) | 1 : keeping?.doneColumns ?? 11
        for pool in done { if let slot = keeping?.doneSlots[pool.id] { doneSlots[pool.id] = slot } }
        var taken = Set(doneSlots.values), next = 0
        for pool in done where doneSlots[pool.id] == nil {
            while taken.contains(next) { next += 1 }
            doneSlots[pool.id] = next
            taken.insert(next)
        }
        var area = doneSlots.values.map(doneCell(at:)).reduce(CGRect.null) { $0.union($1) }
        let middle = keeping?.doneArea.map { $0.midX - area.midX } ?? edge.midX
        area = CGRect(x: area.minX + middle, y: 0, width: area.width, height: area.maxY + doneLabelRoom)
        let top = doneTop(area, live: live, edge: edge.maxY, before: keeping?.doneArea?.minY)
        for pool in done {
            guard let slot = doneSlots[pool.id] else { continue }
            let cell = doneCell(at: slot).offsetBy(dx: middle, dy: 0)
            let center = CGPoint(x: cell.midX, y: top + doneLabelRoom + cell.minY + Self.doneRadius)
            pools[pool.id] = Circle(center: center, radius: Self.doneRadius).rect
            doneScales[pool.id] = Self.doneRadius / radius(pool)
        }
        let placed = area.offsetBy(dx: 0, dy: top)
        doneArea = placed
        bounds = edge.union(placed)
    }

    /// Where it was, unless a group is there now or the others went far away.
    private func doneTop(_ area: CGRect, live: [Circle], edge: CGFloat, before: CGFloat?) -> CGFloat {
        let fresh = edge + Self.gap
        guard let before, before - fresh < 500 else { return fresh }
        let kept = area.offsetBy(dx: 0, dy: before)
        return live.contains { $0.rect.intersects(kept) } ? fresh : before
    }

    private func doneCell(at slot: Int) -> CGRect {
        let column = slot % doneColumns, side = (column + 1) / 2 * (column % 2 == 0 ? 1 : -1)
        return CGRect(x: (CGFloat(side) - 0.5) * Self.doneCell.width, y: CGFloat(slot / doneColumns) * Self.doneCell.height,
                      width: Self.doneCell.width, height: Self.doneCell.height)
    }
}
