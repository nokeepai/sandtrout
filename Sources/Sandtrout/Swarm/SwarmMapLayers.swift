import AppKit
import SwiftUI

// What the swarm map is drawn with: one cached picture per kind of mark, and layers that are reused.
// A mark is a single layer, so a thousand agents cost a thousand quads and no drawing.

/// How much of a pool is shown, by the room it has on screen.
enum SwarmLevel: Int, Comparable {
    /// Its name, how many, and a ring split by state.
    case far
    /// Marks; the name on hover.
    case middle
    /// Mark, name and activity, each where it fits (`SwarmRooms`).
    case near

    static func < (a: SwarmLevel, b: SwarmLevel) -> Bool { a.rawValue < b.rawValue }

    /// `spacing`: the points on screen between two neighbours.
    init(spacing: CGFloat) { self = spacing >= Self.nearSpacing ? .near : spacing >= Self.middleSpacing ? .middle : .far }

    static let nearSpacing: CGFloat = 46
    private static let middleSpacing: CGFloat = 18
}

extension SwarmState {
    var ink: NSColor {
        switch self {
        case .asks: return Ink.attention
        case .working: return Ink.working
        case .done: return Ink.running
        case .resting: return Ink.faint
        case .failed: return Ink.failed
        }
    }

    /// Never colour alone: the word the map and VoiceOver use.
    var mapWord: String {
        switch self {
        case .asks: return "Needs you"
        case .working: return "Working"
        case .done: return "Done"
        case .resting: return "Resting"
        case .failed: return "Failed"
        }
    }
}

/// A pool's agents by state, and its one line of words.
struct SwarmTally: Equatable {
    private(set) var counts: [SwarmState: Int] = [:]
    private(set) var total = 0

    init(_ pool: SwarmPool, in snapshot: SwarmSnapshot) {
        for id in pool.agentIDs {
            guard let agent = snapshot.agents[id] else { continue }
            counts[agent.state, default: 0] += 1
            total += 1
        }
    }

    subscript(_ state: SwarmState) -> Int { counts[state] ?? 0 }

    func words(isPaused: Bool) -> String {
        if self[.asks] > 0 { return self[.asks] == 1 ? "1 question for you" : "\(self[.asks]) questions for you" }
        let agents = total == 1 ? "1 maker" : "\(total) makers"
        if isPaused { return "Paused, \(agents)" }
        if self[.failed] > 0 { return "\(agents), \(self[.failed]) failed" }
        if self[.working] > 0 { return "\(agents), \(self[.working]) working" }
        return self[.done] > 0 ? "\(agents), \(self[.done]) done" : agents
    }
}

// MARK: - Pictures

/// The marks as bitmaps, one for each kind, state and rank, for one appearance and screen scale.
@MainActor
final class SwarmArt {
    private struct Key: Hashable { let kind: SessionKind; let state: SwarmState; let isLead: Bool }

    let appearance: NSAppearance
    let scale: CGFloat
    private var marks: [Key: CGImage] = [:]
    private var colors: [ObjectIdentifier: (color: NSColor, resolved: CGColor)] = [:]
    private var widths: [String: CGFloat] = [:]
    private var smallWidths: [String: CGFloat] = [:]
    /// The side a mark is drawn at; layers scale it down.
    private static let side: CGFloat = 64
    static let rim = Ink.pair(night: 0xFFFFFF, day: 0x1A1714, 0.12, 0.12)

    static let halo: CGImage? = GlowHalo.picture.cgImage(forProposedRect: nil, context: nil, hints: nil)
    /// The whole halo picture against the shape it glows around.
    static let haloRatio = GlowHalo.picture.size.width / (GlowHalo.picture.size.width - 2 * GlowHalo.reach)
    static let naib: CGImage? = Bundle.main.url(forResource: "sandtrout", withExtension: "png", subdirectory: "Mark")
        .flatMap { NSImage(contentsOf: $0) }?.cgImage(forProposedRect: nil, context: nil, hints: nil)

    init(appearance: NSAppearance, scale: CGFloat) {
        self.appearance = appearance
        self.scale = scale
    }

    /// Resolved once: zooming asks for the same few colours for every agent. The colour is kept with
    /// it, so its address can't come to mean another one.
    func cg(_ color: NSColor) -> CGColor {
        if let known = colors[ObjectIdentifier(color)] { return known.resolved }
        let resolved = color.cg(appearance)
        colors[ObjectIdentifier(color)] = (color, resolved)
        return resolved
    }

    /// How wide a pool's name is, measured once.
    func width(ofName name: String) -> CGFloat {
        if let known = widths[name] { return known }
        if widths.count > 500 { widths = [:] }
        let width = SwarmLayers.width(name, Typeface.bodyNS)
        widths[name] = width
        return width
    }

    /// How wide an agent's name or activity is, measured once.
    func width(of words: String) -> CGFloat {
        if let known = smallWidths[words] { return known }
        if smallWidths.count > 3000 { smallWidths = [:] }
        let width = SwarmLayers.width(words, Typeface.controlNS)
        smallWidths[words] = width
        return width
    }

    func mark(_ agent: SwarmAgent) -> CGImage? {
        let key = Key(kind: agent.kind, state: agent.state, isLead: agent.isLead)
        if let known = marks[key] { return known }
        let drawn = bitmap(Self.side) { Self.draw(agent.kind, agent.state) }
        marks[key] = drawn
        return drawn
    }

    /// Clear glass without a colour of its own: one flat tone, a little lighter where somebody works.
    func glass(isWorking: Bool) -> CGColor { cg(isWorking ? Self.litGlass : Self.quietGlass) }

    private static let quietGlass = Ink.pair(night: 0xFFFFFF, day: 0xFFFFFF, 0.035, 0.45)
    private static let litGlass = Ink.pair(night: 0xFFFFFF, day: 0xFFFFFF, 0.065, 0.75)

    private func bitmap(_ side: CGFloat, _ draw: () -> Void) -> CGImage? {
        let pixels = Int(side * max(scale, 2))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: side, height: side)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        appearance.performAsCurrentDrawingAppearance(draw)
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    /// A solid disc, so no light shows through the mark, then its edge, logo and state sign.
    private static func draw(_ kind: SessionKind, _ state: SwarmState) {
        let disc = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: 2, dy: 2)
        let shape = NSBezierPath(ovalIn: disc)
        Ink.deep.setFill()
        shape.fill()
        drawEdge(of: disc, state)
        drawLogo(kind, in: disc.insetBy(dx: side * 0.27, dy: side * 0.27), opacity: state == .resting || state == .done ? 0.6 : 1)
        switch state {
        case .asks: drawSign("questionmark", Ink.accent)
        case .failed: drawSign("exclamationmark", Ink.failed)
        case .done: drawSign("checkmark", Ink.running)
        case .working, .resting: break
        }
    }

    private static func drawEdge(of disc: NSRect, _ state: SwarmState) {
        guard state == .working else {
            let line = NSBezierPath(ovalIn: disc.insetBy(dx: 1, dy: 1))
            line.lineWidth = state == .asks || state == .failed ? 2.5 : 1.5
            (state == .asks ? Ink.accent : state == .failed ? Ink.failed : Ink.hairline).setStroke()
            line.stroke()
            return
        }
        // The spectrum, cut to a ring: working only.
        let ring = NSBezierPath(ovalIn: disc)
        ring.append(NSBezierPath(ovalIn: disc.insetBy(dx: 1.6, dy: 1.6)))
        ring.windingRule = .evenOdd
        NSGradient(colors: Spectrum.all.map { NSColor($0) })?.draw(in: ring, angle: -45)
    }

    private static func drawLogo(_ kind: SessionKind, in box: NSRect, opacity: CGFloat) {
        let tint = NSColor(kind.tint)
        if let logo = AgentMarkImage.image(for: kind) { return draw(logo, tint: tint, in: box, opacity: opacity) }
        // The same order as `KindMark`: an agent without a logo is its letter, bare.
        guard let letter = kind.monogram else {
            guard let image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil) else { return }
            return draw(image, tint: tint, in: box, opacity: opacity)
        }
        let words = NSAttributedString(string: letter, attributes: [.font: NSFont.systemFont(ofSize: box.height, weight: .bold),
                                                                    .foregroundColor: tint.withAlphaComponent(opacity)])
        let size = words.size()
        words.draw(at: NSPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2))
    }

    private static func drawSign(_ symbol: String, _ fill: NSColor) {
        let badge = NSRect(x: side - 21, y: 0, width: 20, height: 20)
        Ink.deep.setFill()
        NSBezierPath(ovalIn: badge).fill()
        fill.setFill()
        NSBezierPath(ovalIn: badge.insetBy(dx: 1.5, dy: 1.5)).fill()
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return }
        draw(image, tint: Ink.floor, in: badge.insetBy(dx: 5.5, dy: 5.5), opacity: 1)
    }

    /// `image` as a template: fitted to `box` and tinted.
    private static func draw(_ image: NSImage, tint: NSColor, in box: NSRect, opacity: CGFloat) {
        let ratio = min(box.width / max(image.size.width, 1), box.height / max(image.size.height, 1))
        let size = NSSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let tinted = NSImage(size: size, flipped: false) { bounds in
            image.draw(in: bounds)
            tint.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height),
                    from: .zero, operation: .sourceOver, fraction: opacity)
    }
}

// MARK: - Layers

@MainActor
enum SwarmLayers {
    static let line: CGFloat = 16

    static func text(_ font: NSFont, _ art: SwarmArt) -> CATextLayer {
        let layer = CATextLayer()
        layer.font = font
        layer.fontSize = font.pointSize
        layer.alignmentMode = .center
        layer.truncationMode = .end
        layer.contentsScale = art.scale
        return layer
    }

    /// Sets only what differs: a text layer draws itself again at every assignment.
    static func set(_ layer: CATextLayer, _ string: String, _ color: CGColor) {
        if layer.string as? String != string { layer.string = string }
        if layer.foregroundColor != color { layer.foregroundColor = color }
    }

    /// A text layer draws itself again when its size changes. In steps, most of a zoom only moves it.
    static func steady(_ width: CGFloat) -> CGFloat { (width / 16).rounded(.down) * 16 }

    /// Words that fit get what they need, and nothing is cut for the steps' sake.
    static func fitted(_ words: String, in room: CGFloat, _ art: SwarmArt) -> CGFloat {
        let need = art.width(of: words)
        return need <= room ? need : steady(room)
    }

    static func width(_ string: String, _ font: NSFont) -> CGFloat {
        ceil((string as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// One agent: its mark, the light of work under it and, near, its name and activity.
@MainActor
final class SwarmAgentNode {
    let root = CALayer()
    private let mark = CALayer()
    private var halo: CALayer?
    private var name: CATextLayer?
    private var doing: CATextLayer?
    private(set) var side: CGFloat = 0
    /// What it covers around its own point, words included: nothing is put over it.
    private(set) var extent = CGRect.zero
    private var shown: Look?

    private struct Look: Equatable {
        let agent: SwarmAgent
        let level: SwarmLevel
        let side: CGFloat
        let glows: Bool
        /// How wide its words are drawn.
        let words: SwarmRooms.Room
    }

    /// Whether everything it says is on screen, so that hovering adds nothing.
    var saysAll: Bool { doing != nil }
    /// The room its words have now.
    private(set) var room = SwarmRooms.Room()

    init() {
        mark.contentsGravity = .resizeAspect
        mark.minificationFilter = .trilinear
        root.addSublayer(mark)
    }

    /// `glows`: whether a working agent has light around it. With many at work, their rings say it.
    func show(_ agent: SwarmAgent, level: SwarmLevel, spacing: CGFloat, room: SwarmRooms.Room, glows: Bool, art: SwarmArt) {
        side = level == .near ? SwarmRooms.side(spacing, isLead: agent.isLead) : min(26, spacing * 0.7) * (agent.isLead ? 1.3 : 1)
        self.room = room
        let title = Self.title(agent, in: room.name, art), says = Self.activity(agent)
        let words = SwarmRooms.Room(name: SwarmLayers.fitted(title, in: room.name, art), doing: SwarmLayers.fitted(says, in: room.doing, art))
        let look = Look(agent: agent, level: level, side: side, glows: glows, words: words)
        guard look != shown else { return }
        if shown?.agent != agent { mark.contents = art.mark(agent) }
        shown = look
        mark.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        extent = mark.bounds.offsetBy(dx: -side / 2, dy: -side / 2)
        showHalo(glows && agent.state == .working && side >= 20)
        showName(title, width: words.name, art: art)
        showDoing(says, agent.state, width: words.doing, art: art)
    }

    /// The lead is the large one in the middle, so its name goes before the word.
    private static func title(_ agent: SwarmAgent, in room: CGFloat, _ art: SwarmArt) -> String {
        let full = agent.label + " · Lead"
        return agent.isLead && art.width(of: full) <= room ? full : agent.label
    }

    private static func activity(_ agent: SwarmAgent) -> String {
        agent.state == .working && !agent.doing.isEmpty ? agent.doing : agent.state.mapWord
    }

    private func showHalo(_ on: Bool) {
        guard on else { halo?.removeFromSuperlayer(); halo = nil; return }
        let light = halo ?? CALayer()
        light.contents = SwarmArt.halo
        light.opacity = 0.75
        light.bounds = CGRect(x: 0, y: 0, width: side * SwarmArt.haloRatio, height: side * SwarmArt.haloRatio)
        if halo == nil { root.insertSublayer(light, at: 0) }
        halo = light
    }

    private func showName(_ words: String, width: CGFloat, art: SwarmArt) {
        guard width > 0 else { name?.removeFromSuperlayer(); name = nil; return }
        let layer = name ?? SwarmLayers.text(Typeface.controlNS, art)
        if name == nil { root.addSublayer(layer); name = layer }
        SwarmLayers.set(layer, words, art.cg(Ink.text))
        layer.frame = CGRect(x: -width / 2, y: side / 2 + SwarmRooms.gap, width: width, height: SwarmRooms.line)
        extent = extent.union(layer.frame)
    }

    private func showDoing(_ words: String, _ state: SwarmState, width: CGFloat, art: SwarmArt) {
        guard width > 0 else { doing?.removeFromSuperlayer(); doing = nil; return }
        let layer = doing ?? SwarmLayers.text(Typeface.controlNS, art)
        if doing == nil { root.addSublayer(layer); doing = layer }
        SwarmLayers.set(layer, words, art.cg(state == .working || state == .resting ? Ink.muted : state.ink))
        layer.frame = CGRect(x: -width / 2, y: side / 2 + SwarmRooms.gap + SwarmRooms.line, width: width, height: SwarmRooms.line)
        extent = extent.union(layer.frame)
    }

    /// Once, when the server first reports it.
    func appear(after delay: CFTimeInterval) {
        let grow = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity")
        grow.fromValue = 0.85
        fade.fromValue = 0
        for animation in [grow, fade] {
            animation.duration = Motion.standard
            animation.beginTime = CACurrentMediaTime() + delay
            animation.fillMode = .backwards
            animation.timingFunction = Motion.curve
        }
        root.add(grow, forKey: "grow")
        root.add(fade, forKey: "fade")
    }
}

/// One pool: a disc of glass, its words, the lines from the lead and, far away, a ring split by state.
@MainActor
final class SwarmPoolNode {
    let root = CALayer()
    private let disc = CALayer()
    private let links = CAShapeLayer()
    private var ring: [CAShapeLayer] = []
    private let name: CATextLayer
    private let detail: CATextLayer
    /// From here on a far pool has room for its name and how many.
    private static let roomy: CGFloat = 84

    init(art: SwarmArt) {
        name = SwarmLayers.text(Typeface.bodyNS, art)
        detail = SwarmLayers.text(Typeface.controlNS, art)
        links.fillColor = nil
        links.lineWidth = Size.hairline
        [disc, links, name, detail].forEach(root.addSublayer)
    }

    /// How one pool is drawn now.
    struct Look {
        let level: SwarmLevel
        /// Its width on screen.
        let side: CGFloat
        /// Finished ones are small, with their name under them.
        let isFinished: Bool
        /// Free above its highest agent, under the rim.
        let headroom: CGFloat
        /// From the lead to the members around it, in the pool's own space.
        let spokes: CGPath?
    }

    func show(_ pool: SwarmPool, _ tally: SwarmTally, _ look: Look, art: SwarmArt) {
        let asks = tally[.asks] > 0, side = look.side
        disc.frame = CGRect(x: 0, y: 0, width: side, height: side)
        disc.cornerRadius = side / 2
        disc.backgroundColor = art.glass(isWorking: tally[.working] > 0)
        // One amber thing for one need: the agent that asks, or the words. A pool too small for both has the rim.
        let marks = asks && look.level == .far && side < Self.roomy
        disc.borderColor = art.cg(marks ? Ink.accent : SwarmArt.rim)
        disc.borderWidth = marks ? 1.5 : Size.hairline
        disc.opacity = pool.isPaused ? 0.6 : 1
        links.path = look.spokes
        links.strokeColor = art.cg(Ink.hairline)
        links.isHidden = look.level == .far
        showRing(look.level == .far ? tally : nil, side: side, art: art)
        let color = art.cg(Ink.text)
        SwarmLayers.set(detail, tally.words(isPaused: pool.isPaused), art.cg(asks && look.level != .near ? Ink.attention : Ink.muted))
        if look.isFinished {
            placeUnder(pool, tally, look, color)
        } else if look.level == .far {
            placeInside(pool, tally, side: side, color, art: art)
        } else {
            placeOnTop(pool, look, color)
        }
    }

    /// Inside, under the rim, in the free space above the agents. A pool that has none (one drawn
    /// smaller than planned) has its name just above the rim.
    private func placeOnTop(_ pool: SwarmPool, _ look: Look, _ color: CGColor) {
        let line = SwarmLayers.line + 2, side = look.side
        SwarmLayers.set(name, pool.name, color)
        let isInside = look.headroom >= line + Space.xs, hasTwo = look.headroom >= 2 * line + Space.s
        (name.isHidden, detail.isHidden) = (false, !hasTwo)
        let top = isInside ? min(Space.m, (look.headroom - (hasTwo ? 2 * line : line)) / 2) : -line
        // As wide as the circle is there.
        let radius = side / 2, up = radius - top - line / 2
        let chord = isInside ? 2 * max(0, radius * radius - up * up).squareRoot() - 2 * Space.xs : side
        name.frame = Self.centred(max(SwarmLayers.steady(chord), 48), in: side, y: top, height: line)
        let under = radius - top - 1.5 * line
        detail.frame = Self.centred(max(SwarmLayers.steady(2 * max(0, radius * radius - under * under).squareRoot() - 2 * Space.xs), 48),
                                    in: side, y: top + SwarmLayers.line, height: line)
    }

    private static func centred(_ width: CGFloat, in side: CGFloat, y: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: (side - width) / 2, y: y, width: width, height: height)
    }

    /// Far, the words are in the middle of the ring. Too small for its name, a pool still says how many.
    private func placeInside(_ pool: SwarmPool, _ tally: SwarmTally, side: CGFloat, _ color: CGColor, art: SwarmArt) {
        let isRoomy = side >= Self.roomy, asks = tally[.asks] > 0
        (name.isHidden, detail.isHidden) = (side < 30, !isRoomy)
        SwarmLayers.set(name, isRoomy ? pool.name : String(tally.total), color)
        SwarmLayers.set(detail, asks ? "\(tally[.asks]) asking" : "\(tally.total) makers", art.cg(asks ? Ink.attention : Ink.muted))
        let height = SwarmLayers.line + 2, top = side / 2 - (isRoomy ? SwarmLayers.line : height / 2)
        // A number is short, but wider than a tiny pool.
        let width = isRoomy ? SwarmLayers.steady(side * 0.8) : 40
        name.frame = CGRect(x: (side - width) / 2, y: top, width: width, height: height)
        detail.frame = name.frame.offsetBy(dx: 0, dy: SwarmLayers.line)
    }

    private func placeUnder(_ pool: SwarmPool, _ tally: SwarmTally, _ look: Look, _ color: CGColor) {
        detail.isHidden = true
        name.isHidden = look.side < 56
        SwarmLayers.set(name, pool.name, color)
        // As wide as its place in the row of finished ones.
        let width = SwarmLayers.steady(look.side * 1.3)
        name.frame = CGRect(x: (look.side - width) / 2, y: look.side + Space.xs, width: width, height: SwarmLayers.line + 2)
    }

    private func showRing(_ tally: SwarmTally?, side: CGFloat, art: SwarmArt) {
        guard let tally, tally.total > 0 else {
            ring.forEach { $0.removeFromSuperlayer() }
            ring = []
            return
        }
        if ring.isEmpty {
            ring = SwarmState.allCases.map { _ in CAShapeLayer() }
            ring.forEach { $0.fillColor = nil; root.addSublayer($0) }
        }
        let width = min(5, max(2, side * 0.06)), radius = side / 2 - width
        let circle = CGMutablePath()
        circle.addArc(center: CGPoint(x: side / 2, y: side / 2), radius: max(radius, 1), startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: false)
        var start: CGFloat = 0
        for (layer, state) in zip(ring, SwarmState.allCases) {
            let share = CGFloat(tally[state]) / CGFloat(tally.total)
            layer.isHidden = share == 0
            layer.path = circle
            layer.lineWidth = width
            layer.strokeColor = art.cg(state.ink)
            layer.strokeStart = start
            layer.strokeEnd = start + share
            start += share
        }
    }
}
