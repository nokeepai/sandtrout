import AppKit
import SwiftUI

/// Naib's place in the window: a round button in the bottom-left corner. Clicking it
/// opens Naib's terminal in a panel floating above it; clicking again folds it back in.
/// Both float as child windows, so they ride over the sidebar and the canvas alike and move
/// with the window.
@MainActor
final class NaibDock {
    final class State: ObservableObject {
        @Published var isOpen = false
        @Published var markSize: CGFloat = 40
        /// Why the last start failed; shown in the header until the next try.
        @Published var notice: String?
    }

    private let store: SessionStore
    private let state = State()
    private weak var window: NSWindow?
    private let button: NSPanel
    private let panel: NaibPanel
    private let container = SurfaceContainer()
    private var startWatch: Task<Void, Never>?
    private weak var session: TerminalSession?
    /// Windows whose clicks leave Naib open (popped-out tiles, the switcher, the mention picker).
    var keepsOpenForClicks: (NSWindow) -> Bool = { _ in false }

    /// The mark grows with the screen: 5% of its shorter side, between 40 and 44 points.
    static func markSize(for screen: NSScreen?) -> CGFloat {
        let visible = screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        return min(44, max(40, (min(visible.width, visible.height) * 0.05).rounded()))
    }

    private var buttonSize: CGFloat { state.markSize + Space.s }
    private static let inset: CGFloat = Space.s
    private static let panelSize = NSSize(width: 628, height: 472)
    private static let headerHeight: CGFloat = Size.titlebar

    init(store: SessionStore) {
        self.store = store
        button = NSPanel(contentRect: NSRect(x: 0, y: 0, width: state.markSize + Space.s, height: state.markSize + Space.s),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel = NaibPanel(contentRect: NSRect(origin: .zero, size: Self.panelSize),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        for floating in [button, panel] as [NSPanel] {
            floating.isOpaque = false
            floating.backgroundColor = .clear
            floating.isReleasedWhenClosed = false
        }
        button.hasShadow = false
        button.contentView = NSHostingView(rootView: NaibButton(store: store, dock: state, toggle: { [weak self] in self?.toggle() }))
        panel.hasShadow = true

        let frame = NSView()
        // A view of its own, so that its colours follow the theme.
        let glass = NSHostingView(rootView: Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).floatingSurface(cornerRadius: Radius.panel))
        glass.sizingOptions = []
        glass.frame = frame.bounds
        glass.autoresizingMask = [.width, .height]
        frame.addSubview(glass)
        let header = NSHostingView(rootView: NaibHeader(store: store, dock: state, collapse: { [weak self] in self?.close() },
                                                             start: { [weak self] in self?.startIfNeeded() },
                                                             chooseModel: { [weak self] in self?.chooseModel($0, of: $1) }))
        header.sizingOptions = []
        header.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(container)
        frame.addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: frame.topAnchor),
            header.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            container.topAnchor.constraint(equalTo: header.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: Space.s),
            container.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -Space.s),
            container.bottomAnchor.constraint(equalTo: frame.bottomAnchor, constant: -Space.s),
        ])
        panel.contentView = frame
        // Clicking anywhere else in Sandtrout folds it away, like a popover. Only a click: the
        // naib's own work (a confirm sheet, a popped-out tile, an app it opens) also takes
        // focus from the panel, and must not fold it.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.closeOnClickAway(event); self?.focusOnClickIn(event) }
            return event
        }
    }

    /// Puts the button in `window`'s corner. Called again whenever the window comes back, since
    /// hiding the window drops its child windows.
    func install(in window: NSWindow) {
        self.window = window
        if button.parent !== window { window.addChildWindow(button, ordered: .above) }
        reposition()
        if state.isOpen, panel.parent !== window { window.addChildWindow(panel, ordered: .above) }
    }

    func reposition() {
        guard let window else { return }
        let frame = window.frame
        let markSize = Self.markSize(for: window.screen)
        if state.markSize != markSize { state.markSize = markSize }
        let origin = NSPoint(x: frame.minX + Self.inset, y: frame.minY + Self.inset)
        button.setFrame(NSRect(origin: origin, size: NSSize(width: buttonSize, height: buttonSize)), display: true)
        // Closed, it is sized when it next opens: until then each size would only make Naib redraw.
        guard state.isOpen else { return }
        // Above the button, never taller or wider than the window leaves room for.
        let top = frame.maxY - 52
        let bottom = origin.y + buttonSize + Space.s
        let size = NSSize(width: min(Self.panelSize.width, frame.width - Self.inset * 2),
                          height: min(Self.panelSize.height, top - bottom))
        panel.setFrame(NSRect(origin: NSPoint(x: origin.x, y: bottom), size: size), display: true)
    }

    // MARK: - Naib's surface

    /// Called when Naib starts or restarts: its terminal lives in the panel, not a tile.
    func attach(_ session: TerminalSession) {
        self.session = session
        container.show(session.surface)
        session.surface.setOccluded(!state.isOpen)
        if state.isOpen { panel.makeFirstResponder(session.surface) }
    }

    func detach(_ session: TerminalSession) {
        guard self.session === session else { return }
        container.show(nil)
        self.session = nil
    }

    // MARK: - Opening and closing

    func toggle() {
        state.isOpen ? close() : open()
    }

    /// A click outside the panel and its button, except in a sheet (a confirm Naib asked for).
    private func closeOnClickAway(_ event: NSEvent) {
        guard state.isOpen, let clicked = event.window, clicked !== panel, clicked !== button,
              clicked.sheetParent == nil, !keepsOpenForClicks(clicked), !Self.isPanelPopover(clicked) else { return }
        // The click is already taking focus where it landed.
        close(restoreFocus: false)
    }

    /// The plan board opens as a popover off the header; clicks in it belong to the panel.
    private static func isPanelPopover(_ window: NSWindow) -> Bool {
        window.parent is NaibPanel || String(describing: type(of: window)).contains("Popover")
    }

    /// A click anywhere on the panel (its frame and header too) leaves the keyboard in the terminal.
    private func focusOnClickIn(_ event: NSEvent) {
        guard state.isOpen, event.window === panel else { return }
        guard let session else { return }
        if !panel.isKeyWindow { panel.makeKey() }
        if panel.firstResponder !== session.surface, !(panel.firstResponder is NSText) { panel.makeFirstResponder(session.surface) }
    }

    func open() {
        guard let window else { return }
        // The panel is the window's child: with the window hidden it would show nothing.
        // Coming back from the Dock ends by making the window key, which would take the
        // keyboard from the panel; so the panel opens once the window is back.
        if window.isMiniaturized {
            var token: NSObjectProtocol?
            token = NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
                if let token { NotificationCenter.default.removeObserver(token) }
                MainActor.assumeIsolated { self?.open() }
            }
            window.deminiaturize(nil)
            return
        }
        if !window.isVisible { window.makeKeyAndOrderFront(nil) }
        store.reconcileNaibKind()
        startIfNeeded()
        state.isOpen = true
        session?.unread = false
        // Placed first: becoming a child window already shows it.
        reposition()
        if panel.parent !== window { window.addChildWindow(panel, ordered: .above) }
        panel.makeKeyAndOrderFront(nil)
        if let session {
            session.surface.setOccluded(false)
            panel.makeFirstResponder(session.surface)
        }
    }

    func close(restoreFocus: Bool = true) {
        state.isOpen = false
        // A reply that arrived while the panel was open was seen.
        session?.unread = false
        session?.surface.setOccluded(true)
        window?.removeChildWindow(panel)
        panel.orderOut(nil)
        guard restoreFocus, let window else { return }
        window.makeKeyAndOrderFront(nil)
        if let selected = store.selected, selected.surface.window === window { window.makeFirstResponder(selected.surface) }
    }

    /// Starts Naib when it isn't running, on the chosen CLI and model (the CLI's default unless picked).
    private func startIfNeeded() {
        let starting = store.naib.map { $0.isExitedProcess } ?? true
        state.notice = nil
        store.startNaib()
        if store.naibIsAway {
            if starting, let brain = store.brain, !brain.session.isLive { state.notice = BrainWords.unreachable(brain.status) }
            return
        }
        if starting {
            let kind = SessionStore.naibKind
            watchStart(kind: kind, name: SessionStore.naibModel(for: kind))
        }
    }

    /// A model picked in the header's menu: Naib restarts on it.
    private func chooseModel(_ name: String?, of kind: SessionKind) {
        state.notice = nil
        store.chooseNaibModel(name, for: kind)
        guard !store.naibIsAway else { return }
        watchStart(kind: kind, name: name)
    }

    /// A model the CLI won't run, or a CLI that isn't there, would otherwise leave "Not running".
    /// Within a few seconds of a start, Naib that is gone or has exited is closed, its model
    /// forgotten, and the header says why; its Start button and menu try again.
    private func watchStart(kind: SessionKind, name: String?) {
        startWatch?.cancel()
        let began = Date()
        startWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                // The user switched CLI or model since: another watch or no watch applies.
                guard SessionStore.naibKind == kind, SessionStore.naibModel(for: kind) == name else { return }
                let naib = store.naib
                let exited = naib.map { $0.isExitedProcess || { if case .failed = $0.state { return true } else { return false } }($0) }
                switch NaibOnboarding.startVerdict(exited: exited, launching: store.naibStarting || store.launchingCount > 0,
                                                        elapsed: Date().timeIntervalSince(began)) {
                case .waiting: continue
                case .started: return
                case .failed:
                    if let naib { store.close(naib) }
                    SessionStore.forgetNaibModel(for: kind)
                    let title = SessionStore.naibModels(for: kind).first { $0.name == name }?.title ?? name ?? "its default model"
                    state.notice = NaibOnboarding.failureMessage(kind: kind, modelTitle: title)
                    return
                }
            }
        }
    }
}

/// Borderless, but takes the keyboard: you type into Naib's terminal here.
final class NaibPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Holds one terminal surface at a time, sized to fill it, with corners that follow the panel's.
private final class SurfaceContainer: NSView {
    private var surface: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Radius.row
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        // Agents' own colours are made for a dark terminal, also by day.
        appearance = NSAppearance(named: .darkAqua)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func show(_ surface: NSView?) {
        guard surface !== self.surface else { return }
        self.surface?.removeFromSuperview()
        self.surface = surface
        if let surface {
            surface.removeFromSuperview()
            addSubview(surface)
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        if let surface, surface.frame != bounds { surface.frame = bounds }
    }
}

extension TerminalSession {
    var isExitedProcess: Bool {
        if case .exited = state { return true }
        return false
    }
}

// MARK: - Views

/// The round button: the Sandtrout mark, moving with what Naib is doing.
private struct NaibButton: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var dock: NaibDock.State
    let toggle: () -> Void
    @State private var hovering = false
    @AppStorage(SessionStore.naibKindKey, store: SessionStore.naibDefaults) private var chosen: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Nil until a CLI is chosen; one running from before there was a choice counts.
    private var kind: SessionKind? { store.naib?.kind ?? SessionStore.naibKind }

    var body: some View {
        Button(action: toggle) {
            NaibMark(naib: store.naib, isOpen: dock.isOpen)
                .frame(width: dock.markSize, height: dock.markSize)
                .scaleEffect(hovering || dock.isOpen ? 1.08 : 1)
                .animation(Motion.animation(reduceMotion, Motion.quick), value: hovering || dock.isOpen)
                .overlay(alignment: .topTrailing) {
                    if let naib = store.naib {
                        NaibDot(session: naib)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let kind { CLIBadge(kind: kind) }
                }
                // Phone Mode: Naib is answering for the user.
                .overlay {
                    if store.isPhoneModeOn {
                        Circle().strokeBorder(Palette.attention, lineWidth: Size.hairline * 2)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if store.isPhoneModeOn { PhoneBadge() }
                }
                .frame(width: dock.markSize + Space.s, height: dock.markSize + Space.s)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help((store.isPhoneModeOn ? "Phone Mode on: Naib answers makers for you. " : "")
              + (dock.isOpen ? "Hide Naib (⌃⌘O)" : "Naib\(kind.map { " (\($0.displayName))" } ?? ""): start makers, arrange the window, close terminals (⌃⌘O)"))
        .accessibilityLabel(dock.isOpen ? "Hide Naib" : "Open Naib")
    }
}

/// The mark, moving with Naib's own state. It grows slightly when Naib is blocked on
/// you, or has replied while its panel was closed.
private struct NaibMark: View {
    let naib: TerminalSession?
    let isOpen: Bool

    var body: some View {
        if let naib {
            Live(session: naib, isOpen: isOpen)
        } else {
            KuronamiMark(mood: .resting)
        }
    }

    private struct Live: View {
        @ObservedObject var session: TerminalSession
        let isOpen: Bool

        var body: some View { KuronamiMark(mood: KuronamiMark.naibMood(session.state, unread: session.unread, isOpen: isOpen)) }
    }
}

/// Which CLI runs Naib: its logo in its own color, tucked into the mark's corner.
private struct CLIBadge: View {
    let kind: SessionKind

    var body: some View {
        KindMark(kind: kind, font: Typeface.micro, size: Size.markBadge - 4)
            .foregroundStyle(kind.tint)
            .frame(width: Size.markBadge, height: Size.markBadge)
            .background(Tone.deep, in: Circle())
            .overlay(Circle().strokeBorder(Tone.hairline, lineWidth: Size.hairline))
            .accessibilityHidden(true)
    }
}

/// Phone Mode is on: a phone in gold, in the corner opposite the CLI badge.
private struct PhoneBadge: View {
    var body: some View {
        Image(systemName: "iphone")
            .font(Typeface.micro.weight(.bold))
            .foregroundStyle(Tone.deep)
            .frame(width: Size.markBadge, height: Size.markBadge)
            .background(Palette.attention, in: Circle())
            .accessibilityLabel("Phone Mode on")
    }
}

/// Failure is the one state the mark's motion doesn't say.
private struct NaibDot: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        if case .failed = session.state { StatusDot(state: session.state) }
    }
}

/// The panel's title row: what Naib is doing, which CLI runs it, and the fold button.
private struct NaibHeader: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var dock: NaibDock.State
    let collapse: () -> Void
    let start: () -> Void
    let chooseModel: (String?, SessionKind) -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            if let naib = store.naib {
                NaibTitle(session: naib)
            } else {
                Text("Naib").font(Typeface.headline).foregroundStyle(Tone.text)
                if store.launchingCount == 0, let notice = dock.notice {
                    Text(notice).font(Typeface.caption.weight(.medium)).foregroundStyle(Palette.attention)
                        .lineLimit(2).truncationMode(.tail).help(notice)
                } else {
                    Text(store.launchingCount > 0 ? "Starting…" : "Not running").font(Typeface.caption).foregroundStyle(Tone.faint)
                }
                if store.launchingCount == 0 {
                    Button("Start", action: start).buttonStyle(.secondaryAction)
                }
            }
            Spacer(minLength: 0)
            LinkChip(link: store.link, store: store)
            NaibPlanChip(plan: store.naibPlanNow, store: store)
            NaibCLIMenu(store: store, chooseModel: chooseModel)
            IconButton(symbol: "chevron.down", help: "Hide Naib", action: collapse)
        }
        .padding(.leading, Space.l).padding(.trailing, Space.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The CLI and model menu. It shows the CLI that was chosen, not the one still running: while a
/// switch or launch is in flight the two differ, and a model picked from the running CLI's list
/// would write that CLI back as the choice. It holds the store without observing it, so the
/// menu isn't rebuilt (and dismissed) by every session update; it redraws only when the saved
/// choice changes.
private struct NaibCLIMenu: View {
    let store: SessionStore
    /// Restarts Naib on a model, watching that it starts.
    let chooseModel: (String?, SessionKind) -> Void
    /// The saved CLI and model this menu last drew; only a change in it redraws the menu.
    @State private var drawn = ""

    var body: some View {
        let shown = SessionStore.naibKind
        let current = SessionStore.naibModel(for: shown)
        let _ = drawn
        Menu {
            ForEach(SessionStore.naibChoices) { kind in
                Button {
                    store.switchNaib(to: kind)
                } label: {
                    if kind == shown { Label(kind.displayName, systemImage: "checkmark") } else { Text(kind.displayName) }
                }
            }
            Section("Model") {
                ForEach(SessionStore.naibModels(for: shown)) { model in
                    Button {
                        chooseModel(model.name, shown)
                    } label: {
                        if model.name == current { Label(model.title, systemImage: "checkmark") } else { Text(model.title) }
                    }
                }
            }
        } label: {
            Text(shown.displayName)
                .font(Typeface.caption.weight(.medium))
                .foregroundStyle(shown.tint)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Which maker and model run Naib. Switching restarts it.")
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: SessionStore.naibDefaults)) { _ in
            let kind = SessionStore.naibKind
            let saved = "\(kind.rawValue)|\(SessionStore.naibModel(for: kind) ?? "")"
            if saved != drawn { drawn = saved }
        }
    }
}

private struct NaibTitle: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        StatusDot(state: session.state)
        Text("Naib").font(Typeface.headline).foregroundStyle(Tone.text)
        Text(line).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).truncationMode(.tail)
    }

    private var line: String {
        switch session.state {
        case .working: return session.activity ?? "Working"
        case .idle:
            let model = session.spec.options?.model
            let title = model.map { name in SessionStore.naibModels(for: session.kind).first { $0.name == name }?.title ?? name }
            return [title, "Full access"].compactMap { $0 }.joined(separator: " · ")
        default: return session.state.phrase
        }
    }
}
