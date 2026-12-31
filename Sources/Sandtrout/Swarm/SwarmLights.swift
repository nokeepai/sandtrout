import AppKit

// What passes over the swarm map: lights for real messages, their words, the name under the pointer,
// and the signs at the edge that point to questions out of sight.

/// Lights, bubbles and the hover name. Each plays once and takes its layers away.
@MainActor
final class SwarmLights {
    let layer = CALayer()
    private unowned let map: SwarmMapView
    private var hover: CALayer?
    private var hovered: SwarmPlace?
    /// Ids that flew, or were there before the map was: an old message never plays again.
    private var seen: Set<String>?
    private var lights = 0
    /// On their way now, by the flight's id.
    private var sparks: [String: (layer: CALayer, count: Int)] = [:]
    private var bubbles: [CALayer] = []

    private static let mostLights = 16, mostBubbles = 2
    private static let flightTime: CFTimeInterval = 1.2, readingTime: CFTimeInterval = 4

    init(map: SwarmMapView) { self.map = map }

    func fly(_ flights: [SwarmFlight]) {
        // Before the first layout there is nowhere to fly; what is there then is old news too.
        guard map.plan != nil, let known = seen else { seen = Set(flights.map(\.id)); return }
        // One more between the same two places: the light on its way gets a higher number.
        for flight in flights { if let spark = sparks[flight.id], spark.count != flight.count { dress(spark.layer, flight) } }
        let fresh = flights.filter { !known.contains($0.id) }
        seen = Set(flights.map(\.id))
        guard !fresh.isEmpty, map.window?.occlusionState.contains(.visible) == true, !map.isHiddenOrHasHiddenAncestor else { return }
        for flight in fresh { start(flight) }
    }

    /// Ends what is on its way: the places it flies between have moved.
    func clear() {
        hideName()
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        bubbles = []
    }

    private func start(_ flight: SwarmFlight) {
        guard let from = point(flight.from), let to = point(flight.to),
              map.visible.contains(from) || map.visible.contains(to) else { return }
        if Motion.reduced || lights >= Self.mostLights || from == to {
            flash(at: to, side: map.frame(of: anchor(flight.to))?.width ?? Space.xxl)
        } else {
            light(flight, along: Self.arc(from, to))
        }
        if !flight.text.isEmpty { say(flight.text, from: from, to: to) }
    }

    /// An agent without a mark of its own is found at its pool.
    private func anchor(_ place: SwarmPlace) -> SwarmPlace {
        guard case .agent(let id) = place, let agent = map.snapshot.agents[id], map.level(agent.poolID) == .far else { return place }
        return .pool(agent.poolID)
    }

    /// The owner has no mark: they write in the chat, past the map's right edge.
    private func point(_ place: SwarmPlace) -> CGPoint? {
        if place == .owner { return CGPoint(x: map.visible.maxX, y: map.visible.midY) }
        return map.plan?.point(of: anchor(place)).map(map.scaled)
    }

    static func arc(_ from: CGPoint, _ to: CGPoint) -> CGPath {
        let path = CGMutablePath(), x = to.x - from.x, y = to.y - from.y
        path.move(to: from)
        path.addQuadCurve(to: to, control: CGPoint(x: (from.x + to.x) / 2 - y * 0.18, y: (from.y + to.y) / 2 + x * 0.18))
        return path
    }

    // MARK: Lights

    private func light(_ flight: SwarmFlight, along path: CGPath) {
        let trail = CAShapeLayer(), spark = CALayer()
        trail.path = path
        trail.fillColor = nil
        trail.strokeColor = map.art.cg(Ink.muted)
        trail.lineWidth = 1.5
        trail.lineDashPattern = [2, 6]
        trail.lineCap = .round
        // Both are gone at rest, so nothing is left behind for a frame when the flight ends.
        (trail.opacity, spark.opacity) = (0, 0)
        dress(spark, flight)
        lights += 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            [trail, spark].forEach { $0.removeFromSuperlayer() }
            self?.lights -= 1
            self?.sparks[flight.id] = nil
        }
        [trail, spark].forEach(layer.addSublayer)
        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.calculationMode = .paced
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        move.duration = Self.flightTime
        spark.add(move, forKey: "fly")
        spark.add(Self.passing(Self.flightTime, fade: 0.1), forKey: "fade")
        trail.add(Self.passing(Self.flightTime + 0.6, fade: 0.3), forKey: "fade")
        CATransaction.commit()
    }

    /// A small warm light, or a disc with a number for many messages at once.
    private func dress(_ spark: CALayer, _ flight: SwarmFlight) {
        let count = flight.count
        sparks[flight.id] = (spark, count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        spark.sublayers?.forEach { $0.removeFromSuperlayer() }
        let side: CGFloat = count > 1 ? 22 : 9
        spark.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        spark.cornerRadius = side / 2
        spark.backgroundColor = map.art.cg(Ink.text)
        guard count > 1 else { return }
        let number = SwarmLayers.text(Typeface.controlNS, map.art)
        SwarmLayers.set(number, count > 99 ? "99" : String(count), map.art.cg(Ink.floor))
        number.frame = CGRect(x: 0, y: (side - SwarmLayers.line) / 2, width: side, height: SwarmLayers.line)
        spark.addSublayer(number)
    }

    /// Instead of a flight: a ring round where the message arrived, which fades.
    private func flash(at point: CGPoint, side: CGFloat) {
        let ring = CALayer()
        ring.bounds = CGRect(x: 0, y: 0, width: side + Space.m, height: side + Space.m)
        ring.position = point
        ring.cornerRadius = ring.bounds.width / 2
        ring.borderWidth = 2
        ring.borderColor = map.art.cg(Ink.text)
        ring.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        layer.addSublayer(ring)
        ring.add(Self.passing(1, fade: 0.2), forKey: "fade")
        CATransaction.commit()
    }

    /// In, stay, out. Once.
    private static func passing(_ duration: CFTimeInterval, fade: Double) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = [0, 1, 1, 0]
        animation.keyTimes = [0, NSNumber(value: fade), NSNumber(value: 1 - fade), 1]
        animation.duration = duration
        return animation
    }

    // MARK: Words

    /// Beside the message's way, where it covers no agent. No free place, no bubble: the light is enough.
    private func say(_ text: String, from: CGPoint, to: CGPoint) {
        guard bubbles.count < Self.mostBubbles else { return }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let bubble = plate(line), size = bubble.bounds.size
        guard let spot = freeSpot(size, from: from, to: to) else { return }
        bubble.position = spot
        bubble.opacity = 0
        bubbles.append(bubble)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            bubble.removeFromSuperlayer()
            self?.bubbles.removeAll { $0 === bubble }
        }
        layer.addSublayer(bubble)
        bubble.add(Self.passing(Self.readingTime, fade: 0.06), forKey: "fade")
        CATransaction.commit()
    }

    private func freeSpot(_ size: CGSize, from: CGPoint, to: CGPoint) -> CGPoint? {
        let view = map.visible.insetBy(dx: Space.s, dy: Space.s)
        let taken = map.agentNodes.values.map { $0.extent.offsetBy(dx: $0.root.position.x, dy: $0.root.position.y) }
            + bubbles.map(\.frame) + [map.frame(of: .naib)].compactMap { $0 }
        let rise = size.height / 2 + Space.l
        for share in [0.5, 0.35, 0.65, 0.2, 0.8] as [CGFloat] {
            let middle = CGPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share)
            for shift in [-rise, rise, -3 * rise, 3 * rise] {
                let frame = CGRect(x: middle.x - size.width / 2, y: middle.y + shift - size.height / 2, width: size.width, height: size.height)
                if view.contains(frame), !taken.contains(where: { $0.intersects(frame) }) { return CGPoint(x: frame.midX, y: frame.midY) }
            }
        }
        return nil
    }

    /// One line on solid paper.
    private func plate(_ text: String) -> CALayer {
        let ground = CALayer(), words = SwarmLayers.text(Typeface.controlNS, map.art)
        let width = min(SwarmLayers.width(String(text.prefix(80)), Typeface.controlNS) + Space.xs, 260)
        ground.bounds = CGRect(x: 0, y: 0, width: width + 2 * Space.m, height: SwarmLayers.line + 2 * Space.s)
        ground.cornerRadius = ground.bounds.height / 2
        ground.backgroundColor = map.art.cg(Ink.deep)
        ground.borderColor = map.art.cg(Ink.hairline)
        ground.borderWidth = Size.hairline
        SwarmLayers.set(words, text, map.art.cg(Ink.text))
        words.frame = CGRect(x: Space.m, y: Space.s, width: width, height: SwarmLayers.line)
        ground.addSublayer(words)
        return ground
    }

    // MARK: The name under the pointer

    func showName(_ text: String, over place: SwarmPlace) {
        guard hovered != place, let frame = map.frame(of: place) else { return }
        hideName()
        let name = plate(text), view = map.visible
        let half = name.bounds.width / 2 + Space.s
        name.position = CGPoint(x: min(max(frame.midX, view.minX + half), max(view.maxX - half, view.minX + half)),
                                y: max(frame.minY - name.bounds.height / 2 - Space.xs, view.minY + name.bounds.height / 2 + Space.xs))
        layer.addSublayer(name)
        (hover, hovered) = (name, place)
    }

    func hideName() {
        hover?.removeFromSuperlayer()
        (hover, hovered) = (nil, nil)
    }
}

/// Amber signs at the map's edge for questions out of sight: a click goes to the nearest of them.
@MainActor
final class SwarmPointers {
    let layer = CALayer()
    private unowned let map: SwarmMapView
    private var signs: [Sign] = []
    private var nodes: [SwarmSignNode] = []
    private var madeFor: SwarmArt?

    private static let side: CGFloat = 28

    private struct Sign {
        let place: SwarmPlace
        let center: CGPoint
        let angle: CGFloat
        var count = 1
        var distance: CGFloat
    }

    init(map: SwarmMapView) { self.map = map }

    func update() {
        let next = found()
        guard !next.isEmpty || !signs.isEmpty else { return }
        signs = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Its colours are those of one appearance.
        if madeFor !== map.art {
            nodes.forEach { $0.disc.removeFromSuperlayer() }
            (nodes, madeFor) = ([], map.art)
        }
        while nodes.count < signs.count {
            let node = SwarmSignNode(side: Self.side, art: map.art)
            layer.addSublayer(node.disc)
            nodes.append(node)
        }
        for (index, node) in nodes.enumerated() {
            node.disc.isHidden = index >= signs.count
            if index < signs.count { node.show(at: signs[index].center, angle: signs[index].angle, count: signs[index].count, art: map.art) }
        }
        CATransaction.commit()
    }

    func target(at point: CGPoint) -> SwarmPlace? {
        signs.first { hypot($0.center.x - point.x, $0.center.y - point.y) <= Self.side / 2 + Space.xs }?.place
    }

    /// One sign for all questions in about the same direction.
    private func found() -> [Sign] {
        guard let plan = map.plan, map.bounds.width > 4 * Self.side, map.bounds.height > 4 * Self.side else { return [] }
        let view = map.visible, middle = CGPoint(x: view.midX, y: view.midY)
        let reach = CGSize(width: view.width / 2 - Self.side, height: view.height / 2 - Self.side)
        var signs: [Sign] = []
        for id in map.asking {
            guard let point = plan.agents[id].map(map.scaled), !view.contains(point) else { continue }
            let x = point.x - middle.x, y = point.y - middle.y
            let shrink = min(reach.width / max(abs(x), 1), reach.height / max(abs(y), 1))
            var center = CGPoint(x: map.bounds.midX + x * shrink, y: map.bounds.midY + y * shrink)
            if map.controlsFrame.insetBy(dx: -Self.side / 2, dy: -Self.side / 2).contains(center) { center.y = map.controlsFrame.minY - Self.side }
            let distance = hypot(x, y)
            guard let index = signs.firstIndex(where: { hypot($0.center.x - center.x, $0.center.y - center.y) < Self.side * 1.5 }) else {
                signs.append(Sign(place: .agent(id), center: center, angle: atan2(y, x), distance: distance))
                continue
            }
            let count = signs[index].count + 1
            if distance < signs[index].distance { signs[index] = Sign(place: .agent(id), center: signs[index].center, angle: signs[index].angle, distance: distance) }
            signs[index].count = count
        }
        return signs
    }
}

/// One sign at the edge. Kept and moved, as panning asks for it at every step.
@MainActor
private final class SwarmSignNode {
    let disc = CALayer()
    private let tip = CAShapeLayer()
    private let words: CATextLayer

    init(side: CGFloat, art: SwarmArt) {
        words = SwarmLayers.text(Typeface.controlNS, art)
        disc.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        disc.cornerRadius = side / 2
        disc.backgroundColor = art.cg(Ink.accent)
        // The tip, on the side the question is.
        let arrow = CGMutablePath()
        arrow.move(to: CGPoint(x: side / 2 + 7, y: 0))
        arrow.addLine(to: CGPoint(x: side / 2 - 1, y: -6))
        arrow.addLine(to: CGPoint(x: side / 2 - 1, y: 6))
        arrow.closeSubpath()
        tip.path = arrow
        tip.fillColor = art.cg(Ink.accent)
        tip.position = CGPoint(x: side / 2, y: side / 2)
        words.frame = CGRect(x: 0, y: (side - SwarmLayers.line) / 2, width: side, height: SwarmLayers.line)
        [tip, words].forEach(disc.addSublayer)
    }

    func show(at center: CGPoint, angle: CGFloat, count: Int, art: SwarmArt) {
        disc.position = center
        tip.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        SwarmLayers.set(words, count > 1 ? String(count) : "?", art.cg(Ink.onAccent))
    }
}
