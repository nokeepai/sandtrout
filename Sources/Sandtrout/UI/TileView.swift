import AppKit
import Combine
import SwiftUI

/// A session's terminal plus, in split/grid layouts, a slim header naming it. The surface is
/// reparented into whichever tile shows it; the process keeps running regardless.
///
/// The spectrum edge and halo say an agent is working here, a bone line where the keyboard is, and
/// the header's words the rest. All of it is still: idle chrome does no animation work.
@MainActor
final class TileView: NSView {
    let session: TerminalSession
    private let content = NSView()
    private let header: TileHeaderHost
    private let model: TileHeaderModel
    private let border = CALayer()
    /// The spectrum line around a tile whose agent is working, cut to the edge by `ringMask`.
    private let ring = CAGradientLayer()
    private let ringMask = CALayer()
    /// The light behind it. Whoever holds the tile puts it under every tile, so it never tints a
    /// neighbour's terminal.
    let halo = TileHalo()
    /// The line between header and terminal. Waiting or finished-and-unseen colours it, and a light
    /// streak sweeps along it once on arrival.
    private let headerUnderline = CALayer()
    private let sweep = CAGradientLayer()
    private var recapHost: NSHostingView<RecapBanner>?
    /// Pending timers this tile owns, cancelled when it leaves its window or replays them.
    private var sweepEnd: DispatchWorkItem?
    private var recapFade: DispatchWorkItem?
    private var closeBarHost: NSHostingView<CloseBar>?
    private var closeBarChanges: AnyCancellable?
    private var searchHost: NSHostingView<SearchBar>?
    let search = SearchModel()

    private static let headerHeight: CGFloat = Size.barHeight
    private static let radius: CGFloat = Radius.pane
    private static let ringWidth: CGFloat = Size.hairline
    private var isVisible = false
    private var lifted = false
    private var dropTarget = false

    var showsHeader = false {
        didSet {
            guard showsHeader != oldValue else { return }
            header.isHidden = !showsHeader
            model.setVisible(isVisible && showsHeader, session: session)
            needsLayout = true
            updateChrome()
        }
    }
    var isFocusedTile = false {
        didSet {
            guard isFocusedTile != oldValue else { return }
            model.focused = isFocusedTile
            if !isFocusedTile { clearRecap() }
            updateChrome()
        }
    }
    /// The chrome last drawn, so status refreshes that change nothing visible cost nothing.
    private var drawnChrome: Chrome?

    private struct Chrome: Equatable {
        let header: Bool
        let focused: Bool
        let working: Bool
        let attention: Bool
        let finished: Bool
        let dropTarget: Bool
    }

    init(session: TerminalSession, actions: TileActions) {
        self.session = session
        self.model = TileHeaderModel(session: session)
        self.header = TileHeaderHost(rootView: TileHeader(model: model, actions: actions))
        super.init(frame: .zero)
        // Dark by day too: the agents' own colours are made for a dark terminal.
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.masksToBounds = false
        header.sizingOptions = []
        content.wantsLayer = true
        header.wantsLayer = true
        content.layer?.cornerRadius = Self.radius
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        addSubview(content)
        addEdgeLayers()
        applyTheme()

        content.addSubview(header)
        header.isHidden = true
        attachSurface()
        updateChrome()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    private func addEdgeLayers() {
        border.cornerCurve = .continuous
        border.zPosition = 20
        ring.colors = Spectrum.all.map { NSColor($0).cg(in: self) }
        // Top left to bottom right, as `Spectrum.line` runs; a layer's y points up.
        ring.startPoint = CGPoint(x: 0, y: 1)
        ring.endPoint = CGPoint(x: 1, y: 0)
        ring.zPosition = 20
        ring.isHidden = true
        ringMask.borderWidth = Self.ringWidth
        ringMask.borderColor = Ink.shadow.cg(in: self)
        ringMask.cornerRadius = Self.radius
        ringMask.cornerCurve = .continuous
        ring.mask = ringMask
        headerUnderline.zPosition = 10
        headerUnderline.isHidden = true
        content.layer?.addSublayer(headerUnderline)
        sweep.zPosition = 11
        sweep.isHidden = true
        sweep.startPoint = CGPoint(x: 0, y: 0.5)
        sweep.endPoint = CGPoint(x: 1, y: 0.5)
        content.layer?.addSublayer(sweep)
        layer?.addSublayer(ring)
        layer?.addSublayer(border)
    }

    /// Called after a restart swaps the session's surface.
    func attachSurface() {
        content.subviews.filter { $0 is any SessionSurface && $0 !== session.surface }.forEach { $0.removeFromSuperview() }
        if session.surface.superview !== content {
            session.surface.removeFromSuperview()
            content.addSubview(session.surface, positioned: .below, relativeTo: header)
            session.surface.setOccluded(!isVisible)
            needsLayout = true
        }
    }

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        isHidden = !visible
        session.surface.setOccluded(!visible)
        model.setVisible(visible && showsHeader, session: session)
        if visible { updateChrome() }
        updateHalo()
    }

    /// Moves the tile and the light behind it as one.
    func place(_ frame: NSRect, animated: Bool = false) {
        (animated ? animator() : self).frame = frame
        (animated ? halo.animator() : halo).frame = TileHalo.frame(around: frame)
    }

    func refreshAttention() {
        model.refresh(session)
        updateChrome()
    }

    /// Picked up by its header: drawn above the other tiles with a deeper shadow.
    func setLifted(_ lifted: Bool) {
        self.lifted = lifted
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.zPosition = lifted ? 100 : 0
        layer?.shadowColor = Ink.shadow.cg(in: self)
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        layer?.shadowRadius = lifted ? 20 : 0
        layer?.shadowOpacity = lifted ? 0.45 : 0
        layer?.shadowPath = lifted ? CGPath(roundedRect: bounds, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil) : nil
        CATransaction.commit()
    }

    /// Another tile is being dragged over this one; dropping trades their places.
    func setDropTarget(_ target: Bool) {
        guard target != dropTarget else { return }
        dropTarget = target
        updateChrome()
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        if content.frame != bounds { content.frame = bounds }
        let headerHeight = showsHeader ? Self.headerHeight : 0
        let headerFrame = NSRect(x: 0, y: max(0, bounds.height - headerHeight), width: bounds.width, height: headerHeight)
        if header.frame != headerFrame { header.frame = headerFrame }
        let surfaceFrame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - headerHeight))
        if session.surface.frame != surfaceFrame { session.surface.frame = surfaceFrame }
        placeOverlays(under: headerHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeEdge()
        headerUnderline.frame = NSRect(x: 0, y: bounds.height - headerHeight - 1, width: bounds.width, height: 1)
        sweep.bounds = CGRect(x: 0, y: 0, width: max(60, bounds.width * 0.3), height: 2)
        sweep.position = CGPoint(x: sweep.position.x, y: bounds.height - headerHeight)
        CATransaction.commit()
    }

    /// The recap and the close bar are told their width first: their height depends on how their
    /// words wrap in it, and a narrow tile would cut them off.
    private func placeOverlays(under headerHeight: CGFloat) {
        let room = max(0, bounds.width - 2 * Space.m)
        if let recapHost {
            let width = min(room, 560)
            if recapHost.rootView.width != width { recapHost.rootView.width = width }
            let height = recapHost.fittingSize.height
            recapHost.frame = NSRect(x: (bounds.width - width) / 2, y: bounds.height - headerHeight - height - Space.m, width: width, height: height)
        }
        if let closeBarHost {
            let width = min(room, 640)
            if closeBarHost.rootView.width != width { closeBarHost.rootView.width = width }
            closeBarHost.frame = NSRect(x: (bounds.width - width) / 2, y: Space.m, width: width, height: closeBarHost.fittingSize.height)
        }
        if let searchHost {
            let size = searchHost.fittingSize, width = min(size.width, room)
            searchHost.frame = NSRect(x: bounds.width - width - Space.m, y: bounds.height - headerHeight - size.height - Space.s,
                                      width: width, height: size.height)
        }
    }

    // MARK: - Chrome

    /// The theme's fills; called again when View › Theme changes.
    func applyTheme() {
        let fill = Theme.window.tileFill(terminal: Theme.terminalBackground).cg(in: self)
        content.layer?.backgroundColor = fill
        header.layer?.backgroundColor = fill
        drawnChrome = nil
        updateChrome()
    }

    /// A turn in progress that can be heard, as on its row in the sidebar.
    private var isWorking: Bool { session.kind.isAgent && session.state == .working && session.silence == nil }

    private func updateChrome() {
        let chrome = Chrome(header: showsHeader, focused: isFocusedTile, working: isWorking,
                            attention: session.state.needsAttention, finished: session.finishedUnseen, dropTarget: dropTarget)
        guard chrome != drawnChrome else { return }
        let previous = drawnChrome
        drawnChrome = chrome
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drawEdge(chrome)
        drawUnderline(chrome)
        playArrival(chrome, after: previous)
        CATransaction.commit()
    }

    /// A drop target outranks everything. A working tile that also has the keyboard shows both: the
    /// spectrum at the edge and the bone line just inside it.
    private func drawEdge(_ chrome: Chrome) {
        let focused = chrome.focused && chrome.header
        ring.isHidden = !chrome.working || chrome.dropTarget
        border.isHidden = !ring.isHidden && !focused
        border.borderWidth = chrome.dropTarget ? 2 : 1
        let edge = (chrome.dropTarget || focused ? Ink.focus : Ink.hairline).cg(in: self)
        border.borderColor = chrome.dropTarget ? edge.copy(alpha: 0.8) : edge
        placeEdge()
        updateHalo()
    }

    /// Waiting is gold, finished-and-unseen is green; both clear once seen.
    private func drawUnderline(_ chrome: Chrome) {
        headerUnderline.isHidden = !chrome.header
        if chrome.attention {
            headerUnderline.backgroundColor = Ink.attention.cg(in: self).copy(alpha: 0.7)
        } else if chrome.finished {
            headerUnderline.backgroundColor = Ink.running.cg(in: self).copy(alpha: 0.6)
        } else {
            headerUnderline.backgroundColor = Ink.hairline.cg(in: self)
        }
    }

    private func placeEdge() {
        let inset = ring.isHidden ? 0 : Self.ringWidth
        border.frame = bounds.insetBy(dx: inset, dy: inset)
        border.cornerRadius = Self.radius - inset
        ring.frame = bounds
        ringMask.frame = ring.bounds
    }

    /// Only around the tile with the keyboard; the others keep their thin ring. Not in a see-through window: the light
    /// would show through the terminal itself.
    private func updateHalo() {
        let lit = isVisible && drawnChrome?.working == true && drawnChrome?.focused == true && !Theme.isTranslucent
        if halo.isHidden == lit { halo.isHidden = !lit }
    }

    /// The streak plays only on arrival into a state, never on layout or an unrelated refresh.
    private func playArrival(_ chrome: Chrome, after previous: Chrome?) {
        sweepEnd?.cancel()
        sweep.removeAllAnimations()
        sweep.isHidden = true
        guard let previous, chrome.header, !chrome.focused, chrome.attention || chrome.finished,
              previous.attention != chrome.attention || previous.finished != chrome.finished,
              !Motion.reduced else { return }
        playSweep(color: chrome.attention ? Ink.attention : Ink.running)
    }

    /// One bright streak left to right along the header's bottom edge.
    private func playSweep(color: NSColor) {
        let bright = color.cg(in: self)
        let clear = bright.copy(alpha: 0) ?? bright
        sweep.colors = [clear, bright, clear]
        sweep.isHidden = false
        let half = sweep.bounds.width / 2
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = -half
        slide.toValue = bounds.width + half
        slide.duration = 2.2
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        sweep.position.x = bounds.width + half
        sweep.add(slide, forKey: "sweep")
        // Hide it once it has left, so it never rests at the edge.
        sweepEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            guard let self, self.sweep.animation(forKey: "sweep") == nil else { return }
            self.sweep.isHidden = true
        }
        sweepEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.3, execute: end)
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard frame.size != newSize else { return }
        super.setFrameSize(newSize)
        if lifted {
            layer?.shadowPath = CGPath(roundedRect: NSRect(origin: .zero, size: newSize), cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
        }
    }

    // MARK: - Overlays

    private func clearRecap() {
        recapFade?.cancel()
        recapFade = nil
        recapHost?.removeFromSuperview()
        recapHost = nil
        if model.recap != nil { model.recap = nil }
    }

    /// "Since you left 14m ago: 6 edits, tests passed, finished: …" when returning to an agent.
    func showRecapIfNeeded() {
        let events = session.timeline.filter { $0.date > session.lastViewedAt }
        guard session.kind.isAgent, !events.isEmpty, Date().timeIntervalSince(session.lastViewedAt) > 120 else { return }
        clearRecap()
        let sentence = Recap.sentence(for: events)
        // A floating recap can cover several lines of the prompt in a split terminal.
        // Use its existing header without resizing the PTY or moving its scroll position.
        if showsHeader {
            model.recap = sentence
            let clear = DispatchWorkItem { [weak self] in self?.model.recap = nil }
            recapFade = clear
            DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: clear)
            return
        }
        let host = NSHostingView(rootView: RecapBanner(
            since: session.lastViewedAt, sentence: sentence,
            onDismiss: { [weak self] in self?.clearRecap() }))
        content.addSubview(host, positioned: .above, relativeTo: nil)
        recapHost = host
        needsLayout = true
        let fade = DispatchWorkItem { [weak self, weak host] in
            guard let self, let host, self.recapHost === host else { return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; host.animator().alphaValue = 0 } completionHandler: {
                MainActor.assumeIsolated {
                    host.removeFromSuperview()
                    if self.recapHost === host { self.recapHost = nil }
                }
            }
        }
        recapFade = fade
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: fade)
    }

    /// The question before closing something that holds work; replaces any earlier one.
    func showCloseBar(_ model: CloseBarModel) {
        hideCloseBar()
        let host = NSHostingView(rootView: CloseBar(model: model))
        content.addSubview(host, positioned: .above, relativeTo: nil)
        closeBarHost = host
        // An error adds lines, so the bar is measured again once it has landed.
        closeBarChanges = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.needsLayout = true }
        }
        needsLayout = true
    }

    func hideCloseBar() {
        closeBarChanges = nil
        closeBarHost?.removeFromSuperview()
        closeBarHost = nil
    }

    func showSearch() {
        if let searchHost { searchHost.isHidden = false; window?.makeFirstResponder(searchHost); return }
        let host = NSHostingView(rootView: SearchBar(
            model: search,
            onChange: { [weak self] needle in self?.session.surface.performBinding("search:" + needle) },
            onNext: { [weak self] in self?.session.surface.performBinding("navigate_search:next") },
            onPrevious: { [weak self] in self?.session.surface.performBinding("navigate_search:previous") },
            onClose: { [weak self] in self?.hideSearch() }))
        content.addSubview(host, positioned: .above, relativeTo: nil)
        searchHost = host
        needsLayout = true
    }

    func hideSearch() {
        session.surface.performBinding("end_search")
        search.needle = ""
        search.total = nil
        search.selected = nil
        searchHost?.removeFromSuperview()
        searchHost = nil
        window?.makeFirstResponder(session.surface)
    }
}

/// The soft light around a working tile: `GlowHalo`'s one picture, stretched by the layer. It never
/// draws, animates or takes a click.
@MainActor
final class TileHalo: NSView {
    private static let light: CGImage? = GlowHalo.picture.cgImage(forProposedRect: nil, context: nil, hints: nil)

    static func frame(around tile: NSRect) -> NSRect { tile.insetBy(dx: -GlowHalo.reach, dy: -GlowHalo.reach) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Under every tile, whatever order they were mounted in.
        layer?.zPosition = -1
        isHidden = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer, let light = Self.light else { return }
        let side = GlowHalo.picture.size.width, edge = GlowHalo.cap / side
        layer.contents = light
        layer.contentsScale = CGFloat(light.width) / side
        layer.contentsGravity = .resize
        // Only the middle stretches, so the light is as wide around a big tile as a small one.
        layer.contentsCenter = CGRect(x: edge, y: edge, width: 1 - 2 * edge, height: 1 - 2 * edge)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class TileHeaderModel: ObservableObject {
    @Published var focused = false
    @Published var recap: String?
    @Published private(set) var isVisible = false
    @Published private(set) var snapshot: TileHeaderSnapshot
    private var subscription: AnyCancellable?
    private var refreshQueued = false

    init(session: TerminalSession) {
        snapshot = TileHeaderSnapshot(session: session)
        // A poll can publish many unrelated metrics. Read only once, after those values land.
        subscription = session.objectWillChange.sink { [weak self, weak session] _ in
            guard let self, self.isVisible, !self.refreshQueued else { return }
            self.refreshQueued = true
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self else { return }
                self.refreshQueued = false
                if let session { self.refresh(session) }
            }
        }
    }

    func setVisible(_ visible: Bool, session: TerminalSession) {
        guard visible != isVisible else { return }
        if visible { update(TileHeaderSnapshot(session: session)) }
        isVisible = visible
    }

    func refresh(_ session: TerminalSession) {
        guard isVisible else { return }
        update(TileHeaderSnapshot(session: session))
    }

    private func update(_ next: TileHeaderSnapshot) {
        if snapshot != next { snapshot = next }
    }
}

/// Only fields actually drawn by a header participate in its invalidation.
struct TileHeaderSnapshot: Equatable {
    let label: String
    let kind: SessionKind
    let state: AgentState
    /// When the work the header names began; nil while that isn't known.
    let workingSince: Date?
    let statusWord: String
    let ports: [Int]
    let boxPorts: [BoxPort]
    let summary: String?
    let overlap: OverlapBadge?
    let asleep: Bool
    /// Finished and not yet looked at.
    let finished: Bool
    /// Naib handles its waits; the tag's tooltip.
    let delegation: String?
    let waitingOnNaib: Bool
    /// Set on a cloud agent's browser.
    let cloudMark: String?
    let cloudBadge: CloudSessionStatus?
    let queuedCount: Int
    let moveIssue: CloudMoveIssue?
    /// Its group's name, while the canvas shows more than that group.
    let group: String?

    @MainActor init(session: TerminalSession) {
        group = session.store.flatMap { $0.groupsInView.count > 1 ? $0.group(of: session)?.name : nil }
        overlap = session.overlapBadge
        delegation = session.waitingOnNaib ? nil : session.delegation?.help
        waitingOnNaib = session.waitingOnNaib
        cloudMark = session.cloudMark
        cloudBadge = session.cloudBadge
        queuedCount = session.queue.count
        moveIssue = session.cloudMoveTarget == nil ? session.cloudMoveIssue : nil
        label = session.label
        kind = session.kind
        let pending = session.pendingWork()
        state = session.silence != nil ? .idle : pending == nil ? session.state : .working
        // Waiting for its own commands: what is known is when the turn began, not when the wait did.
        let timed = session.state == .working && session.silence == nil && !session.waitsForItsOwn
        workingSince = session.cloudMoveTarget != nil ? nil : pending?.since ?? (timed ? session.stateChangedAt : nil)
        statusWord = session.state.needsAttention ? session.statusWord
            : (session.cloudMoveStep ?? moveIssue?.message ?? session.statusWord)
        ports = session.ports
        boxPorts = session.boxPorts
        asleep = session.isAsleep
        finished = pending == nil && session.cloudMoveTarget == nil && moveIssue == nil && session.finishedUnseen
        if case .needsInput(let reason) = session.state {
            summary = session.pendingRequest ?? reason
        } else {
            let agentLine = (session.isWindowCut ? TerminalSession.windowCutText : nil) ?? pending?.detail ?? session.agentStatus ?? session.summary
            summary = session.cloudMoveStep ?? moveIssue?.message ?? (session.kind.isAgent ? agentLine : session.foregroundProcess)
        }
    }
}

/// What a tile's header can ask of the canvas.
@MainActor
struct TileActions {
    var select: () -> Void
    var zoom: () -> Void
    var minimize: () -> Void
    /// Pop the tile out into its own window.
    var detach: () -> Void
    var close: () -> Void
    var wake: () -> Void
    /// Header drag in progress: translation from where it started (SwiftUI, y down).
    var drag: (CGSize) -> Void
    var dragEnded: () -> Void
}

/// Tiles reach the window's top edge, under the titlebar band: a press on the header drags the
/// tile, never the window.
final class TileHeaderHost: NSHostingView<TileHeader> {
    override var mouseDownCanMoveWindow: Bool { false }
}

struct TileHeader: View {
    @ObservedObject var model: TileHeaderModel
    let actions: TileActions
    @State private var hovering = false
    @State private var room = Room.wide

    /// How much of a header fits. What a narrower one leaves out is in its tooltip or its menu.
    private enum Room: Equatable {
        case narrow, medium, wide

        init(_ width: CGFloat) { self = width < 360 ? .narrow : width < 540 ? .medium : .wide }
    }

    var body: some View {
        ZStack { if model.isVisible { header } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Only a step between the three draws the header again, not every point of a resize.
            .onGeometryChange(for: Room.self) { Room($0.size.width) } action: { room = $0 }
    }

    private var header: some View {
        let snapshot = model.snapshot, compact = room == .narrow
        return HStack(spacing: Space.s) {
            name(snapshot, compact: compact)
            Spacer(minLength: Space.xs)
            TileStatus(snapshot: snapshot, compact: compact)
            badges(snapshot, compact: compact)
            // However narrow the tile is.
            if let cloudMark = snapshot.cloudMark { CloudMark(text: cloudMark) }
            if snapshot.kind == .browser {
                BrowserDriverBadge(label: snapshot.label)
            } else {
                // Also under the pointer and in a narrow tile: the state never has to be looked for.
                if !snapshot.hasStatus { StateWord(snapshot: snapshot, iconOnly: compact) }
                if snapshot.asleep, !compact {
                    Button("Wake", action: actions.wake).buttonStyle(.secondaryAction).help("Start it again where it left off")
                }
                if hovering || compact { controls(compact: compact) }
            }
        }
        .padding(.leading, Space.l)
        // The controls bring their own inset; words line up with the name's margin on the other side.
        // A browser has no controls, so its badge stays put under the pointer.
        .padding(.trailing, snapshot.kind != .browser && (hovering || compact) ? Space.s : Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The fill is the host's layer (TileView.applyTheme), so a theme change needs no re-render.
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: actions.zoom)
        .onTapGesture(perform: actions.select)
        // Drag the header to move the tile; drop it on another to trade places.
        .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .onChanged { actions.drag($0.translation) }
            .onEnded { _ in actions.dragEnded() })
        .contextMenu {
            Button("Focus", action: actions.select)
            Button("Zoom", action: actions.zoom)
            Button("Minimize to shelf", action: actions.minimize)
            Button("Detach", action: actions.detach)
            if snapshot.asleep { Button("Wake", action: actions.wake) }
            Divider()
            Button("Close", action: actions.close)
        }
        .help("Drag to move · double-click to zoom")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(snapshot.label), \((snapshot.cloudMark ?? snapshot.cloudBadge?.label).map { $0 + ", " } ?? "")\(snapshot.statusWord)\(model.focused ? ", focused" : "")")
    }

    /// Who it is and what it is doing, with what belongs to both.
    @ViewBuilder private func name(_ snapshot: TileHeaderSnapshot, compact: Bool) -> some View {
        KindMark(kind: snapshot.kind, font: Typeface.body)
            .foregroundStyle(snapshot.kind.tint)
            .frame(width: Size.mark)
        Text(snapshot.label)
            .font(Typeface.headline.weight(.semibold))
            .foregroundStyle(model.focused ? Tone.text : Tone.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .layoutPriority(1)
            .help(snapshot.group.map { snapshot.label + ", in the ring " + $0 } ?? snapshot.label)
        if let group = snapshot.group, room == .wide { Tag(text: group).help("In the ring \(group)") }
        if let badge = snapshot.cloudBadge { CloudSessionBadge(status: badge, compact: compact) }
        if snapshot.queuedCount > 0, !compact {
            Label(String(snapshot.queuedCount), systemImage: "clock")
                .labelStyle(CompactLabelStyle()).font(Typeface.caption.monospacedDigit())
                .foregroundStyle(Palette.working).fixedSize()
                .accessibilityLabel("\(snapshot.queuedCount) queued")
                .help("Messages waiting to be sent. Change them in the Activity tab")
        }
        if let recap = model.recap, !snapshot.state.needsAttention, snapshot.moveIssue == nil,
           snapshot.cloudBadge?.moving != true {
            HStack(spacing: Space.xs) {
                Image(systemName: "clock.arrow.circlepath")
                if !compact { Text(recap).lineLimit(1) }
            }
            .font(Typeface.callout)
            .foregroundStyle(Palette.working)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Since you left, \(recap)")
            .help("Since you left, \(recap)")
        } else if !compact, let summary = snapshot.summary {
            Text(summary)
                .font(Typeface.callout)
                .foregroundStyle(summaryTint(snapshot))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func summaryTint(_ snapshot: TileHeaderSnapshot) -> Color {
        if snapshot.state.needsAttention { return Palette.attention }
        guard let issue = snapshot.moveIssue else { return Tone.muted }
        return issue.signedIn ? Palette.running : Palette.attention
    }

    @ViewBuilder private func badges(_ snapshot: TileHeaderSnapshot, compact: Bool) -> some View {
        if let overlap = snapshot.overlap, !compact {
            if room == .wide {
                Tag(text: overlap.title, tint: Palette.attention).help(overlap.detail)
            } else {
                Image(systemName: "exclamationmark.triangle").font(Typeface.caption).foregroundStyle(Palette.attention)
                    .help(overlap.title + ". " + overlap.detail)
                    .accessibilityLabel(overlap.title)
            }
        }
        if let delegation = snapshot.delegation, !compact {
            Tag(text: "Naib", tint: Palette.working).help(delegation)
        }
        if !snapshot.ports.isEmpty || !snapshot.boxPorts.isEmpty, !compact {
            PortChips(ports: snapshot.ports, boxPorts: snapshot.boxPorts, compact: true)
        }
    }

    /// What a narrow header has no room to show: its servers, and who it gets in the way of.
    @ViewBuilder private var hiddenFacts: some View {
        let snapshot = model.snapshot
        ForEach(snapshot.ports, id: \.self) { port in
            let server = DevServer(port: port)
            Button("Open " + server.label) { server.openOutside() }
        }
        // On the agent's box: a click opens the port on this Mac first, as its chip does.
        ForEach(snapshot.boxPorts, id: \.self) { port in
            Button("Open " + port.label + " from the box") {
                Task { @MainActor in
                    guard let server = await port.open() else { return NSSound.beep() }
                    server.openOutside()
                }
            }
        }
        if let overlap = snapshot.overlap { Text(overlap.title) }
        if snapshot.queuedCount > 0 { Text("\(snapshot.queuedCount) queued") }
        if let group = snapshot.group { Text("In the ring \(group)") }
        if !snapshot.ports.isEmpty || !snapshot.boxPorts.isEmpty || snapshot.overlap != nil
            || snapshot.queuedCount > 0 || snapshot.group != nil { Divider() }
    }

    @ViewBuilder private func controls(compact: Bool) -> some View {
        if compact {
            Menu {
                hiddenFacts
                Button("Zoom", action: actions.zoom)
                Button("Minimize to shelf", action: actions.minimize)
                Button("Detach", action: actions.detach)
                if model.snapshot.asleep { Button("Wake", action: actions.wake) }
                Divider()
                Button("Close", action: actions.close)
            } label: {
                Image(systemName: "ellipsis").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Tile actions")
        } else {
            HStack(spacing: 0) {
                IconButton(symbol: "minus", help: "Minimize to shelf (⇧⌘M)", action: actions.minimize)
                IconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Zoom (⌘⏎)", action: actions.zoom)
                IconButton(symbol: "xmark", help: "Close (⌘W)", action: actions.close)
            }
        }
    }
}

private extension TileHeaderSnapshot {
    /// `TileStatus` or the cloud badge already says how it stands; `StateWord` would repeat it.
    var hasStatus: Bool { state.needsAttention || finished || moveIssue != nil || cloudBadge?.moving == true }
}

/// What a tile wants the user to know: it waits, it is done, or its move to the cloud needs a hand.
/// Narrow tiles keep the name: the words shrink to their glyph before the label truncates.
private struct TileStatus: View {
    let snapshot: TileHeaderSnapshot
    let compact: Bool

    var body: some View {
        if snapshot.state.needsAttention {
            StatusMark(text: snapshot.statusWord, symbol: AgentState.needsInput("").glyph,
                       tint: snapshot.waitingOnNaib ? Palette.working : Palette.attention, filled: true, iconOnly: compact)
        } else if let issue = snapshot.moveIssue {
            if issue.signedIn {
                StatusMark(text: "Signed in", symbol: "checkmark.circle.fill", tint: Palette.running, iconOnly: compact)
                    .help(issue.message)
            } else if issue.connecting {
                ProgressView().controlSize(.mini).help(issue.message)
            } else {
                StatusMark(text: issue.login == nil ? "Move failed" : "Sign-in needed", symbol: "exclamationmark.triangle.fill",
                           tint: Palette.attention, filled: true, iconOnly: compact)
                    .help(issue.message + " Its row in the sidebar has the next steps.")
            }
        } else if snapshot.finished {
            StatusMark(text: "Done", symbol: "checkmark.circle.fill", tint: Palette.running, iconOnly: compact)
        }
    }
}

/// One status in a header: on a tinted capsule when the user has to act, plain words otherwise.
/// Never truncates; the title and summary give way first.
private struct StatusMark: View {
    let text: String
    /// The same glyph the sidebar shows for the state, so shape agrees everywhere.
    let symbol: String
    let tint: Color
    var filled = false
    var iconOnly = false

    var body: some View {
        Label(text, systemImage: symbol)
            .labelStyle(CompactLabelStyle(iconOnly: iconOnly))
            .font(Typeface.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, !filled ? 0 : iconOnly ? Space.xs : Space.s + Space.xxs)
            .padding(.vertical, filled ? Space.xs : 0)
            .background(filled ? tint.opacity(0.16) : .clear, in: Capsule())
            .lineLimit(1)
            .fixedSize()
            .layoutPriority(2)
            .help(iconOnly ? text : "")
            .accessibilityLabel(text)
    }
}

/// "Working 4m", "Idle", "Asleep": how a tile stands while it asks for nothing.
private struct StateWord: View {
    let snapshot: TileHeaderSnapshot
    /// A narrow tile keeps its name: the glyph says it alone, and names itself.
    var iconOnly = false

    var body: some View {
        // Ticks once a minute, and only while there is a time to show.
        TimelineView(ElapsedSchedule(since: iconOnly ? nil : snapshot.workingSince, step: 60)) { context in
            HStack(spacing: Space.xs) {
                StateGlyph(state: snapshot.state, done: snapshot.statusWord == "Done", asleep: snapshot.asleep)
                    .accessibilityHidden(!iconOnly)
                if !iconOnly {
                    Text(text(now: max(context.date, Date())))
                        .font(Typeface.caption.monospacedDigit())
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }
            }
            .fixedSize()
        }
        .layoutPriority(2)
        .help(snapshot.asleep ? "Asleep. Type or send a message to wake it" : snapshot.statusWord)
    }

    private func text(now: Date) -> String {
        guard let since = snapshot.workingSince, now.timeIntervalSince(since) >= 60 else { return snapshot.statusWord }
        return "\(snapshot.statusWord) \(elapsed(since: since, now: now))"
    }

    private var tint: Color {
        if snapshot.asleep { return Tone.faint }
        switch snapshot.state {
        case .idle, .exited: return Tone.faint
        default: return Palette.status(snapshot.state)
        }
    }
}

/// A browser's tile shows who is driving it, not a process status.
struct BrowserDriverBadge: View {
    let label: String

    var body: some View {
        if let activity = AgentBrowser.shared.activity, activity.browser == label {
            Tag(text: "@\(activity.agent) · \(activity.action)", tint: Palette.working)
                .transition(.opacity)
        }
    }
}

struct RecapBanner: View {
    let since: Date
    let sentence: String
    let onDismiss: () -> Void
    /// Set by the tile that shows it.
    var width: CGFloat?

    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: "clock.arrow.circlepath")
                .font(Typeface.body.weight(.semibold))
                .foregroundStyle(Palette.working)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Since you left, \(elapsed(since: since)) ago").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
                Text(sentence).font(Typeface.body).foregroundStyle(Tone.text).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", help: "Dismiss", action: onDismiss)
        }
        .padding(Space.m)
        .frame(width: width)
        .floatingSurface()
    }
}
