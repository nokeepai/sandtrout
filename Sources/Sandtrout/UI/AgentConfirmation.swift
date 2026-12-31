import AppKit
import SwiftUI

/// Something an agent asks Sandtrout itself to do (start a server or an agent, close a terminal), which
/// needs the user's yes. The user didn't open it and may be typing, here or in another app, so it
/// floats over the window without taking the keyboard, and no key means Allow: the next Return
/// belongs to whatever they were writing.
@MainActor
final class AgentConfirmation: NSObject {
    let id = UUID()
    let title: String
    let message: String
    private(set) var buttons: (allow: NSButton, deny: NSButton)?
    /// False while a press on Allow could still be meant for the question this one replaced.
    fileprivate var takesAllow: () -> Bool = { true }
    private var completion: ((Bool) -> Void)?

    let panel: NSWindow = ConfirmationPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)

    /// More than this scrolls inside the panel, so its buttons never leave the screen.
    private static let rows = 12, columns = 44
    private static let scrollSize = NSSize(width: 320, height: 200)

    init(title: String, message: String, offer: SwarmOffer? = nil, buttons names: (allow: String, deny: String)? = nil,
         completion: @escaping (Bool) -> Void) {
        self.title = title
        self.message = message
        self.completion = completion
        super.init()
        let request = RequestDetail(summary: message)
        let isWhole = request.preview(rows: Self.rows, columns: Self.columns).isWhole
        var parts: [NSView] = [Self.hosted(ConfirmationText(title: title, message: isWhole ? request.text : nil))]
        if let offer { parts.append(Self.hosted(SwarmTermsView(offer: offer))) }
        if !isWhole { parts.append(Self.scrolling(request.text)) }
        // No key means yes, so neither button has one.
        let allow = ConfirmationButton(title: names?.allow ?? "Allow", target: self, action: #selector(allowed))
        let deny = ConfirmationButton(title: names?.deny ?? "Don't allow", target: self, action: #selector(denied))
        allow.isPrimary = true
        parts.append(Self.row(deny, allow))
        buttons = (allow, deny)
        fill(with: Self.stacked(parts))
    }

    /// Over the window when it is on screen, else on its own. Never key, never activating Sandtrout.
    func show(over window: NSWindow?) {
        if let window, window.isVisible, !window.isMiniaturized {
            let frame = window.frame, size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
            window.addChildWindow(panel, ordered: .above)
        } else {
            panel.center()
            panel.orderFront(nil)
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: title + ". " + message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Every way to press Allow ends here: a click, the keyboard, VoiceOver.
    @objc private func allowed() {
        guard takesAllow() else { return }
        finish(true)
    }

    @objc private func denied() { finish(false) }

    /// The agent that asked gave up, so there is nothing left to answer.
    func takeBack() { finish(false) }

    private func finish(_ answer: Bool) {
        guard let completion else { return }
        self.completion = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        completion(answer)
    }

    private func fill(with box: NSView) {
        let size = NSSize(width: box.frame.width + Space.xl * 2, height: box.frame.height + Space.xl * 2)
        let glass = QuietHostingView(rootView: Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).floatingSurface(cornerRadius: Radius.panel))
        glass.sizingOptions = []
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        glass.frame = content.bounds
        box.setFrameOrigin(NSPoint(x: Space.xl, y: Space.xl))
        content.addSubview(glass)
        content.addSubview(box)
        panel.setContentSize(size)
        panel.contentView = content
        panel.title = title
        panel.setAccessibilitySubrole(.dialog)
        panel.setAccessibilityLabel(title)
    }

    private static func hosted(_ content: some View) -> NSView {
        let view = QuietHostingView(rootView: content.foregroundStyle(Tone.text).frame(width: scrollSize.width, alignment: .leading))
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        return view
    }

    /// The answers, at the right, the yes last. Long names go one above the other.
    private static func row(_ deny: NSButton, _ allow: NSButton) -> NSView {
        let sizes = (deny: deny.intrinsicContentSize, allow: allow.intrinsicContentSize)
        let width = scrollSize.width
        let fits = sizes.deny.width + Space.s + sizes.allow.width <= width
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: fits ? Size.button : Size.button * 2 + Space.s))
        if fits {
            allow.frame = NSRect(x: width - sizes.allow.width, y: 0, width: sizes.allow.width, height: Size.button)
            deny.frame = NSRect(x: allow.frame.minX - Space.s - sizes.deny.width, y: 0, width: sizes.deny.width, height: Size.button)
        } else {
            allow.frame = NSRect(x: 0, y: Size.button + Space.s, width: width, height: Size.button)
            deny.frame = NSRect(x: 0, y: 0, width: width, height: Size.button)
        }
        box.addSubview(deny)
        box.addSubview(allow)
        return box
    }

    /// One above the other, first on top, in a frame the panel can measure.
    private static func stacked(_ views: [NSView]) -> NSView {
        let height = views.reduce(CGFloat(views.count - 1) * Space.l) { $0 + $1.frame.height }
        let box = NSView(frame: NSRect(origin: .zero, size: NSSize(width: scrollSize.width, height: height)))
        var top = height
        for view in views {
            top -= view.frame.height
            view.setFrameOrigin(NSPoint(x: 0, y: top))
            box.addSubview(view)
            top -= Space.l
        }
        return box
    }

    private static func scrolling(_ text: String) -> NSView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(origin: .zero, size: scrollSize)
        scroll.backgroundColor = Ink.well
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.font = Typeface.codeSmallNS
            view.textColor = Ink.text
            view.drawsBackground = false
        }
        return scroll
    }
}

/// The question: Sandtrout's icon, what is asked, and its details when they are short.
private struct ConfirmationText: View {
    let title: String
    let message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            WaveMark().frame(width: Space.xxl + Space.s, height: Space.xxl + Space.s)
            Text(title).font(Typeface.title).accessibilityAddTraits(.isHeader)
            if let message, !message.isEmpty {
                Text(message).font(Typeface.body).foregroundStyle(Tone.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Takes the keyboard only when something in it needs it, like the text of a long request.
private final class ConfirmationPanel: NSPanel {
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        animationBehavior = .alertPanel
        autorecalculatesKeyViewLoop = true
    }

    /// A borderless window says no by itself, which would leave the buttons without the keyboard.
    override var canBecomeKey: Bool { true }
}

/// A click on the words doesn't take the keyboard from where the user is typing.
private final class QuietHostingView<Content: View>: NSHostingView<Content> {
    override var needsPanelToBecomeKey: Bool { false }
}

/// `PanelButtonStyle` for AppKit: still an NSButton, so clicks, the keyboard and VoiceOver all
/// end in its action.
private final class ConfirmationButton: NSButton {
    var isPrimary = false

    private var label: NSAttributedString {
        NSAttributedString(string: title, attributes: [.font: Typeface.controlNS, .foregroundColor: isPrimary ? Ink.onAccent : Ink.text])
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(label.size().width) + Space.l * 2, height: Size.button)
    }

    override func draw(_ dirtyRect: NSRect) {
        (isPrimary ? Ink.accent : Ink.raised).setFill()
        shape.fill()
        if isHighlighted {
            Ink.surface.setFill()
            shape.fill()
        }
        let text = label, size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { shape.fill() }

    private var shape: NSBezierPath { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2) }
}

/// The confirmations agents have raised, shown one at a time in the order they came.
@MainActor
final class AgentConfirmations {
    private(set) var waiting: [AgentConfirmation] = []
    private let notifier: AttentionNotifier
    private let window: () -> NSWindow?
    /// Seconds on a clock that only goes forward; tests set their own.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// When the question last on screen went away.
    private var lastGone: TimeInterval?

    /// A question that takes another's place ignores Allow this long: the press may have been under
    /// way for the one before, which the agent took back or a first click just answered.
    static let settleTime: TimeInterval = 0.5

    init(notifier: AttentionNotifier, window: @escaping () -> NSWindow?) {
        self.notifier = notifier
        self.window = window
    }

    /// Returns what takes the question down again, unanswered, wherever it is in line.
    @discardableResult
    func ask(_ title: String, _ message: String, offer: SwarmOffer? = nil, buttons: (allow: String, deny: String)? = nil,
             completion: @escaping (Bool) -> Void) -> () -> Void {
        var id: UUID?
        let confirmation = AgentConfirmation(title: title, message: message, offer: offer, buttons: buttons) { [weak self] answer in
            if let id { self?.answered(id) }
            completion(answer)
        }
        id = confirmation.id
        waiting.append(confirmation)
        if waiting.count == 1 { present(confirmation) }
        let takeBack: () -> Void = { [weak confirmation] in confirmation?.takeBack() }
        guard !NSApp.isActive else { return takeBack }
        notifier.postConfirmation(id: confirmation.id, title: title, body: message)
        if !TestHost.isActive { NSApp.requestUserAttention(.criticalRequest) }
        return takeBack
    }

    /// The user came to answer: from a banner, or by bringing the window back.
    func bringForward() {
        guard let first = waiting.first else { return }
        first.panel.parent?.removeChildWindow(first.panel)
        first.show(over: window())
    }

    /// Hiding the window takes the floating question with it; it comes back with the window.
    func showIfHidden() {
        if let first = waiting.first, !first.panel.isVisible { first.show(over: window()) }
    }

    private func answered(_ id: UUID) {
        let wasShown = waiting.first?.id == id
        waiting.removeAll { $0.id == id }
        notifier.clearConfirmation(id: id)
        // One taken back further down the line leaves the question on screen as it is.
        guard wasShown else { return }
        lastGone = clock()
        if let next = waiting.first { present(next) }
    }

    private func present(_ confirmation: AgentConfirmation) {
        let shown = clock()
        if let lastGone, shown - lastGone < Self.settleTime {
            confirmation.takesAllow = { [clock] in clock() - shown >= Self.settleTime }
        }
        confirmation.show(over: window())
    }
}
