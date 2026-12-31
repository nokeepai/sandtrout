import Foundation

/// How wide the words under each agent of one pool may be, in points on screen, from where its
/// neighbours and the pool's edge really are: three agents in a big pool have room for names long
/// before a full ring has. Zero where a line doesn't fit.
struct SwarmRooms: Equatable {
    struct Room: Equatable {
        var name: CGFloat = 0
        var doing: CGFloat = 0
    }

    /// The height of one line, and the space between a mark and its name.
    static let line: CGFloat = 16, gap: CGFloat = 4
    /// Narrower than this, a name is only its first letters.
    private static let least: CGFloat = 52, most: CGFloat = 200
    /// Above this many agents, looking at every pair costs more than it finds.
    private static let mostCompared = 19

    private var rooms: [String: Room] = [:]
    /// In big pools, whose rings are full: just less than from one neighbour to the next.
    private let usual: Room

    init(_ pool: SwarmPool, in snapshot: SwarmSnapshot, _ plan: SwarmLayout, zoom: CGFloat) {
        let spacing = plan.spacing(pool.id) * zoom, wide = Self.fitting(spacing - 8)
        usual = Room(name: wide, doing: spacing >= 80 ? wide : 0)
        guard pool.agentIDs.count <= Self.mostCompared, let rect = plan.pools[pool.id] else { return }
        let spots = pool.agentIDs.compactMap { id in
            plan.agents[id].map {
                Spot(id: id, x: ($0.x - rect.midX) * zoom, y: ($0.y - rect.midY) * zoom,
                     mark: Self.side(spacing, isLead: snapshot.agents[id]?.isLead == true) / 2)
            }
        }
        for spot in spots { rooms[spot.id] = Self.room(spot, among: spots, radius: rect.width / 2 * zoom) }
    }

    subscript(_ id: String) -> Room { rooms[id] ?? usual }

    /// How big a mark with words is. The lead's is bigger.
    static func side(_ spacing: CGFloat, isLead: Bool) -> CGFloat {
        min(46, max(26, spacing * 0.38)) * (isLead ? 1.3 : 1)
    }

    private struct Spot {
        let id: String
        let x: CGFloat
        let y: CGFloat
        let mark: CGFloat
        /// The first line's top.
        var words: CGFloat { y + mark + SwarmRooms.gap }
    }

    private static func fitting(_ width: CGFloat) -> CGFloat { width >= least ? min(width, most) : 0 }

    private static func room(_ spot: Spot, among spots: [Spot], radius: CGFloat) -> Room {
        let name = width(spot, from: spot.words, among: spots, radius: radius)
        // No activity without a name over it.
        return Room(name: name, doing: name > 0 ? width(spot, from: spot.words + line, among: spots, radius: radius) : 0)
    }

    /// The widest a line centred under `spot` can be without touching a mark, a neighbour's words or the rim.
    private static func width(_ spot: Spot, from top: CGFloat, among spots: [Spot], radius: CGFloat) -> CGFloat {
        let bottom = top + line, low = max(abs(top), abs(bottom))
        guard low < radius else { return 0 }
        var half = min(most / 2, (radius * radius - low * low).squareRoot() - abs(spot.x) - gap)
        for other in spots where other.id != spot.id {
            let aside = abs(other.x - spot.x)
            if top < other.y + other.mark, bottom > other.y - other.mark { half = min(half, aside - other.mark - gap) }
            // Words side by side: each has half of what is between them.
            if top < other.words + 2 * line, bottom > other.words { half = min(half, aside / 2 - gap) }
        }
        return fitting(half * 2)
    }
}

extension SwarmLayout {
    /// From one agent to the next in this pool, in the map's points.
    func spacing(_ poolID: String) -> CGFloat {
        hypot(Self.agentBox.width, Self.agentBox.height) * (doneScales[poolID] ?? 1)
    }
}
