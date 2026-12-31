import AppKit
import Combine
import MetalKit

/// The water behind the window's panes, from nokeep's Mac app. It moves only while an agent
/// works and somebody can see it; at rest it is a still picture that costs nothing. It is drawn
/// small and stretched: it is all soft light, so the size can't be seen, and the GPU hardly notices.
@MainActor
final class GlowWater: NSView {
    private let water = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
    private let painter = WaterPainter()
    private let warmth = CAGradientLayer()
    private var observers: [NSObjectProtocol] = []

    /// An agent is working.
    var isLive = false { didSet { if isLive != oldValue { update() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        water.autoResizeDrawable = false
        water.preferredFramesPerSecond = 20
        water.colorPixelFormat = .bgra8Unorm
        water.isPaused = true
        water.enableSetNeedsDisplay = true
        water.delegate = painter
        water.autoresizingMask = [.width, .height]
        addSubview(water)
        warmth.type = .radial
        warmth.startPoint = CGPoint(x: 1, y: 1)
        warmth.endPoint = CGPoint(x: 0.35, y: 0.25)
        warmth.zPosition = 1
        layer?.addSublayer(warmth)
        painter.settled = { [weak self] in self?.rest() }
        painter.prepare(water) { [weak self] in self?.update() }
        for name in [NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { if note.object as? NSWindow === self?.window { self?.update() } }
        })
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); update() }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); update() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        warmth.frame = bounds
        CATransaction.commit()
        painter.resize(water)
        if water.isPaused { water.needsDisplay = true }
    }

    /// View › Theme, the window's visibility, the battery or the work changed.
    func update() {
        isHidden = !Theme.window.showsWater
        let night = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .aqua
        painter.night = night
        layer?.backgroundColor = Ink.floor.cg(in: self)
        warmth.colors = [Ink.pair(night: 0xB596EB, day: 0xB596EB, 0.15, 0.24).cg(in: self), Ink.pair(night: 0xF7AD9C, day: 0xF7AD9C, 0.05).cg(in: self),
                         NSColor.clear.cgColor]
        let seen = window?.occlusionState.contains(.visible) == true && !isHidden
        let still = Motion.reduced || ProcessInfo.processInfo.isLowPowerModeEnabled
        painter.live = isLive && !still
        guard seen, !still else { return rest() }
        // It eases back to calm before it rests, so it goes on until the painter has settled.
        if isLive || !painter.isSettled {
            water.enableSetNeedsDisplay = false
            water.isPaused = false
        } else {
            rest()
        }
    }

    private func rest() {
        water.isPaused = true
        water.enableSetNeedsDisplay = true
        water.needsDisplay = true
    }
}

private final class WaterPainter: NSObject, MTKViewDelegate {
    var night = true
    var live = false
    /// The light has eased back to calm: nothing more to draw.
    var settled: (() -> Void)?
    private var pipeline: MTLRenderPipelineState?
    private var queue: MTLCommandQueue?
    /// Its own clock, which stands still while the water does, so the light never jumps.
    private var time: Float = 21
    private var glow: Float = WaterPainter.calm

    private static let calm: Float = 0.2
    /// While agents work. Barely more than at rest: the water never draws the eye.
    private static let lively: Float = 0.5
    private static let widest: CGFloat = 720

    var isSettled: Bool { !live && glow - Self.calm < 0.01 }

    func prepare(_ view: MTKView, ready: @escaping @MainActor () -> Void) {
        guard let device = view.device else { view.isHidden = true; return }
        queue = device.makeCommandQueue()
        let format = view.colorPixelFormat
        // The driver compiles it once, off the main thread: the window opens without waiting for it.
        device.makeLibrary(source: WaterShader.source, options: nil) { [weak self] library, error in
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.colorAttachments[0].pixelFormat = format
            descriptor.vertexFunction = library?.makeFunction(name: "fullscreen")
            descriptor.fragmentFunction = library?.makeFunction(name: "aurora")
            let made = library.flatMap { _ in try? device.makeRenderPipelineState(descriptor: descriptor) }
            if made == nil { NSLog("Sandtrout: the water is off: %@", error?.localizedDescription ?? "no pipeline") }
            DispatchQueue.main.async {
                self?.pipeline = made
                view.isHidden = made == nil
                MainActor.assumeIsolated { ready() }
            }
        }
    }

    func resize(_ view: MTKView) {
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }
        let scale = min(0.5, Self.widest / view.bounds.width)
        let size = CGSize(width: (view.bounds.width * scale).rounded(), height: (view.bounds.height * scale).rounded())
        if size != view.drawableSize { view.drawableSize = size }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pipeline, view.drawableSize.width > 0, view.bounds.width > 0,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let commands = queue?.makeCommandBuffer(), let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if !view.isPaused {
            time += 0.16 / Float(view.preferredFramesPerSecond)
            glow += ((live ? Self.lively : Self.calm) - glow) * 0.08
        }
        let size = view.drawableSize
        let arguments = [SIMD4<Float>(Float(size.width), Float(size.height), time, night ? 1 : 0),
                         SIMD4<Float>(Float(view.bounds.width / size.width), glow, 0, 0),
                         SIMD4<Float>(0, 0, 0, 0)]
        encoder.setRenderPipelineState(pipeline)
        arguments.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { encoder.setFragmentBytes(base, length: bytes.count, index: 0) }
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
        if !view.isPaused, isSettled { settled?() }
    }
}
