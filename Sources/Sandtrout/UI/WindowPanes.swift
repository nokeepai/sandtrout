import AppKit

// The window's frame: water behind, and the sidebar and inspector floating on it as panes of glass.
// Night and Original keep their flush panes; every theme shares the same views, so switching
// restyles in place.

/// The window's content: the water, with the split view over it.
@MainActor
final class WindowRoot: NSViewController {
    let water = GlowWater()
    private let split: NSSplitViewController

    init(split: NSSplitViewController) {
        self.split = split
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func loadView() {
        let root = NSView()
        addChild(split)
        for view in [water, split.view] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: root.topAnchor),
                view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }
        view = root
    }
}

/// Dividers show the water; the space between panes is what you drag.
final class PaneSplitView: NSSplitView {
    override var dividerColor: NSColor { Theme.window.showsWater ? .clear : super.dividerColor }
    override var dividerThickness: CGFloat { Theme.window.showsWater ? Size.hairline : super.dividerThickness }
}

/// What a sidebar or an inspector sits on. Its shadow has a set path and its glass is flat paint, so
/// a resize or a busy list never makes the window server work it out again.
@MainActor
final class PaneBacking: NSView {
    /// Space left free around the glass, for the edges that meet the window.
    enum Side { case leading, trailing }

    private let side: Side
    private let content = NSView()
    private let edge = CAGradientLayer()
    private let edgeShape = CAShapeLayer()
    private var insets: [NSLayoutConstraint] = []

    init(side: Side) {
        self.side = side
        super.init(frame: .zero)
        wantsLayer = true
        content.wantsLayer = true
        content.layer?.masksToBounds = true
        content.layer?.cornerCurve = .continuous
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        insets = [content.topAnchor.constraint(equalTo: topAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor),
                  bottomAnchor.constraint(equalTo: content.bottomAnchor), trailingAnchor.constraint(equalTo: content.trailingAnchor)]
        NSLayoutConstraint.activate(insets)
        edgeShape.fillColor = nil
        edgeShape.strokeColor = .black
        edgeShape.lineWidth = Size.hairline
        edge.mask = edgeShape
        edge.startPoint = CGPoint(x: 0, y: 1)
        edge.endPoint = CGPoint(x: 1, y: 0)
        edge.zPosition = 10
        content.layer?.addSublayer(edge)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func fill(with view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: content.topAnchor), view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor), view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyTheme() }

    func applyTheme() {
        let glass = Theme.window.showsWater
        let night = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .aqua
        let space = Theme.window.inset
        // The tiles bring their own gap, so the glass leaves none on the side that faces them.
        for (constraint, value) in zip(insets, [space, side == .leading ? space : 0, space, side == .trailing ? space : 0]) {
            constraint.constant = value
        }
        content.layer?.cornerRadius = glass ? Radius.panel : 0
        content.layer?.backgroundColor = (glass ? Ink.deep.withAlphaComponent(night ? 0.82 : 0.68) : Theme.window.paneFill).cg(in: self)
        edge.isHidden = !glass
        edge.colors = [NSColor.white.withAlphaComponent(night ? 0.16 : 0.8), Ink.hairline].map { $0.cg(in: self) }
        layer?.shadowColor = Ink.shadow.cg(in: self)
        layer?.shadowOpacity = glass ? (night ? 0.35 : 0.14) : 0
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edge.frame = content.bounds
        edgeShape.frame = content.bounds
        let radius = content.layer?.cornerRadius ?? 0
        let half = Size.hairline / 2
        if content.bounds.width > radius * 2, content.bounds.height > radius * 2 {
            edgeShape.path = CGPath(roundedRect: content.bounds.insetBy(dx: half, dy: half), cornerWidth: radius, cornerHeight: radius, transform: nil)
            layer?.shadowPath = CGPath(roundedRect: content.frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        CATransaction.commit()
    }
}

extension NSWindow {
    /// Moves the traffic lights into the floating sidebar's header. AppKit puts them back on every
    /// layout of the titlebar, so this runs after each one. The titlebar's own container has to
    /// grow with them, or they would show outside it and take no clicks.
    func placeTrafficLights(leading: CGFloat, centerFromTop: CGFloat) {
        guard !styleMask.contains(.fullScreen), let close = standardWindowButton(.closeButton), let bar = close.superview,
              let container = bar.superview, let frameView = container.superview else { return }
        let height = centerFromTop * 2
        let frame = NSRect(x: 0, y: frameView.bounds.height - height, width: frameView.bounds.width, height: height)
        if container.frame != frame { container.frame = frame }
        for (index, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let button = standardWindowButton(kind) else { continue }
            let origin = NSPoint(x: leading + CGFloat(index) * 20, y: ((bar.bounds.height - button.frame.height) / 2).rounded())
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }
}
