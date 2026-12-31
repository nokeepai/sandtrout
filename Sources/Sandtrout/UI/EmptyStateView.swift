import Combine
import SwiftUI

/// The canvas before anything is running: the mark, one sentence, what was closed last, the ways to
/// start, and on a first run a short checklist until the first agent has started.
struct EmptyStateView: View {
    /// Fixed facts for previews; nil reads them from this Mac.
    var preview: FirstRun.Facts? = nil
    @ObservedObject private var installed = InstalledAgents.shared
    @AppStorage(FirstRun.startedKey) private var agentStarted = false
    @State private var signedIn: Set<SessionKind> = []
    @StateObject private var closed = LastClosed()

    private static let column: CGFloat = 440

    private var facts: FirstRun.Facts {
        preview ?? FirstRun.Facts(installed: installed.kinds, signedIn: signedIn, agentStarted: agentStarted)
    }

    var body: some View {
        let firstRun = !FirstRun.isComplete(facts)
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: Space.xxl) {
                    VStack(spacing: Space.m) {
                        WaveMark().frame(width: 88, height: 88)
                        Text(firstRun ? "Set up your first maker" : "No makers running")
                            .font(Typeface.display).tracking(-0.8).accessibilityAddTraits(.isHeader)
                        Text(firstRun
                             ? "It takes three steps. Then your makers work side by side here, each in its own terminal."
                             : closed.specs.isEmpty
                             ? "Start one below, or ask Naib in the corner to start a few."
                             : "Reopen one you closed, or start a new one.")
                            .font(Typeface.body)
                            .foregroundStyle(Tone.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: Self.column)
                    ways(firstRun: firstRun, isWide: geometry.size.width >= 2 * Self.column + 3 * Space.xl)
                    HStack(spacing: Space.l) {
                        CanvasAction(keys: "⌘N", title: "New terminal", action: #selector(AppDelegate.newSession(_:)))
                        CanvasAction(keys: "⌘P", title: "Go to…", action: #selector(AppDelegate.showSwitcher(_:)))
                        // Nothing waits on an empty canvas; the key is worth knowing for later.
                        CanvasAction(keys: "⌘J", title: "Next waiting")
                    }
                }
                .padding(Space.xl)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height)
            }
            .scrollIndicators(.never)
        }
        // No fill of its own: it sits on the canvas, which carries the theme.
        .foregroundStyle(Tone.text)
        .onAppear {
            guard preview == nil, !agentStarted else { return }
            installed.refresh()
            signedIn = Set(FirstRun.agentKinds.filter { kind in
                AccountStore.shared.accounts(for: kind).first.flatMap(AccountStore.signedInEmail) != nil
            })
        }
    }

    /// What comes first, the steps of a first run or what was closed last, then the ways to start: side
    /// by side where there is room.
    @ViewBuilder private func ways(firstRun: Bool, isWide: Bool) -> some View {
        let layout = isWide ? AnyLayout(HStackLayout(alignment: .top, spacing: Space.xl)) : AnyLayout(VStackLayout(spacing: Space.xl))
        layout {
            if firstRun {
                VStack(spacing: Space.xl) {
                    FirstRunChecklist(facts: facts)
                    closedLast
                }
                .frame(maxWidth: Self.column)
            } else {
                closedLast
            }
            pane(!firstRun && closed.specs.isEmpty ? nil : "Start new") {
                ForEach(SessionKind.allCases) { StartRow(kind: $0) }
            }
        }
    }

    @ViewBuilder private var closedLast: some View {
        if !closed.specs.isEmpty {
            pane("Closed last") {
                ForEach(closed.specs) { spec in ClosedRow(spec: spec) { closed.store?.reopen(spec) } }
            }
        }
    }

    private func pane<Rows: View>(_ title: String?, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title { SectionHeader(title).padding(.horizontal, Space.m).padding(.vertical, Space.s) }
            rows()
        }
        .padding(Space.xs)
        .glass()
        .frame(maxWidth: Self.column)
    }
}

/// The few agents closed last. Its own model, so the empty canvas, which stays around hidden, isn't
/// drawn again at every change in the store.
@MainActor
private final class LastClosed: ObservableObject {
    @Published private(set) var specs: [LaunchSpec] = []
    private(set) weak var store: SessionStore?
    private var subscription: AnyCancellable?

    init() {
        store = TerminalSessionFactory.store
        subscription = store?.$recentlyClosed
            .map { Array($0.prefix(4)) }
            .removeDuplicates { $0.map(\.id) == $1.map(\.id) }
            .sink { [weak self] in self?.specs = $0 }
    }
}

/// Install, sign in, start: each step with its own action until it is done.
private struct FirstRunChecklist: View {
    let facts: FirstRun.Facts

    var body: some View {
        let steps = FirstRun.steps(facts)
        let current = steps.first { !$0.done }?.id
        VStack(alignment: .leading, spacing: Space.l) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Image(systemName: step.done ? "checkmark.circle.fill" : "\(index + 1).circle")
                        .font(Typeface.body)
                        .foregroundStyle(step.done ? Palette.running : step.id == current ? Tone.text : Tone.faint)
                        .accessibilityLabel(step.done ? "Done" : "Step \(index + 1)")
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(step.title)
                            .font(Typeface.headline)
                            .foregroundStyle(step.done ? Tone.muted : Tone.text)
                        Text(step.detail)
                            .font(Typeface.callout)
                            .foregroundStyle(Tone.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Space.xs)
                    if step.id == current { action(for: step.id) }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(Space.l)
        .glass()
    }

    @ViewBuilder private func action(for step: FirstRun.StepID) -> some View {
        switch step {
        case .install:
            Menu("Install…") {
                ForEach(FirstRun.agentKinds) { kind in
                    Button(kind.displayName) { if let page = kind.installPage { NSWorkspace.shared.open(page) } }
                }
                Divider()
                Button("Check again") { InstalledAgents.shared.refresh() }
            }
            .menuStyle(.button)
            .buttonStyle(.primaryAction)
            .fixedSize()
            .help("Opens the maker's install instructions in your browser")
        case .signIn:
            Button("Sign in") { signIn() }
                .buttonStyle(.primaryAction)
                .help("Opens a terminal running the maker's own sign-in")
        case .start:
            EmptyView()
        }
    }

    /// The first installed agent whose sign-in Sandtrout can see.
    private func signIn() {
        let kind = FirstRun.agentKinds.first { facts.installed?.contains($0) == true && $0.canTellSignIn } ?? .claude
        guard let account = AccountStore.shared.accounts(for: kind).first else { return }
        TerminalSessionFactory.store?.signIn(account)
    }
}

private struct StartRow: View {
    let kind: SessionKind
    @State private var hovering = false

    private var shortcut: String? {
        switch kind {
        case .claude: return "⇧⌘C"
        case .codex: return "⇧⌘X"
        case .agy: return "⇧⌘A"
        case .shell: return "⌘T"
        case .browser: return "⇧⌘B"
        case .server: return nil
        }
    }

    var body: some View {
        Button {
            NSApp.sendAction(#selector(AppDelegate.newSessionOfKind(_:)), to: nil, from: KindSender(kind: kind))
        } label: {
            HStack(spacing: Space.m) {
                AgentAvatar(kind: kind)
                Text(kind.displayName).font(Typeface.body)
                Spacer()
                if let shortcut { KeyboardHint(keys: shortcut) }
            }
            .padding(.horizontal, Space.m)
            .frame(height: 40)
            .background(hovering ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFade())
        .onHover { hovering = $0 }
        .accessibilityLabel("Start \(kind.displayName)")
    }
}

/// The canvas while sessions exist but none is showing on it.
struct NothingOnCanvasView: View {
    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "rectangle.dashed").font(Typeface.title.weight(.light)).foregroundStyle(Tone.faint)
            Text("No terminals are showing").font(Typeface.title).foregroundStyle(Tone.text)
            Text("Pick one in the sidebar to bring it back. Yours are parked on the shelf, exited, or in their own windows.")
                .font(Typeface.callout).foregroundStyle(Tone.muted)
                .multilineTextAlignment(.center).frame(maxWidth: 340)
            HStack(spacing: Space.l) {
                CanvasAction(keys: "⌘P", title: "Go to…", action: #selector(AppDelegate.showSwitcher(_:)))
                CanvasAction(keys: "⌘N", title: "New terminal", action: #selector(AppDelegate.newSession(_:)))
            }
        }
        .padding(Space.xl)
        .glass()
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// The canvas while saved sessions are on their way back.
private struct RestoringView: View {
    @State private var isSlow = false

    var body: some View {
        VStack(spacing: Space.m) {
            if isSlow {
                ProgressView().controlSize(.small)
                Text("Bringing your terminals back…").font(Typeface.body).foregroundStyle(Tone.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        // Most launches are quicker than this; a message that only flashes is worse than none.
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { isSlow = true }
        }
    }
}

/// A key and what it does. With an action it can be clicked too.
private struct CanvasAction: View {
    let keys: String
    let title: String
    var action: Selector?
    @State private var hovering = false

    var body: some View {
        if let action {
            Button { NSApp.sendAction(action, to: nil, from: nil) } label: { label }
                .buttonStyle(PressFade())
                .onHover { hovering = $0 }
                .accessibilityLabel(title)
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: Space.xs + Space.xxs) {
            KeyboardHint(keys: keys)
            Text(title).font(Typeface.caption).foregroundStyle(hovering ? Tone.text : Tone.muted).fixedSize()
        }
        .padding(.vertical, Space.xs)
        .contentShape(Rectangle())
    }
}

/// A plain button that answers the press at once.
struct PressFade: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Carries a kind through the responder chain from SwiftUI buttons.
final class KindSender: NSObject {
    let kind: SessionKind
    init(kind: SessionKind) { self.kind = kind }
}

@MainActor
enum NSHostingViewFactory {
    static func emptyState() -> NSView {
        let view = NSHostingView(rootView: EmptyStateView())
        view.autoresizingMask = [.width, .height]
        return view
    }

    static func restoring() -> NSView {
        let view = NSHostingView(rootView: RestoringView())
        view.autoresizingMask = [.width, .height]
        return view
    }

    static func nothingOnCanvas() -> NSView {
        let view = NSHostingView(rootView: NothingOnCanvasView())
        view.autoresizingMask = [.width, .height]
        return view
    }
}
