import AppKit
import SwiftUI

/// The live map of all groups and agents, with Naib in the middle.
///
/// A click sets `focus` and a double-click calls `open`. When `focus` changes from outside, the view
/// goes there. Nothing here runs while nothing happens: every animation plays once, in Core Animation.
struct SwarmMap: NSViewRepresentable {
    let snapshot: SwarmSnapshot
    let flights: [SwarmFlight]
    @Binding var focus: SwarmPlace?
    let open: (SwarmPlace) -> Void
    /// An agent was dropped on a group: the agent's id and the pool's. Without it, agents can't be dragged.
    var onDrop: ((String, String) -> Void)? = nil
    /// What the page puts over the map's edges, in points: the swarm is fitted into the rest.
    var insets = SwarmInsets()

    func makeNSView(context: Context) -> SwarmMapView { SwarmMapView() }

    func updateNSView(_ view: SwarmMapView, context: Context) {
        let binding = $focus
        view.onFocus = { binding.wrappedValue = $0 }
        view.onOpen = open
        view.onDrop = onDrop
        view.insets = insets
        view.show(snapshot, flights: flights, focus: focus)
    }
}

@MainActor
final class SwarmMapView: NSView {
    var onFocus: (SwarmPlace?) -> Void = { _ in }
    var onOpen: (SwarmPlace) -> Void = { _ in }
    var onDrop: ((String, String) -> Void)?
    var insets = SwarmInsets() { didSet { if insets != oldValue { needsLayout = true } } }

    private(set) var snapshot = SwarmSnapshot.empty
    private(set) var plan: SwarmLayout?
    private(set) var focus: SwarmPlace?
    private var tallies: [String: SwarmTally] = [:]
    /// Agents with a question, renewed with the snapshot, as panning asks for them at every step. In
    /// a fixed order, so a sign at the edge doesn't jump between two neighbours.
    private(set) var asking: [String] = []

    /// On screen, a point of the plan is at `point * zoom + offset`. Panning moves only `content`.
    private(set) var zoom: CGFloat = 1
    private(set) var offset = CGPoint.zero
    /// Until the user moves the view, it keeps showing everything.
    private var isFitted = true
    /// What `content` has layers for: the view and half of it more on each side.
    private var drawn = CGRect.null
    /// During a zoom only the view and what reaches into it are filled; the rest follows when the fingers lift, or with the next pan.
    private var isZooming = false
    /// More marks than this move at once: gliding would start thousands of animations.
    private static let mostGliding = 200

    let content = CALayer()
    private let poolLayer = CALayer()
    private let agentLayer = CALayer()
    /// A disc of glass with the face on it.
    private let naib = CALayer()
    private let naibFace = CALayer()
    /// Quiet lines from Naib to the groups. Lights run beside them only with a real message.
    private let threads = CAShapeLayer()
    /// The pool under the pointer, or that of the agent under it.
    private var pointed: String?
    private let focusRing = CALayer()
    private var doneTitle: CATextLayer?
    private var naibName: CATextLayer?
    private var poolNodes: [String: SwarmPoolNode] = [:]
    private(set) var agentNodes: [String: SwarmAgentNode] = [:]
    private var spareAgents: [SwarmAgentNode] = []

    private(set) lazy var art = SwarmArt(appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
    private(set) lazy var air = SwarmLights(map: self)
    private lazy var pointers = SwarmPointers(map: self)
    private var controls: NSView?
    private var pressed: CGPoint?
    private var hasDragged = false
    /// The agent the pointer went down on, its picture under the pointer, and the group it would join.
    private var carried: (id: String, picture: CALayer?, target: String?)?
    private var elements: [SwarmPlace: SwarmMapElement] = [:]

    static let naibSide: CGFloat = 88
    /// With more agents than this at work, light around each would be a haze.
    private static let mostGlowing = 3
    private var working = 0
    /// With more groups than this, all the lines at once would be a web.
    private static let mostThreads = 12
    /// Nothing else is drawn where the buttons are.
    var controlsFrame: CGRect { controls?.frame ?? .null }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        content.anchorPoint = .zero
        naibFace.contents = SwarmArt.naib
        naibFace.contentsGravity = .resizeAspect
        naib.addSublayer(naibFace)
        threads.fillColor = nil
        threads.lineWidth = Size.hairline
        threads.lineDashPattern = [2, 5]
        threads.lineCap = .round
        naib.bounds = CGRect(x: 0, y: 0, width: Self.naibSide, height: Self.naibSide)
        focusRing.borderWidth = 2
        [threads, poolLayer, naib, agentLayer, focusRing].forEach(content.addSublayer)
        layer?.addSublayer(content)
        content.addSublayer(air.layer)
        layer?.addSublayer(pointers.layer)
        addControls()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Map of all rings and makers")
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private func addControls() {
        let buttons = NSHostingView(rootView: SwarmMapControls(
            fit: { [weak self] in self?.fit(animated: true) },
            closer: { [weak self] in self?.step(1.5) },
            further: { [weak self] in self?.step(1 / 1.5) }))
        buttons.translatesAutoresizingMaskIntoConstraints = false
        addSubview(buttons)
        buttons.wantsLayer = true
        buttons.layer?.zPosition = 100
        NSLayoutConstraint.activate([buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Space.m),
                                     buttons.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Space.m)])
        controls = buttons
    }

    // MARK: What it shows

    func show(_ next: SwarmSnapshot, flights: [SwarmFlight], focus place: SwarmPlace?) {
        if next != snapshot { update(next) }
        // After the update, so that a light finds the agent it goes to.
        air.fly(flights)
        guard place != focus else { return }
        focus = place
        if let place, plan != nil { go(to: place) } else { placeFocusRing() }
    }

    private func update(_ next: SwarmSnapshot) {
        let before = snapshot
        snapshot = next
        asking = next.agents.values.filter { $0.state == .asks }.map(\.id).sorted()
        guard let old = plan else {
            needsLayout = true
            return
        }
        let made = SwarmLayout.make(next, keeping: old, in: bounds.size, insets: covered)
        guard made != old else { return refresh(from: before) }
        plan = made
        countAll()
        if isFitted { aimAtAll() }
        arrange(animated: true)
        let born = next.pools.flatMap(\.agentIDs).filter { before.agents[$0] == nil }
        // One after the other, but a big group doesn't take minutes.
        for (index, id) in born.enumerated() where !Motion.reduced {
            agentNodes[id]?.appear(after: min(Double(index) * 0.08, 1.6))
        }
        trimElements()
    }

    /// Same places: only the agents that changed, and their pools' words.
    private func refresh(from before: SwarmSnapshot) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let glowed = working <= Self.mostGlowing
        countWorking()
        let isRelit = glowed != (working <= Self.mostGlowing)
        var changed = Set<String>()
        for (id, agent) in snapshot.agents {
            let isNew = before.agents[id] != agent
            if isNew { changed.insert(agent.poolID) }
            if isNew || isRelit, let node = agentNodes[id] { draw(agent, on: node, room: node.room) }
        }
        let known = Dictionary(before.pools.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for pool in snapshot.pools where changed.contains(pool.id) || known[pool.id] != pool {
            tallies[pool.id] = SwarmTally(pool, in: snapshot)
            if let node = poolNodes[pool.id] { draw(pool, on: node) }
        }
        CATransaction.commit()
        pointers.update()
    }

    private func countWorking() { working = snapshot.agents.values.lazy.filter { $0.state == .working }.count }

    private func countAll() {
        countWorking()
        tallies = Dictionary(snapshot.pools.map { ($0.id, SwarmTally($0, in: snapshot)) }, uniquingKeysWith: { first, _ in first })
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let isFirst = plan == nil
        // The same plan comes back unless the window's shape is quite another one.
        plan = SwarmLayout.make(snapshot, keeping: plan, in: bounds.size, insets: covered)
        if isFirst { countAll() }
        if isFitted { aimAtAll() }
        if isFirst, let focus { aim(at: focus) }
        arrange(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        redraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    /// New colours or a new screen: every picture and word is drawn again.
    private func redraw() {
        let scale = window?.backingScaleFactor ?? 2
        guard art.scale != scale || art.appearance.name != effectiveAppearance.name else { return }
        art = SwarmArt(appearance: effectiveAppearance, scale: scale)
        (poolLayer.sublayers ?? []).forEach { $0.removeFromSuperlayer() }
        (agentLayer.sublayers ?? []).forEach { $0.removeFromSuperlayer() }
        [doneTitle, naibName].forEach { $0?.removeFromSuperlayer() }
        (doneTitle, naibName, poolNodes, agentNodes, spareAgents) = (nil, nil, [:], [:], [])
        air.clear()
        needsLayout = true
    }
}

// MARK: - Placing layers

extension SwarmMapView {
    func scaled(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x * zoom, y: point.y * zoom) }

    private func scaled(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * zoom, y: rect.minY * zoom, width: rect.width * zoom, height: rect.height * zoom)
    }

    /// What the window shows, in `content`'s space.
    var visible: CGRect { CGRect(x: -offset.x, y: -offset.y, width: bounds.width, height: bounds.height) }

    /// Agents are found by the middle of their mark. One just outside still shows its name and half its mark.
    private var inReach: CGRect {
        let reach = max(72, hypot(SwarmLayout.agentBox.width, SwarmLayout.agentBox.height) * zoom / 2)
        return visible.insetBy(dx: -reach, dy: -reach)
    }

    /// Between two neighbours in this pool, on screen.
    private func spacing(_ poolID: String) -> CGFloat { (plan?.spacing(poolID) ?? 0) * zoom }

    func level(_ poolID: String) -> SwarmLevel { SwarmLevel(spacing: spacing(poolID)) }

    /// Puts every layer near the view in its place and lets go of the others.
    private func arrange(animated: Bool) {
        guard let plan else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated || Motion.reduced || agentNodes.count > Self.mostGliding)
        CATransaction.setAnimationDuration(Motion.standard)
        CATransaction.setAnimationTimingFunction(Motion.curve)
        content.position = offset
        // Never less than `inReach`, or a small window would be drawn anew at every pan step.
        drawn = isZooming ? inReach : inReach.insetBy(dx: -bounds.width / 2, dy: -bounds.height / 2)
        var pools = Set<String>(), agents = Set<String>()
        for pool in snapshot.pools {
            guard let rect = plan.pools[pool.id].map(scaled), rect.intersects(drawn) else { continue }
            pools.insert(pool.id)
            draw(pool, on: poolNode(pool.id, at: rect.origin))
            let level = level(pool.id)
            guard level != .far else { continue }
            let rooms = level == .near ? SwarmRooms(pool, in: snapshot, plan, zoom: zoom) : nil
            for id in pool.agentIDs {
                guard let agent = snapshot.agents[id], let point = plan.agents[id].map(scaled), drawn.contains(point) else { continue }
                agents.insert(id)
                draw(agent, on: agentNode(id, at: point), room: rooms?[id] ?? .init())
            }
        }
        retire(except: pools, agents)
        placeNaib(plan)
        placeDoneTitle(plan)
        CATransaction.commit()
        placeFocusRing()
        pointers.update()
    }

    private func poolNode(_ id: String, at origin: CGPoint) -> SwarmPoolNode {
        if let node = poolNodes[id] { node.root.position = origin; return node }
        let node = SwarmPoolNode(art: art)
        still { node.root.position = origin }
        poolLayer.addSublayer(node.root)
        poolNodes[id] = node
        return node
    }

    private func agentNode(_ id: String, at point: CGPoint) -> SwarmAgentNode {
        if let node = agentNodes[id] { node.root.position = point; return node }
        let node = spareAgents.popLast() ?? SwarmAgentNode()
        // A layer used again must not glide over from where its last agent was.
        still { node.root.position = point }
        agentLayer.addSublayer(node.root)
        agentNodes[id] = node
        return node
    }

    private func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private func retire(except pools: Set<String>, _ agents: Set<String>) {
        for (id, node) in poolNodes where !pools.contains(id) {
            node.root.removeFromSuperlayer()
            poolNodes[id] = nil
        }
        for (id, node) in agentNodes where !agents.contains(id) {
            node.root.removeFromSuperlayer()
            node.root.removeAllAnimations()
            agentNodes[id] = nil
            if spareAgents.count < 300 { spareAgents.append(node) }
        }
    }

    private func draw(_ agent: SwarmAgent, on node: SwarmAgentNode, room: SwarmRooms.Room) {
        node.show(agent, level: level(agent.poolID), spacing: spacing(agent.poolID), room: room, glows: working <= Self.mostGlowing, art: art)
    }

    private func draw(_ pool: SwarmPool, on node: SwarmPoolNode) {
        guard let plan, let rect = plan.pools[pool.id], let tally = tallies[pool.id] else { return }
        let level = level(pool.id)
        node.show(pool, tally, .init(level: level, side: rect.width * zoom, isFinished: plan.doneScales[pool.id] != nil,
                                     headroom: headroom(pool, rect, plan),
                                     spokes: level == .far ? nil : spokes(pool, rect, plan)), art: art)
    }

    private func headroom(_ pool: SwarmPool, _ rect: CGRect, _ plan: SwarmLayout) -> CGFloat {
        let highest = pool.agentIDs.compactMap { plan.agents[$0]?.y }.min() ?? rect.maxY
        let spacing = spacing(pool.id)
        let side = level(pool.id) == .near ? SwarmRooms.side(spacing, isLead: pool.agentIDs.count == 1) : min(26, spacing * 0.7)
        return (highest - rect.minY) * zoom - side / 2
    }

    /// The lead is in the middle; lines go to the ring around it only, so a big pool isn't a star.
    private func spokes(_ pool: SwarmPool, _ rect: CGRect, _ plan: SwarmLayout) -> CGPath? {
        guard let lead = pool.agentIDs.first(where: { snapshot.agents[$0]?.isLead == true }), let middle = plan.agents[lead] else { return nil }
        let reach = plan.spacing(pool.id) * 1.05
        let path = CGMutablePath()
        for id in pool.agentIDs where id != lead {
            guard let point = plan.agents[id], hypot(point.x - middle.x, point.y - middle.y) <= reach else { continue }
            path.move(to: scaled(CGPoint(x: middle.x - rect.minX, y: middle.y - rect.minY)))
            path.addLine(to: scaled(CGPoint(x: point.x - rect.minX, y: point.y - rect.minY)))
        }
        return path
    }

    /// Naib keeps a size you can hit, and shrinks only when the whole swarm is far away.
    private func placeNaib(_ plan: SwarmLayout) {
        let point = scaled(plan.naib), size = min(1, max(0.4, zoom * 1.4)), side = Self.naibSide * size
        naib.position = point
        naib.bounds.size = CGSize(width: side, height: side)
        naib.backgroundColor = art.glass(isWorking: false)
        naib.cornerRadius = side / 2
        naib.borderWidth = Size.hairline
        naib.borderColor = art.cg(SwarmArt.rim)
        naibFace.frame = naib.bounds.insetBy(dx: side * 0.19, dy: side * 0.19)
        let name = naibName ?? SwarmLayers.text(Typeface.bodyNS, art)
        if naibName == nil { content.insertSublayer(name, above: naib); naibName = name }
        SwarmLayers.set(name, "Naib", art.cg(Ink.text))
        name.isHidden = size < 0.6
        name.frame = CGRect(x: point.x - 40, y: point.y + naib.bounds.height / 2, width: 80, height: SwarmLayers.line + 2)
    }

    private func placeThreads() {
        guard let plan, let hub = frame(of: .naib) else { return }
        let groups = snapshot.pools.filter { $0.isGroup && plan.doneScales[$0.id] == nil }
        let shown = groups.count <= Self.mostThreads ? groups : groups.filter { $0.id == pointed || $0.id == focusedPool }
        let path = CGMutablePath(), from = CGPoint(x: hub.midX, y: hub.midY)
        for group in shown {
            guard let rect = frame(of: .pool(group.id)) else { continue }
            let x = rect.midX - from.x, y = rect.midY - from.y, length = hypot(x, y)
            // From rim to rim.
            guard length > (hub.width + rect.width) / 2 else { continue }
            let start = hub.width / 2 / length, end = 1 - rect.width / 2 / length
            path.addPath(SwarmLights.arc(CGPoint(x: from.x + x * start, y: from.y + y * start), CGPoint(x: from.x + x * end, y: from.y + y * end)))
        }
        threads.path = path
        threads.strokeColor = art.cg(Ink.faint)
    }

    private var focusedPool: String? {
        switch focus {
        case .pool(let id): return id
        case .agent(let id): return snapshot.agents[id]?.poolID
        case .naib, .owner, nil: return nil
        }
    }

    private func point(at pool: String?) {
        guard pool != pointed else { return }
        pointed = pool
        still { placeThreads() }
    }

    private func placeDoneTitle(_ plan: SwarmLayout) {
        guard let area = plan.doneArea.map(scaled) else { doneTitle?.isHidden = true; return }
        let title = doneTitle ?? SwarmLayers.text(Typeface.bodyNS, art)
        if doneTitle == nil { poolLayer.addSublayer(title); doneTitle = title }
        title.isHidden = false
        SwarmLayers.set(title, "\(plan.doneScales.count) done", art.cg(Ink.running))
        title.frame = CGRect(x: area.midX - 60, y: area.minY, width: 120, height: SwarmLayers.line + 2)
    }

    private func placeFocusRing() {
        still {
            focusRing.isHidden = true
            // While an agent is dragged, the ring shows the group it would join.
            guard let place = carried?.target.map(SwarmPlace.pool) ?? focus, let rect = frame(of: place) else { return }
            let ring = rect.insetBy(dx: -Space.xs, dy: -Space.xs)
            focusRing.isHidden = false
            focusRing.frame = ring
            focusRing.cornerRadius = ring.width / 2
            focusRing.borderColor = art.cg(Ink.focus)
        }
        still { placeThreads() }
    }

    /// Where a place is drawn, in `content`'s space. An agent in a far pool has no mark of its own.
    func frame(of place: SwarmPlace) -> CGRect? {
        guard let plan else { return nil }
        switch place {
        case .owner: return nil
        case .pool(let id): return plan.pools[id].map(scaled)
        case .naib: return Self.box(around: scaled(plan.naib), side: naib.bounds.width)
        case .agent(let id):
            guard let point = plan.agents[id].map(scaled) else { return nil }
            return Self.box(around: point, side: agentNodes[id]?.side ?? Space.s)
        }
    }

    private static func box(around point: CGPoint, side: CGFloat) -> CGRect {
        CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
    }
}

// MARK: - Moving the view

extension SwarmMapView {
    /// What isn't free: the page's own things, the zoom buttons at the bottom, and a little air.
    private var covered: SwarmInsets {
        let buttons = Size.button + 2 * Space.xs + 2 * Space.m
        return SwarmInsets(top: max(insets.top, Space.m), left: max(insets.left, Space.m),
                           bottom: max(insets.bottom, buttons), right: max(insets.right, Space.m))
    }

    /// The part of the view that nothing covers.
    private var free: CGRect {
        let covered = covered
        return CGRect(x: covered.left, y: covered.top, width: max(bounds.width - covered.left - covered.right, 80),
                      height: max(bounds.height - covered.top - covered.bottom, 80))
    }

    private var fitZoom: CGFloat { max(plan?.fit(in: bounds.size, insets: covered).zoom ?? 1, 0.01) }

    private func clamped(_ value: CGFloat) -> CGFloat { min(max(value, fitZoom * 0.7), closest) }

    /// Finished pools are small in the plan: this close, their agents have names too.
    private var closest: CGFloat { max(2, 1.1 / (plan?.doneScales.values.min() ?? 1)) }

    private func aimAtAll() {
        guard let plan else { return }
        let fit = plan.fit(in: bounds.size, insets: covered)
        (zoom, offset) = (max(fit.zoom, 0.01), fit.offset)
    }

    private func centre(_ point: CGPoint) {
        let free = free
        offset = CGPoint(x: free.midX - point.x * zoom, y: free.midY - point.y * zoom)
    }

    func fit(animated: Bool) {
        isFitted = true
        isZooming = false
        air.clear()
        aimAtAll()
        arrange(animated: animated)
    }

    /// Close enough to read it, and in the middle.
    private func aim(at place: SwarmPlace) {
        guard let plan, let point = plan.point(of: place) else { return }
        isFitted = false
        switch place {
        case .agent(let id):
            let shrunk = snapshot.agents[id].flatMap { plan.doneScales[$0.poolID] } ?? 1
            zoom = clamped(max(zoom, 0.9 / shrunk))
        case .pool(let id):
            guard let side = plan.pools[id]?.width, side > 0 else { break }
            zoom = clamped(min(free.width, free.height) * 0.9 / side)
        case .naib, .owner: break
        }
        centre(point)
    }

    func go(to place: SwarmPlace) {
        isZooming = false
        air.clear()
        aim(at: place)
        arrange(animated: true)
    }

    private func pan(by x: CGFloat, _ y: CGFloat) {
        isFitted = false
        offset.x += x
        offset.y += y
        // Most steps only move one layer; new ones are made when the view leaves what is drawn.
        guard drawn.contains(inReach) else {
            isZooming = false
            return arrange(animated: false)
        }
        still { content.position = offset }
        pointers.update()
    }

    /// `anchor`, in the view, stays where it is.
    private func zoom(by factor: CGFloat, at anchor: CGPoint, animated: Bool = false) {
        let next = clamped(zoom * factor)
        guard next != zoom else { return }
        isFitted = false
        // Lights fly between places of the old size.
        air.clear()
        let ratio = next / zoom
        offset = CGPoint(x: anchor.x - (anchor.x - offset.x) * ratio, y: anchor.y - (anchor.y - offset.y) * ratio)
        zoom = next
        // Several events can come before one frame: the layers are placed once, in `layout`.
        if animated { arrange(animated: true) } else { needsLayout = true }
    }

    /// Called with every event of a zoom. A plain wheel has no phase, so its end isn't known.
    private func followZoom(_ event: NSEvent) {
        let isOver = !event.phase.isDisjoint(with: [.ended, .cancelled]) || !event.momentumPhase.isDisjoint(with: [.ended, .cancelled])
        if isOver, isZooming { needsLayout = true }
        isZooming = !isOver
    }

    private func step(_ factor: CGFloat) {
        isZooming = false
        zoom(by: factor, at: CGPoint(x: bounds.midX, y: bounds.midY), animated: true)
    }

    /// Two fingers pan. A mouse wheel, or ⌘ with either, zooms.
    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) {
            pan(by: event.scrollingDeltaX, event.scrollingDeltaY)
        } else {
            followZoom(event)
            let speed: CGFloat = event.hasPreciseScrollingDeltas ? 0.01 : 0.08
            zoom(by: exp(min(max(event.scrollingDeltaY * speed, -0.5), 0.5)), at: convert(event.locationInWindow, from: nil))
        }
    }

    override func magnify(with event: NSEvent) {
        followZoom(event)
        zoom(by: max(0.2, 1 + event.magnification), at: convert(event.locationInWindow, from: nil))
    }
}

// MARK: - Mouse and keyboard

extension SwarmMapView {
    /// The agent, Naib or pool under a point of the view.
    private func place(at point: CGPoint) -> SwarmPlace? {
        let spot = CGPoint(x: point.x - offset.x, y: point.y - offset.y)
        var best: (id: String, distance: CGFloat)?
        for (id, node) in agentNodes {
            let distance = hypot(node.root.position.x - spot.x, node.root.position.y - spot.y)
            let isHit = distance <= node.side / 2 + 2 || node.extent.offsetBy(dx: node.root.position.x, dy: node.root.position.y).contains(spot)
            if isHit, distance < best?.distance ?? .infinity { best = (id, distance) }
        }
        if let best { return .agent(best.id) }
        if frame(of: .naib)?.contains(spot) == true { return .naib }
        return pool(at: spot).map { .pool($0.id) }
    }

    /// `spot` is in `content`'s space.
    private func pool(at spot: CGPoint) -> SwarmPool? {
        snapshot.pools.first { pool in
            guard let rect = frame(of: .pool(pool.id)) else { return false }
            return hypot(rect.midX - spot.x, rect.midY - spot.y) <= rect.width / 2
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        pressed = point
        hasDragged = false
        putDown()
        if onDrop != nil, pointers.target(at: point) == nil, case .agent(let id)? = place(at: point) { carried = (id, nil, nil) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !hasDragged, hypot(point.x - pressed.x, point.y - pressed.y) < 4 { return }
        hasDragged = true
        if carried != nil { return carry(to: point) }
        air.hideName()
        pan(by: event.deltaX, event.deltaY)
    }

    /// The agent's picture follows the pointer; the group under it says what letting go does.
    private func carry(to point: CGPoint) {
        guard let held = carried, let agent = snapshot.agents[held.id] else { return putDown() }
        let spot = CGPoint(x: point.x - offset.x, y: point.y - offset.y)
        let picture = held.picture ?? CALayer()
        still {
            if held.picture == nil {
                picture.contents = art.mark(agent)
                picture.contentsGravity = .resizeAspect
                picture.bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
                picture.opacity = 0.85
                content.addSublayer(picture)
            }
            picture.position = spot
        }
        let target = pool(at: spot).flatMap { $0.isGroup && $0.id != agent.poolID ? $0 : nil }
        if target?.id != held.target {
            air.hideName()
            if let target { air.showName("Add \(agent.label) to \(target.name)", over: .pool(target.id)) }
        }
        carried = (held.id, picture, target?.id)
        placeFocusRing()
    }

    private func putDown() {
        guard let held = carried else { return }
        held.picture?.removeFromSuperlayer()
        carried = nil
        air.hideName()
        placeFocusRing()
    }

    override func mouseUp(with event: NSEvent) {
        let held = carried
        putDown()
        defer { pressed = nil }
        if hasDragged, let held, let target = held.target, snapshot.agents[held.id] != nil,
           snapshot.pools.contains(where: { $0.id == target }) {
            onDrop?(held.id, target)
            return
        }
        guard let pressed, !hasDragged else { return }
        if let target = pointers.target(at: pressed) { select(target); return go(to: target) }
        let hit = place(at: pressed)
        if event.clickCount == 2, let hit { return onOpen(hit) }
        if event.clickCount == 1 { select(hit) }
    }

    /// The view's own choice: it doesn't move, because the place is already in sight.
    private func select(_ place: SwarmPlace?) {
        guard place != focus else { return }
        focus = place
        placeFocusRing()
        onFocus(place)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let hit = place(at: convert(event.locationInWindow, from: nil))
        switch hit {
        case .agent(let id):
            guard let agent = snapshot.agents[id] else { return air.hideName() }
            point(at: agent.poolID)
            guard agentNodes[id]?.saysAll != true else { return air.hideName() }
            air.showName(agent.label + " · " + (agent.doing.isEmpty ? agent.state.mapWord : agent.doing), over: .agent(id))
        case .pool(let id):
            point(at: id)
            guard level(id) == .far, let pool = snapshot.pools.first(where: { $0.id == id }), let tally = tallies[id] else { return air.hideName() }
            air.showName(pool.name + " · " + tally.words(isPaused: pool.isPaused), over: .pool(id))
        default:
            point(at: nil)
            air.hideName()
        }
    }

    override func mouseExited(with event: NSEvent) {
        point(at: nil)
        air.hideName()
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .leftArrow?: return move(-1, 0)
        case .rightArrow?: return move(1, 0)
        case .upArrow?: return move(0, -1)
        case .downArrow?: return move(0, 1)
        case .carriageReturn?, .enter?: if let focus { return onOpen(focus) }
        default: break
        }
        switch event.charactersIgnoringModifiers {
        case "+", "=": step(1.5)
        case "-": step(1 / 1.5)
        case "0": fit(animated: true)
        case "\u{1b}" where carried != nil:
            // The rest of this drag does nothing.
            putDown()
            pressed = nil
        case "\u{1b}" where focus != nil: select(nil)
        default: super.keyDown(with: event)
        }
    }

    /// To the nearest place in that direction: pools, Naib, and agents that have a mark.
    private func move(_ x: CGFloat, _ y: CGFloat) {
        guard let plan else { return }
        guard let from = focus.flatMap({ plan.point(of: $0) }) else { return reach(snapshot.pools.first.map { .pool($0.id) } ?? .naib) }
        var best: (place: SwarmPlace, cost: CGFloat)?
        func consider(_ place: SwarmPlace, _ point: CGPoint) {
            let along = (point.x - from.x) * x + (point.y - from.y) * y, aside = abs((point.x - from.x) * y) + abs((point.y - from.y) * x)
            guard place != focus, along > 1, aside <= along * 2 else { return }
            let cost = along + aside * 2
            if cost < best?.cost ?? .infinity { best = (place, cost) }
        }
        consider(.naib, plan.naib)
        for pool in snapshot.pools {
            // A pool whose agents can be reached one by one needs no stop of its own, except to leave it.
            guard level(pool.id) == .far else {
                for id in pool.agentIDs {
                    if let point = plan.agents[id] { consider(.agent(id), point) }
                }
                continue
            }
            if let rect = plan.pools[pool.id] { consider(.pool(pool.id), CGPoint(x: rect.midX, y: rect.midY)) }
        }
        if let best { reach(best.place) }
    }

    /// Chosen with the keyboard: brought into sight, at the size it has.
    private func reach(_ place: SwarmPlace) {
        select(place)
        guard let rect = frame(of: place), !visible.insetBy(dx: Space.xl, dy: Space.xl).contains(CGPoint(x: rect.midX, y: rect.midY)) else { return }
        isFitted = false
        offset = CGPoint(x: bounds.midX - rect.midX, y: bounds.midY - rect.midY)
        arrange(animated: true)
    }
}

// MARK: - VoiceOver

extension SwarmMapView {
    /// Pools with their agents after them. Made when asked for, and kept, so VoiceOver keeps its place.
    override func accessibilityChildren() -> [Any]? {
        guard plan != nil else { return super.accessibilityChildren() }
        var children: [Any] = [element(.naib)]
        for pool in snapshot.pools {
            children.append(element(.pool(pool.id)))
            children += pool.agentIDs.map { element(.agent($0)) }
        }
        if let controls { children.append(controls) }
        return children
    }

    private func element(_ place: SwarmPlace) -> SwarmMapElement {
        if let known = elements[place] { return known }
        let made = SwarmMapElement(parent: self, words: { [weak self] in self?.words(for: place) ?? "" },
                                   place: { [weak self] in self?.screenFrame(of: place) ?? .zero },
                                   press: { [weak self] in self?.reach(place) },
                                   open: { [weak self] in self?.onOpen(place) })
        elements[place] = made
        return made
    }

    private func trimElements() {
        let pools = Set(snapshot.pools.map(\.id))
        elements = elements.filter { place, _ in
            switch place {
            case .agent(let id): return snapshot.agents[id] != nil
            case .pool(let id): return pools.contains(id)
            case .naib, .owner: return true
            }
        }
    }

    private func screenFrame(of place: SwarmPlace) -> NSRect {
        guard let window, let rect = frame(of: place) else { return .zero }
        return window.convertToScreen(convert(rect.offsetBy(dx: offset.x, dy: offset.y), to: nil))
    }

    private func words(for place: SwarmPlace) -> String {
        switch place {
        case .naib: return "Naib"
        case .owner: return "You"
        case .pool(let id):
            guard let pool = snapshot.pools.first(where: { $0.id == id }) else { return "" }
            return "\(pool.isGroup ? "Ring" : "Project") \(pool.name), \(tallies[id]?.words(isPaused: pool.isPaused) ?? "")"
        case .agent(let id):
            guard let agent = snapshot.agents[id] else { return "" }
            return [agent.label, agent.isLead ? "lead" : "", agent.state.mapWord, agent.doing].filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }
}

/// One place for assistive apps. Its words and frame are read when asked for, so nothing keeps them up to date.
private final class SwarmMapElement: NSAccessibilityElement {
    private let words: () -> String
    private let place: () -> NSRect
    private let press: () -> Void

    @MainActor init(parent: NSView, words: @escaping () -> String, place: @escaping () -> NSRect,
                    press: @escaping () -> Void, open: @escaping () -> Void) {
        (self.words, self.place, self.press) = (words, place, press)
        super.init()
        setAccessibilityParent(parent)
        setAccessibilityRole(.button)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Open") { open(); return true }])
    }

    override func accessibilityLabel() -> String? { words() }
    override func accessibilityFrame() -> NSRect { place() }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

/// Zoom and Fit, in the map's lower right corner.
private struct SwarmMapControls: View {
    let fit: () -> Void
    let closer: () -> Void
    let further: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            IconButton(symbol: "minus.magnifyingglass", help: "Zoom out (-)", action: further)
            IconButton(symbol: "plus.magnifyingglass", help: "Zoom in (+)", action: closer)
            Button("Fit", action: fit).buttonStyle(.secondaryAction).help("Show the whole swarm (0)")
        }
        .padding(Space.xs)
        .glass()
        .fixedSize()
    }
}
