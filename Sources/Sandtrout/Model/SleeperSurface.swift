import AppKit

/// Stands in for the terminal of an agent that came back asleep. A terminal costs megabytes of
/// graphics memory and a login shell, for a prompt nobody looks at: the real one is made when the
/// agent wakes, its tile shows or something is typed into it (`TerminalSession.ensureTerminal`).
@MainActor
final class SleeperSurface: NSView, SessionSurface {
    weak var events: TerminalSurfaceEvents?
    /// Puts the real terminal in this one's place and returns it, or nil when it can't have one
    /// now. Unset once that is done or the session closed.
    var open: (@MainActor () -> (any SessionSurface)?)?
    private(set) var isShown = false

    /// The size a terminal starts at, so one that opens without ever having had a tile matches.
    static let startFrame = NSRect(x: 0, y: 0, width: 800, height: 600)

    func destroy() { open = nil }
    func sendText(_ text: String) { open?()?.sendText(text) }
    func sendReturn() { open?()?.sendReturn() }
    func pressKey(named raw: String) -> Bool { open?()?.pressKey(named: raw) ?? false }
    /// Nothing has run here yet. A shell started for this look would have nothing to show either.
    func readViewport() -> String { "" }
    func readText(lastLines lines: Int) -> String { "" }
    func performBinding(_ action: String) {}

    func setOccluded(_ occluded: Bool) {
        isShown = !occluded
        if isShown { SleeperLine.show(self) }
    }

    // MARK: - Until its turn in the line comes

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func keyDown(with event: NSEvent) {
        if events?.surfaceInterceptsKey(event) != true { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        events?.surfaceFocused()
    }

    /// The Edit menu's Paste. The terminal decides whether it wakes the agent or is a draft.
    @objc func paste(_ sender: Any?) { (open?() as? TerminalSurfaceView)?.paste(sender) }
}

/// Opens the terminals of sleepers that came on screen. Switching to the grid can show ten at
/// once, and each has to wait for the pty of the one before it: made in one go, they would hold
/// the main thread. The first opens at once, the others one per turn of the run loop.
@MainActor
private enum SleeperLine {
    private static var waiting: [SleeperSurface] = []

    static func show(_ sleeper: SleeperSurface) {
        guard !waiting.contains(where: { $0 === sleeper }) else { return }
        if waiting.isEmpty, SurfacePtys.hasSettled() { _ = sleeper.open?(); return }
        waiting.append(sleeper)
        if waiting.count == 1 { Task { await openInTurn() } }
    }

    private static func openInTurn() async {
        while let next = waiting.first {
            await SessionStore.betweenTerminals()
            // Hidden again meanwhile, it can go on without one.
            if next.isShown { _ = next.open?() }
            // Only now: an empty line means nobody is working through it.
            waiting.removeFirst()
        }
    }
}
