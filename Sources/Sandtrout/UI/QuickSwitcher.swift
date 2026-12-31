import AppKit
import Combine
import SwiftUI

struct SwitcherItem: Identifiable {
    enum Kind { case session(TerminalSession), message(TerminalSession, String), action(() -> Void) }
    let id: String
    let title: String
    let subtitle: String?
    let symbol: String
    let tint: Color
    let kind: Kind
    var group = "Actions"
    /// Drawn as this kind's mark (an agent's logo) instead of `symbol`.
    var mark: SessionKind?
    /// Shown with the reason as its subtitle, and does nothing.
    var isOff = false
}

/// ⌘P: jump to a terminal, run an action, or "@label message" to message a terminal.
@MainActor
enum SwitcherModel {
    /// Runs on every keystroke, so it only reads memory: `projectActions` (the selected
    /// terminal's) take git and files to find, and are looked up once per opening.
    /// `serverClosed`: the service's closed agents, also looked up once.
    static func items(query raw: String, store: SessionStore, projectActions: [ProjectAction], serverClosed: [ClosedAgent] = [],
                      quickCreate: @escaping (SessionKind) -> Void) -> [SwitcherItem] {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message = messageItem(query, store: store) { return [message] }
        let commandOnly = query.hasPrefix(">")
        let search = commandOnly ? String(query.dropFirst()).trimmingCharacters(in: .whitespaces) : query
        let candidates: [TerminalSession] = commandOnly ? [] : store.sessions.filter { !$0.spec.isSubagent }
        let ranked: [(session: TerminalSession, score: Int, index: Int)] = candidates.enumerated()
            .map { index, session in (session: session, score: score(search, session), index: index) }
            .filter { $0.score > 0 }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.index < $1.index
            }
        let sessions = search.isEmpty ? byNeed(ranked.map(\.session), front: store.selectedID) : ranked.map { item($0.session, group: "Terminals") }
        guard !query.hasPrefix("@") else { return sessions }
        let found = actions(search, store: store, projectActions: projectActions, serverClosed: serverClosed, quickCreate: quickCreate)
        // A terminal that only happens to have the letters somewhere doesn't come before the action
        // whose name was typed.
        let bestAction = search.isEmpty ? 0 : found.first.map { actionScore(search, $0) } ?? 0
        return bestAction > (ranked.first?.score ?? 0) ? found + sessions : sessions + found
    }

    /// Before anything is typed: who waits for the user, the longest first, then the rest as in the
    /// sidebar. The terminal already in front comes last, so Return always goes somewhere.
    private static func byNeed(_ sessions: [TerminalSession], front: UUID?) -> [SwitcherItem] {
        let waiting = sessions.filter(\.needsUserAttention).sorted { $0.stateChangedAt < $1.stateChangedAt }
        let rest = sessions.filter { !$0.needsUserAttention }
        return waiting.map { item($0, group: "Needs you") }
            + (rest.filter { $0.id != front } + rest.filter { $0.id == front }).map { item($0, group: "Terminals") }
    }

    private static func item(_ session: TerminalSession, group: String) -> SwitcherItem {
        SwitcherItem(id: session.id.uuidString, title: session.label,
                     subtitle: [session.statusWord, session.summary ?? shortPath(session.spec.cwd)].joined(separator: " · "),
                     symbol: session.kind.symbol, tint: session.kind.tint, kind: .session(session), group: group, mark: session.kind)
    }

    private static func actionScore(_ query: String, _ item: SwitcherItem) -> Int {
        fuzzyScore(query.hasPrefix("#") ? String(query.dropFirst()) : query, item.title)
    }

    /// Each group once, in the order of its best match, so a heading never comes twice.
    private static func grouped(_ items: [SwitcherItem]) -> [SwitcherItem] {
        var order: [String] = []
        for item in items where !order.contains(item.group) { order.append(item.group) }
        let groups = Dictionary(grouping: items, by: \.group)
        return order.flatMap { groups[$0] ?? [] }
    }

    private static func messageItem(_ query: String, store: SessionStore) -> SwitcherItem? {
        guard query.hasPrefix("@") || query.hasPrefix("#"), let space = query.firstIndex(of: " ") else { return nil }
        let label = String(query[..<space])
        let text = query[space...].trimmingCharacters(in: .whitespaces)
        if !text.isEmpty, label.hasPrefix("#"), let group = store.group(named: label) {
            return SwitcherItem(id: "msg", title: "Send to everyone in \(group.name)", subtitle: text, symbol: "paperplane.fill",
                                tint: Palette.accent, kind: .action { store.sayToGroup(group.id, text) }, group: "Message")
        }
        guard !text.isEmpty, let target = store.find(label) else { return nil }
        return SwitcherItem(id: "msg", title: "Send to \(target.label)", subtitle: text, symbol: "paperplane.fill",
                            tint: Palette.accent, kind: .message(target, text), group: "Message")
    }

    private static func actions(_ query: String, store: SessionStore, projectActions: [ProjectAction], serverClosed: [ClosedAgent],
                                quickCreate: @escaping (SessionKind) -> Void) -> [SwitcherItem] {
        func send(_ selector: Selector) -> () -> Void { { NSApp.sendAction(selector, to: nil, from: nil) } }
        var all: [SwitcherItem] = []
        if let session = store.selected {
            if session.kind.isAgent {
                all.append(SwitcherItem(id: "review", title: "Review changes", subtitle: "See the diff, comment on it, commit it", symbol: "plus.forwardslash.minus",
                                        tint: Tone.muted, kind: .action(send(#selector(AppDelegate.reviewSelected(_:))))))
                all.append(SwitcherItem(id: "activity", title: "Show maker activity", subtitle: "Messages, queue and timeline (⌥⌘A)",
                                        symbol: "bubble.left", tint: Tone.muted, kind: .action(send(#selector(AppDelegate.showAgentActivity(_:))))))
            }
            if session.kind.isAgent { all += stopItems(session, store: store) }
            if session.kind == .claude, session.spec.agentSessionId != nil {
                all.append(SwitcherItem(id: "fork", title: "Fork conversation", subtitle: "A new maker continues from here",
                                        symbol: "arrow.triangle.branch", tint: Tone.muted, kind: .action { _ = store.fork(session) }))
            }
            if session.kind != .browser {
                all.append(SwitcherItem(id: "editor", title: "Open in \(Editors.preferred?.name ?? "editor")", subtitle: shortPath(session.spec.workPath),
                                        symbol: "chevron.left.forwardslash.chevron.right", tint: Tone.muted,
                                        kind: .action { Editors.open(workOf: session) }))
            }
            all += projectActions.map { action in
                SwitcherItem(id: "run-" + action.id, title: "Run \(action.name)", subtitle: action.command, symbol: action.symbol,
                             tint: Tone.muted, kind: .action { store.run(action, for: session) }, group: "Project")
            }
        }
        if store.sessions.contains(where: { $0.kind.isAgent && !$0.isNaib }) {
            all.append(SwitcherItem(id: "standup", title: "Standup", subtitle: "Every maker: state, progress, blockers, cost (⌥⌘J)",
                                    symbol: "list.bullet.rectangle", tint: Tone.muted,
                                    kind: .action(send(#selector(AppDelegate.showStandup(_:))))))
        }
        all.append(SwitcherItem(id: "scheduled-tasks", title: "Scheduled tasks", subtitle: "Write a task in plain words; it runs on your server",
                                symbol: "clock", tint: Tone.muted, kind: .action { ScheduledTasksController.shared.show(nil) }))
        all += store.liveGroups.map { group in
            SwitcherItem(id: "group-\(group.id)", title: "Open ring \(group.name)", subtitle: store.phase(of: group).text,
                         symbol: "rectangle.stack", tint: Tone.muted, kind: .action { store.open(group) }, group: "Rings")
        }
        // Only for who looks for them: every group would add a row.
        if !query.isEmpty { all += store.liveGroups.filter { $0.isOnBrain == true }.map { pauseItem($0, store: store) } }
        all += SessionKind.allCases.filter { $0 != .server }.map { kind in
            SwitcherItem(id: "new-\(kind.rawValue)", title: "New \(kind.displayName)", subtitle: "In the current folder",
                         symbol: kind.symbol, tint: kind.tint, kind: .action { quickCreate(kind) }, group: "Create", mark: kind)
        }
        all += store.recentlyClosed.prefix(5).map { spec in
            SwitcherItem(id: "reopen-\(spec.id)", title: "Reopen \(spec.label)", subtitle: spec.summary ?? shortPath(spec.cwd),
                         symbol: "arrow.uturn.backward", tint: spec.kind.tint, kind: .action { store.reopen(spec) }, group: "Create")
        }
        let closed = serverClosed.filter { store.brainSession($0.id) == nil }
        all += (query.isEmpty ? Array(closed.prefix(5)) : closed).map { agent in
            SwitcherItem(id: "reopen-server-\(agent.id)", title: "Reopen \(agent.label)", subtitle: "On your server · " + (agent.firstTask ?? agent.ending(now: Date())),
                         symbol: "arrow.uturn.backward", tint: agent.kind.tint, kind: .action { Task { await store.reopenOnBrain(agent) } }, group: "Create")
        }
        all += LayoutMode.allCases.map { mode in
            SwitcherItem(id: "layout-\(mode.rawValue)", title: "\(mode.title) layout", subtitle: layoutDescription(mode),
                         symbol: mode.symbol, tint: Tone.muted, kind: .action { store.setLayout(mode) }, group: "Arrange")
        }
        all.append(SwitcherItem(id: "even", title: "Even out tiles", subtitle: "Give every tile the same space", symbol: "square.grid.2x2",
                                tint: Tone.muted, kind: .action(send(#selector(AppDelegate.evenOutTiles(_:)))), group: "Arrange"))
        guard !query.isEmpty else { return all }
        let ranked: [(item: SwitcherItem, score: Int, index: Int)] = all.enumerated()
            .map { (item: $0.element, score: actionScore(query, $0.element), index: $0.offset) }
        let matches = ranked.filter { $0.score > 0 }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        return grouped(matches.map { $0.item })
    }

    private static func stopItems(_ session: TerminalSession, store: SessionStore) -> [SwitcherItem] {
        let refusal = store.turnStopRefusal(session)
        let stop = SwitcherItem(id: "stop-turn", title: "Stop turn of \(session.label)", subtitle: refusal ?? "Sends Esc (⌘.)", symbol: "stop.circle",
                                tint: Tone.muted, kind: .action { store.stopTurn(session) }, isOff: refusal != nil)
        guard store.mayForceTurnStop(session) else { return [stop] }
        return [stop, SwitcherItem(id: "force-stop-turn", title: "Force stop turn of \(session.label)", subtitle: TurnStop.forceHelp, symbol: "stop.circle.fill",
                                   tint: Tone.muted, kind: .action { store.stopTurn(session, hard: true) })]
    }

    private static func pauseItem(_ group: SessionGroup, store: SessionStore) -> SwitcherItem {
        let isPaused = group.isPaused == true, refusal = store.pauseChangeRefusal(group)
        return SwitcherItem(id: "pause-\(group.id)", title: (isPaused ? "Continue ring " : "Pause ring ") + group.name,
                            subtitle: refusal ?? store.pauseReason(group).map { "Paused: " + $0 } ?? (isPaused ? GroupPause.continueHelp : GroupPause.help),
                            symbol: isPaused ? "play.circle" : "pause.circle", tint: Tone.muted,
                            kind: .action { store.setPaused(group, !isPaused) }, group: "Rings", isOff: refusal != nil)
    }

    private static func layoutDescription(_ mode: LayoutMode) -> String {
        switch mode {
        case .focus: return "One terminal at a time"
        case .split: return "Your two most recent, side by side"
        case .grid: return "Every live terminal in view"
        }
    }

    private static func score(_ query: String, _ session: TerminalSession) -> Int {
        guard !query.isEmpty else { return 1 + (session.state.needsAttention ? 10 : 0) }
        let q = query.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        let label = fuzzyScore(q, session.label) * 3
        let other = fuzzyScore(q, [(session.summary ?? ""), session.spec.cwd, session.kind.rawValue].joined(separator: " ").lowercased())
        return max(label, other)
    }

    /// Subsequence match; consecutive and prefix matches score higher. 0 means no match.
    nonisolated static func fuzzyScore(_ query: String, _ text: String) -> Int {
        guard !query.isEmpty else { return 1 }
        let query = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let text = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        if text.hasPrefix(query) { return 100 }
        if text.contains(query) { return 60 }
        var score = 0
        var streak = 0
        var index = text.startIndex
        for char in query {
            guard let found = text[index...].firstIndex(of: char) else { return 0 }
            streak = found == index ? streak + 1 : 0
            let boundary = found == text.startIndex || !text[text.index(before: found)].isLetter
            score += 1 + streak * 2 + (boundary ? 5 : 0)
            index = text.index(after: found)
        }
        return score
    }
}

struct QuickSwitcherView: View {
    let store: SessionStore
    let quickCreate: (SessionKind) -> Void
    let dismiss: () -> Void
    /// The agents at work change the store many times a second; the list follows a few times.
    private let changes: AnyPublisher<Void, Never>
    /// Kept, not worked out in `body`: moving the highlight must not search 50 agents again.
    @State private var results: [SwitcherItem]
    @State private var query = ""
    @State private var selection = 0
    /// Found once per opening, off the main thread; the other rows don't wait for them.
    @State private var projectActions: [ProjectAction] = []
    @State private var serverClosed: [ClosedAgent] = []
    @FocusState private var focused: Bool

    init(store: SessionStore, quickCreate: @escaping (SessionKind) -> Void, dismiss: @escaping () -> Void) {
        self.store = store
        self.quickCreate = quickCreate
        self.dismiss = dismiss
        changes = store.objectWillChange.map { _ in () }
            .throttle(for: .milliseconds(300), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
        _results = State(initialValue: SwitcherModel.items(query: "", store: store, projectActions: [], quickCreate: quickCreate))
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            resultList
            footer
        }
        .frame(width: 600)
        .foregroundStyle(Tone.text)
        .floatingSurface(cornerRadius: Radius.panel)
        .clipShape(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
        .onAppear { focused = true }
        .task(id: store.selected?.id) { await loadProjectActions() }
        .task { await loadServerClosed() }
        .onChange(of: query) {
            results = items
            selection = 0
        }
        .onReceive(changes) { keepingHighlight(evenFirst: true) {} }
        .onKeyPress(.downArrow) { selection = min(selection + 1, max(results.count - 1, 0)); return .handled }
        .onKeyPress(.upArrow) { selection = max(selection - 1, 0); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private var searchField: some View {
        HStack(spacing: Space.m) {
            Image(systemName: "magnifyingglass")
                .font(Typeface.headline)
                .foregroundStyle(Tone.muted)
                .accessibilityHidden(true)
            TextField("Go to a terminal, run a command, or @name a message", text: $query)
                .textFieldStyle(.plain)
                .font(Typeface.title.weight(.regular))
                .focused($focused)
                .onSubmit { run(selection, in: results) }
                .accessibilityLabel("Search terminals and commands")
        }
        .padding(.horizontal, Space.l)
        .frame(height: 48)
        .well()
        .padding(Space.s)
    }

    private var resultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if results.isEmpty {
                        EmptyMessage(symbol: "magnifyingglass", title: "No matches",
                                     detail: "Try a maker's name, a folder or an action such as \"new\".")
                    }
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        if index == 0 || results[index - 1].group != item.group {
                            SectionHeader(item.group)
                                .padding(.horizontal, Space.m)
                                .padding(.top, index == 0 ? Space.xs : Space.l)
                                .padding(.bottom, Space.xs)
                        }
                        Button { run(index, in: results) } label: {
                            SwitcherRow(item: item, selected: index == selection)
                        }
                        .buttonStyle(GlowPressStyle())
                        .id(item.id)
                    }
                }
                .padding(.horizontal, Space.s)
                .padding(.bottom, Space.s)
            }
            .scrollIndicators(.never)
            .onChange(of: selection) {
                if results.indices.contains(selection) { proxy.scrollTo(results[selection].id) }
            }
        }
        // As many rows in view as when each was one line.
        .frame(height: 420)
    }

    private var footer: some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.xs) { KeyboardHint(keys: "↑↓"); Text("Move") }
            HStack(spacing: Space.xs) { KeyboardHint(keys: "↵"); Text("Open") }
            Spacer()
            Text("@name sends a message · > shows only actions")
        }
        .font(Typeface.caption)
        .foregroundStyle(Tone.muted)
        .padding(.horizontal, Space.l + Space.xs)
        .frame(height: Size.barHeight)
    }

    private var items: [SwitcherItem] {
        SwitcherModel.items(query: query, store: store, projectActions: projectActions, serverClosed: serverClosed, quickCreate: quickCreate)
    }

    /// Without the server there are just none here: the sidebar's list says why.
    private func loadServerClosed() async {
        guard case .gave(let json)? = await store.brain?.read(.closedAgents(query: nil, project: nil)), !Task.isCancelled else { return }
        keepingHighlight { serverClosed = (json["agents"]?.list ?? []).compactMap(ClosedAgent.init) }
    }

    private func loadProjectActions() async {
        let place = store.projectActionsPlace(for: store.selected)
        let found = await Task.detached(priority: .userInitiated) { place.map { SessionStore.projectActions(at: $0.path, root: $0.root) } ?? [] }.value
        guard !Task.isCancelled else { return }
        keepingHighlight { projectActions = found }
    }

    /// New rows land among the others: the highlight stays on the item it was on, so Return still
    /// runs what it would have. The first row gives way to a better match that was still being
    /// looked up, but not to an agent that changed just before Return.
    private func keepingHighlight(evenFirst: Bool = false, _ change: () -> Void) {
        let highlighted = results.indices.contains(selection) ? results[selection].id : nil
        change()
        results = items
        if evenFirst || selection > 0, let index = results.firstIndex(where: { $0.id == highlighted }) { selection = index }
        selection = min(selection, max(results.count - 1, 0))
    }

    private func run(_ index: Int, in current: [SwitcherItem]) {
        guard current.indices.contains(index) else { return }
        guard !current[index].isOff else { NSSound.beep(); return }
        dismiss()
        switch current[index].kind {
        case .session(let session): store.select(session)
        case .message(let session, let text):
            if let delivery = session.sendFollowUp(text, now: false), !delivery.accepted {
                store.lastError = UserFacingError(headline: "Your message was not sent",
                                                  detail: "@\(session.label) has stopped. Restart it, then send this again:\n\n\(text)")
            }
        case .action(let action): action()
        }
    }
}

/// One result. The pointer lights it without moving the highlight, so Return still runs the row
/// the arrows are on.
private struct SwitcherRow: View {
    let item: SwitcherItem
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Space.m) {
            Group {
                if let mark = item.mark { KindMark(kind: mark, font: Typeface.body) } else { Image(systemName: item.symbol).font(Typeface.body) }
            }
            .foregroundStyle(item.tint)
            .frame(width: Size.avatar)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(Typeface.headline).foregroundStyle(Tone.text)
                if let subtitle = item.subtitle {
                    Text(subtitle).font(Typeface.caption).foregroundStyle(Tone.muted)
                }
            }
            .lineLimit(1)
            Spacer(minLength: Space.s)
            if case .session(let session) = item.kind {
                StatusDot(state: session.state)
            }
            if selected, !item.isOff {
                Image(systemName: "return").font(Typeface.caption).foregroundStyle(Tone.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Space.m)
        .frame(height: 40)
        .background(selected ? Tone.raised : hovering ? Tone.surface : .clear,
                    in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .contentShape(Rectangle())
        .opacity(item.isOff ? 0.5 : 1)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// Borderless floating panel that closes when it loses focus.
final class SwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func resignKey() {
        super.resignKey()
        close()
    }
}
