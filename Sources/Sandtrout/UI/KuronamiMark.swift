import AppKit
import SwiftUI

/// The mark's pictures, all drawn by scripts/make-mark.py.
enum BrandMark {
    private static let full = picture("sandtrout")
    /// Without the finest lines, which only blur in a list or a small button.
    private static let small = picture("sandtrout-small")
    private static let resting = menuBarPicture("menubar")
    private static let working = menuBarPicture("menubar-working")

    static func image(side: CGFloat) -> NSImage? { side <= 40 ? small ?? full : full }

    /// One colour, which the menu bar chooses. A dot in the ring says that agents work.
    static func menuBar(isWorking: Bool) -> NSImage? { isWorking ? working : resting }

    private static func picture(_ name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Mark").flatMap { NSImage(contentsOf: $0) }
    }

    /// Each scale has a drawing of its own, so neither is a blurred copy of the other.
    private static func menuBarPicture(_ name: String) -> NSImage? {
        let size = NSSize(width: 18, height: 18)
        let drawings = [name, name + "@2x"].compactMap { picture($0)?.representations.first }
        guard !drawings.isEmpty else { return nil }
        let image = NSImage(size: size)
        for drawing in drawings {
            drawing.size = size
            image.addRepresentation(drawing)
        }
        image.isTemplate = true
        return image
    }
}

/// Sandtrout's transparent mark for Naib's button. It gently breathes while Naib works
/// and grows slightly when Naib needs you. Idle windows never animate the mark,
/// and Reduce Motion holds it still.
struct KuronamiMark: NSViewRepresentable {
    enum Mood: Equatable { case resting, working, needsYou }

    var mood: Mood

    /// Naib's look: blocked on you always shows; an unseen reply only while its panel is closed.
    static func naibMood(_ state: AgentState, unread: Bool, isOpen: Bool) -> Mood {
        switch state {
        case .working, .starting: return .working
        case .needsInput: return .needsYou
        default: return unread && !isOpen ? .needsYou : .resting
        }
    }

    func makeNSView(context: Context) -> MarkView { MarkView() }
    func updateNSView(_ view: MarkView, context: Context) { view.mood = mood }

    final class MarkView: NSView {
        private let sandtrout = CALayer()
        private var laidOutBox = CGRect.zero

        var mood: Mood = .resting {
            didSet { if mood != oldValue { animate(from: oldValue) } }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            sandtrout.contentsGravity = .resizeAspect
            layer?.addSublayer(sandtrout)
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionPreferenceChanged),
                                                              name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                              object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            let side = min(bounds.width, bounds.height)
            let box = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
            guard box != laidOutBox else { return }
            laidOutBox = box
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sandtrout.contents = BrandMark.image(side: side)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            // CALayer.frame is undefined under a nonidentity transform.
            sandtrout.transform = CATransform3DIdentity
            sandtrout.frame = box
            CATransaction.commit()
            animate(from: nil)
        }

        @objc private func motionPreferenceChanged() { animate(from: nil) }

        private func animate(from previous: Mood?) {
            sandtrout.removeAllAnimations()
            guard sandtrout.bounds.height > 0 else { return }
            let scale: CGFloat = mood == .needsYou ? 1.08 : 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sandtrout.transform = CATransform3DMakeScale(scale, scale, 1)
            CATransaction.commit()

            guard !Motion.reduced else { return }
            if let previous, (previous == .needsYou) != (mood == .needsYou) {
                let settle = CABasicAnimation(keyPath: "transform.scale")
                settle.fromValue = previous == .needsYou ? 1.08 : 1
                settle.toValue = scale
                settle.duration = 0.35
                settle.timingFunction = Motion.curve
                sandtrout.add(settle, forKey: "settle")
            }
            guard mood == .working else { return }
            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 1
            breathe.toValue = 0.92
            breathe.duration = 0.8
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sandtrout.add(breathe, forKey: "breathe")
        }
    }
}
