import SwiftUI

/// Agents grouped by project, in creation order so nothing moves under your hand; or, chosen above
/// the list, under what they mean for you: needs you, working, done. Each row says one thing: what the
/// agent is doing, or what it needs from you. Everything else lives in the inspector. The panel behind
/// is drawn by the window; this view's own background is clear.
struct SidebarView: View {
    @ObservedObject var store: SessionStore
    let actions: SessionActions
    @AppStorage(SidebarGrouping.key) private var grouping = SidebarGrouping.project
    @AppStorage(FoldedSections.key) private var folded = FoldedSections()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointer = ListPointer()

    var body: some View {
        let groups = store.sidebarGroups
        VStack(spacing: 0) {
            SidebarTopBar(toggle: actions.toggleSidebar)
            Composer(place: ComposerPlace(store), actions: actions)
                .equatable()
                .padding(.horizontal, Space.s)
                .padding(.bottom, Space.s)
            SidebarNavigation(store: store, agents: (groups.decks.flatMap(\.members) + groups.projects.flatMap(\.agents)).count)
            if store.phoneModeCameBack, let since = store.phoneModeSince {
                PhoneModeReturnedRow(since: since) { store.setPhoneMode(false) }
                    .padding([.horizontal, .top], Space.s)
            }
            list(groups, SidebarHelpers(store: store, actions: actions))
            SidebarFooter(facts: FooterFacts(store), store: store, actions: actions)
                .equatable()
        }
        // The top bar takes the titlebar band itself; the glass behind is the window's.
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(Tone.text)
        .tint(Palette.accent)
    }

    private func list(_ groups: SidebarGroups, _ helpers: SidebarHelpers) -> some View {
        let waiting = store.waitingSessions
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.xs) {
                    if !store.interruptedSessions.isEmpty {
                        InterruptedRow(labels: store.interruptedSessions.map(\.label),
                                       resume: { store.continueInterrupted() }, dismiss: { store.dismissInterrupted() })
                            .padding(.top, Space.s)
                    }
                    if !groups.decks.isEmpty || !groups.projects.isEmpty {
                        GroupingMenu(grouping: $grouping, folded: $folded, projects: groups.projects.map { FoldedSections.project($0.name) })
                    }
                    switch grouping {
                    case .project: byProject(groups, helpers)
                    case .state:
                        // One list across the sections: an agent that changes section keeps its row
                        // and what is open in it.
                        ForEach(SidebarItem.list(groups, helpers: helpers, store: store, folded: folded)) { row($0, groups, helpers) }
                    }
                    others(groups, helpers)
                    ClosedAgents(store: store)
                    if store.sessions.isEmpty {
                        if store.restoration.isUnderWay { returning } else if store.recentlyClosed.isEmpty { empty }
                    }
                }
                .padding(.horizontal, Space.s)
                // Room for the bar below, so that it never covers the last row for good.
                .padding(.bottom, waiting.isEmpty ? Space.l : Space.l + Size.button)
            }
            .scrollIndicators(.never)
            .overlayPreferenceValue(WaitingCards.self) { cards in
                GeometryReader { view in
                    if waiting.contains(where: { !WaitingCards.isInSight(cards[$0.id].map { view[$0] }, height: view.size.height) }) {
                        WaitingBar(count: store.attentionCount, labels: waiting.map(\.label), store: store) {
                            store.selectNextNeedingAttention()
                            // Chosen already, it may still be scrolled away.
                            if let id = store.selectedID { withAnimation(Motion.animation(reduceMotion)) { proxy.scrollTo(id, anchor: .center) } }
                        }
                        .padding([.horizontal, .bottom], Space.s)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
            }
            .onChange(of: store.selectedID) { _, id in
                guard let id else { return }
                withAnimation(Motion.animation(reduceMotion)) { proxy.scrollTo(id) }
            }
            .onHover { pointer.isInside = $0 }
            .onAppear { bring(waiting.first?.id, among: waiting.count, proxy) }
            .onChange(of: waiting.first?.id) { _, id in bring(id, among: waiting.count, proxy) }
        }
    }

    /// Shows the card that needs the user, buttons and all. Never under the pointer, which may be about to click a row.
    private func bring(_ id: UUID?, among count: Int, _ proxy: ScrollViewProxy) {
        guard let id, !pointer.isInside else { return }
        Task { @MainActor in
            // Its question and buttons are laid out first.
            try? await Task.sleep(for: .milliseconds(50))
            // With others out of sight the bar covers the list's end, so not there.
            withAnimation(Motion.animation(reduceMotion)) { proxy.scrollTo(id, anchor: count > 1 ? .center : nil) }
        }
    }

    /// The order ⌘1–9 counts in.
    @ViewBuilder private func byProject(_ groups: SidebarGroups, _ helpers: SidebarHelpers) -> some View {
        if !groups.decks.isEmpty {
            SidebarHeading(title: "Rings", count: groups.decks.count)
            ForEach(groups.decks, id: \.group.id) { deck($0.group, groups, helpers) }
        }
        ForEach(groups.projects, id: \.name) { project in
            let key = FoldedSections.project(project.name)
            let sections = Dictionary(grouping: project.agents) { SidebarSection.of($0, groups, helpers) }
            let asking = sections[.needsYou] ?? []
            SidebarHeading(title: project.name, count: project.agents.count, asking: asking.count,
                           working: sections[.working]?.count ?? 0, fold: fold(key))
            // Folded, it still shows whoever needs the user, and the one on screen.
            let stay = Set(asking.map(\.id))
            ForEach(folded.contains(key) ? project.agents.filter { stay.contains($0.id) || groups.holdsChosen($0, helpers) } : project.agents) {
                agent($0, project: nil, groups, helpers)
            }
        }
    }

    @ViewBuilder private func row(_ item: SidebarItem, _ groups: SidebarGroups, _ helpers: SidebarHelpers) -> some View {
        switch item.kind {
        case .heading(let section, let count):
            SidebarHeading(title: section.rawValue, count: count, fold: section == .needsYou ? nil : fold(section.foldKey))
        case .deck(let group): deck(group, groups, helpers)
        case .agent(let session, let project): agent(session, project: project, groups, helpers)
        }
    }

    private func deck(_ group: SessionGroup, _ groups: SidebarGroups, _ helpers: SidebarHelpers) -> some View {
        GroupDeck(group: group, store: store, actions: actions, helpers: helpers, tree: groups)
    }

    @ViewBuilder private func agent(_ session: TerminalSession, project: String?, _ groups: SidebarGroups, _ helpers: SidebarHelpers) -> some View {
        AgentRow(session: session, store: store, actions: actions, project: project)
            .id(session.id)
            .grouping(session, in: store)
        AgentBelongings(session: session, store: store, actions: actions, helpers: helpers, tree: groups)
    }

    /// What belongs to no agent in the list.
    @ViewBuilder private func others(_ groups: SidebarGroups, _ helpers: SidebarHelpers) -> some View {
        if !helpers.orphans.isEmpty {
            SidebarHeading(title: "Subagents", count: helpers.orphans.count)
            ForEach(helpers.orphans) { child in
                SubagentRow(session: child, tree: helpers, last: true).padding(.horizontal, SidebarMetrics.inset)
            }
            LeaderlessActions(store: store, helpers: helpers.orphans)
        }
        if !groups.looseBrowsers.isEmpty {
            SidebarHeading(title: "Browsers", count: groups.looseBrowsers.count, fold: fold("browsers"))
            ForEach(folded.contains("browsers") ? groups.looseBrowsers.filter { $0.id == store.selectedID } : groups.looseBrowsers) { UtilityRow(session: $0, store: store, actions: actions).id($0.id) }
        }
        if !groups.utilities.isEmpty {
            SidebarHeading(title: "Servers and shells", count: groups.utilities.count, fold: fold("utilities"))
            ForEach(folded.contains("utilities") ? groups.utilities.filter { $0.id == store.selectedID } : groups.utilities) { UtilityRow(session: $0, store: store, actions: actions).id($0.id) }
        }
    }

    private func fold(_ key: String) -> SidebarHeading.Fold {
        SidebarHeading.Fold(isFolded: folded.contains(key)) {
            withAnimation(Motion.animation(reduceMotion, Motion.quick)) { folded.toggle(key) }
        }
    }

    /// After a start, until the first agent of the last run is back. The store doesn't say when the
    /// last one is, so a line that waited for that could stay.
    private var returning: some View {
        HStack(spacing: Space.s) {
            ProgressView().controlSize(.mini)
            Text("Bringing your makers back…").font(Typeface.callout).foregroundStyle(Tone.muted)
        }
        .accessibilityElement(children: .combine)
        .padding(.horizontal, SidebarMetrics.inset)
        .padding(.top, Space.m)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("No makers yet. The ones you start appear here, grouped by project.")
                .font(Typeface.callout)
                .foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button("New terminal…", action: actions.newSession)
                .buttonStyle(.secondaryAction)
                .help("Choose a maker, its folder and its first task (⌘N)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SidebarMetrics.inset)
        .padding(.top, Space.l)
    }
}

/// Whether the pointer is over the list. A class, so that it redraws nothing.
private final class ListPointer { var isInside = false }

/// Where the cards are that need the user, for the bar that names them while one is scrolled away.
struct WaitingCards: PreferenceKey {
    static var defaultValue: [UUID: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }

    /// Its lower end, where the buttons are, and enough above it to see whose they are; or a card that fills the list.
    /// Nil for one that isn't drawn: far away, or behind another in a deck.
    static func isInSight(_ card: CGRect?, height: CGFloat) -> Bool {
        guard let card else { return false }
        if card.minY <= 0, card.maxY >= height { return true }
        let shown = min(card.maxY, height) - max(card.minY, 0)
        return card.maxY <= height + 1 && shown >= min(card.height, Size.button * 2) - 1
    }
}

enum SidebarMetrics {
    /// From a row's edge to what is in it. Headings and loose lines take it too, so all line up.
    static let inset: CGFloat = Space.s + Space.xxs
}

// MARK: - Sections

/// What an agent's state means for the user.
enum SidebarSection: String, CaseIterable {
    case needsYou = "Needs you", working = "Working", done = "Done"

    /// By the agent's own state alone. A limit it waits out by itself asks nothing of the user.
    @MainActor init(_ session: TerminalSession) {
        let isBlocked = session.state.needsAttention && !session.waitingOnNaib
        if isBlocked || session.signInNeeded { self = .needsYou; return }
        if session.resumeAt != nil { self = .working; return }
        if session.limitStop != nil { self = .needsYou; return }
        switch session.state {
        case .failed: self = .needsYou
        case .starting, .working, .needsInput: self = .working
        default: self = session.pendingWork() != nil || session.cloudMoveTarget != nil ? .working : .done
        }
    }

    /// With what is under its row: a helper asks from there, so its agent needs the user too.
    @MainActor static func of(_ agent: TerminalSession, _ groups: SidebarGroups, _ helpers: SidebarHelpers) -> SidebarSection {
        let helperAsks = helpers.phases(under: agent.id).contains(.waiting)
            || groups.chromeHelpers(of: agent).contains { $0.state.needsAttention }
        return helperAsks ? .needsYou : SidebarSection(agent)
    }

    var foldKey: String { "state " + rawValue }

    init(_ phase: GroupPhase) {
        switch phase {
        case .needsYou, .failed: self = .needsYou
        case .working, .unheard, .queued: self = .working
        case .done, .ready: self = .done
        }
    }
}

/// One line of the agents' list: a section's heading, a group's deck, or an agent.
private struct SidebarItem: Identifiable {
    enum Kind {
        case heading(SidebarSection, count: Int)
        case deck(SessionGroup)
        case agent(TerminalSession, project: String)
    }

    /// The session's own for an agent: choosing one scrolls to it by that id, far down the list too.
    let id: UUID
    let kind: Kind

    private static let headings = Dictionary(uniqueKeysWithValues: SidebarSection.allCases.map { ($0, UUID()) })

    @MainActor static func list(_ groups: SidebarGroups, helpers: SidebarHelpers, store: SessionStore,
                                folded: FoldedSections) -> [SidebarItem] {
        var rows: [SidebarSection: [SidebarItem]] = [:]
        var counts: [SidebarSection: Int] = [:]
        for deck in groups.decks {
            let section = SidebarSection(store.phase(of: deck.group))
            rows[section, default: []].append(SidebarItem(id: deck.group.id, kind: .deck(deck.group)))
            counts[section, default: 0] += deck.members.count
        }
        for project in groups.projects {
            for agent in project.agents {
                let section = SidebarSection.of(agent, groups, helpers)
                rows[section, default: []].append(SidebarItem(id: agent.id, kind: .agent(agent, project: project.name)))
                counts[section, default: 0] += 1
            }
        }
        return SidebarSection.allCases.flatMap { section -> [SidebarItem] in
            guard let found = rows[section], let id = headings[section] else { return [] }
            let shown = section != .needsYou && folded.contains(section.foldKey) ? found.filter { $0.holdsChosen(groups, helpers) } : found
            return [SidebarItem(id: id, kind: .heading(section, count: counts[section] ?? 0))] + shown
        }
    }
}

private extension SidebarGroups {
    /// What is on screen is this agent, or has its row under it: a browser, a helper of its own or
    /// a helper's helper.
    @MainActor func holdsChosen(_ agent: TerminalSession, _ helpers: SidebarHelpers) -> Bool {
        let chosen = helpers.store.selectedID
        if agent.id == chosen || (browsers(of: agent) + chromeHelpers(of: agent)).contains(where: { $0.id == chosen }) { return true }
        guard let helper = helpers.store.inspectedHelper else { return false }
        return (helpers.children[agent.id] ?? []).contains { child in
            child === helper || (helpers.children[child.id] ?? []).contains { $0 === helper }
        }
    }
}

private extension SidebarItem {
    @MainActor func holdsChosen(_ groups: SidebarGroups, _ helpers: SidebarHelpers) -> Bool {
        switch kind {
        case .heading: return false
        case .agent(let agent, _): return groups.holdsChosen(agent, helpers)
        case .deck(let group):
            return groups.decks.first { $0.group.id == group.id }?.members.contains { groups.holdsChosen($0, helpers) } ?? false
        }
    }
}

/// The headings the user folded, kept from run to run.
private struct FoldedSections: RawRepresentable {
    static let key = "sidebarFolded"
    private var keys: Set<String> = []

    init() {}
    init?(rawValue: String) { keys = Set(rawValue.split(separator: "\n").map(String.init)) }
    var rawValue: String { keys.sorted().joined(separator: "\n") }

    func contains(_ key: String) -> Bool { keys.contains(key) }
    static func project(_ name: String) -> String { "project " + name }

    func containsAll(_ others: [String]) -> Bool { keys.isSuperset(of: others) }
    mutating func set(_ others: [String], folded: Bool) { if folded { keys.formUnion(others) } else { keys.subtract(others) } }
    mutating func toggle(_ key: String) { if keys.remove(key) == nil { keys.insert(key) } }
}

/// What the agents' list is grouped by.
private enum SidebarGrouping: String {
    case project, state
    static let key = "sidebarGrouping"
}

/// The choice, over the agents' list.
private struct GroupingMenu: View {
    @Binding var grouping: SidebarGrouping
    @Binding var folded: FoldedSections
    /// The fold keys of the projects in the list.
    let projects: [String]

    private var title: String { grouping == .project ? "Grouped by project" : "Grouped by state" }

    var body: some View {
        Menu {
            Picker("Group makers", selection: $grouping) {
                Text("Group by project").tag(SidebarGrouping.project)
                Text("Group by state").tag(SidebarGrouping.state)
            }
            .pickerStyle(.inline)
            if grouping == .project, !projects.isEmpty {
                Divider()
                Button("Fold all projects") { folded.set(projects, folded: true) }.disabled(folded.containsAll(projects))
                Button("Unfold all projects") { folded.set(projects, folded: false) }
                    .disabled(!projects.contains(where: folded.contains))
            }
        } label: {
            Text(title).font(Typeface.caption).foregroundStyle(Tone.muted)
        }
        .tint(Tone.muted)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("By project, makers keep their place. By state: needs you, working, done.")
        .accessibilityLabel(title)
        .padding(.horizontal, SidebarMetrics.inset)
        .padding(.top, Space.s)
    }
}

/// A section's name and count, and how many in it need the user. A click folds it, where it can.
private struct SidebarHeading: View {
    struct Fold {
        let isFolded: Bool
        let toggle: () -> Void
    }

    let title: String
    let count: Int
    var asking = 0
    /// Said only while folded: the rows say it themselves otherwise.
    var working = 0
    var fold: Fold?

    var body: some View {
        Group {
            if let fold {
                Button(action: fold.toggle) { words(isFolded: fold.isFolded).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .help(fold.isFolded ? "Show all of \(title)" : "Fold \(title). What needs you, and the one on screen, stay in view.")
                    .accessibilityValue(fold.isFolded ? "Folded" : "Shown")
            } else {
                words(isFolded: nil)
            }
        }
        .padding(.top, Space.s)
    }

    private func words(isFolded: Bool?) -> some View {
        SectionHeader(title) {
            HStack(spacing: Space.s) {
                if asking > 0 { Text(asking == 1 ? "1 needs you" : "\(asking) need you").foregroundStyle(Palette.attention) }
                if isFolded == true, working > 0 { Text("\(working) working").foregroundStyle(Palette.working) }
                Text(String(count)).monospacedDigit()
                if let isFolded {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(isFolded ? 0 : 90)).accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, SidebarMetrics.inset)
        .padding(.vertical, Space.xs)
    }
}

// MARK: - Navigation

/// The terminals, then the places of the app.
private struct SidebarNavigation: View {
    @ObservedObject var store: SessionStore
    let agents: Int
    @AppStorage(SidebarPlace.naibKey) private var showsNaib = true
    @AppStorage(SidebarPlace.pagesKey) private var showsPages = true

    private var places: [SidebarPlace] {
        SidebarPlace.allCases.filter { ($0 != .naib || showsNaib) && ($0 != .pages || showsPages) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            NavigationRow(title: "Workspace", symbol: "square.grid.2x2", value: agents > 0 ? String(agents) : nil,
                          spokenValue: agents == 1 ? "1 maker" : "\(agents) makers", isOpen: store.place == nil) { store.place = nil }
            ForEach(places) { place in
                row(place)
                if place == .pages { PinnedPageRows(store: store) }
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.bottom, Space.xs)
    }

    private func row(_ place: SidebarPlace) -> some View {
        NavigationRow(title: place.title, symbol: place.symbol, isOpen: store.place == place) { place.open(in: store) }
    }
}

private struct NavigationRow: View {
    let title: String
    let symbol: String
    var value: String?
    var spokenValue = ""
    let isOpen: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: symbol).font(Typeface.body).frame(width: Size.avatar).accessibilityHidden(true)
                Text(title).font(Typeface.body.weight(isOpen ? .medium : .regular)).lineLimit(1)
                Spacer(minLength: Space.xs)
                if let value { Text(value).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted) }
            }
            .foregroundStyle(isOpen || hovering ? Tone.text : Tone.muted)
            .padding(.horizontal, SidebarMetrics.inset)
            .frame(minHeight: Size.iconButton)
            .background(isOpen ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(value == nil ? "" : spokenValue)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}

/// What sits under an agent's row: its subagents, its Chrome helpers and its browsers.
struct AgentBelongings: View {
    let session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    let helpers: SidebarHelpers
    let tree: SidebarGroups

    var body: some View {
        HelpersLine(session: session, tree: helpers)
        ForEach(tree.chromeHelpers(of: session)) { helper in
            AgentRow(session: helper, store: store, actions: actions).id(helper.id).padding(.leading, Space.l)
        }
        ForEach(tree.browsers(of: session)) { browser in
            UtilityRow(session: browser, store: store, actions: actions, nested: true).id(browser.id)
        }
    }
}

// MARK: - Rows

/// How many times agent rows ran their body: one integer, read by the test that keeps a store
/// change from redrawing rows it doesn't concern.
@MainActor
enum SidebarRenderCounter {
    static var agentRows = 0
    /// The composer's and the footer's together.
    static var chrome = 0
}

/// What pressing a row does. The session and store rather than a closure over them: a closure is
/// new every time its row redraws, and would rebuild everything `RowChrome` puts around it.
private struct RowPress {
    var session: TerminalSession?
    var store: SessionStore?
    var other: (() -> Void)?

    @MainActor func perform() {
        if let session { store?.choose(session, beside: NSEvent.modifierFlags.contains(.command)) }
        other?()
    }
}

/// The row behind a session: selection fill, hover, click. The spectrum ring while it works, the
/// amber wash while it waits for the user; every other row lies flat on the glass.
private struct RowChrome: ViewModifier {
    let selected: Bool
    var waiting = false
    var live = false
    let press: RowPress
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.row, style: .continuous) }
    private var rowFill: Color { selected ? Tone.raised : hovering ? Tone.surface : .clear }

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, SidebarMetrics.inset)
            .padding(.vertical, SidebarMetrics.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowFill, in: shape)
            .needsYou(waiting)
            .liveRing(live)
            // Inside the ring of a working row, so the chosen one shows there too.
            .overlay(shape.inset(by: live ? Space.xxs : 0).strokeBorder(selected ? Tone.focus : .clear, lineWidth: Size.hairline)
                .allowsHitTesting(false))
            // The halo reaches past its row: under the neighbours' words, not over them.
            .zIndex(live ? -1 : 0)
            .contentShape(shape)
            .onHover { hovering = $0 }
            .onTapGesture { press.perform() }
            // Reached with Tab like a button, when macOS has keyboard navigation on. A click never
            // takes the focus, which belongs to the terminal.
            .focusable(interactions: .activate)
            .focused($focused)
            .focusEffectDisabled()
            .overlay(shape.strokeBorder(focused ? Tone.focus : .clear))
            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                press.perform()
                return .handled
            }
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default) { press.perform() }
    }
}

/// An agent's project and model. The name and state matter more: without room for both the model
/// goes first, then the project. The row's tooltip always has them.
private struct RowFacts: View {
    let project: String?
    let model: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if let project, let model { line(project + " · " + model) }
            if let text = project ?? model { line(text) }
            Color.clear.frame(width: 0, height: 0)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).fixedSize()
    }
}

struct AgentRow: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    /// Shown beside the name where the list is grouped by state, and nil elsewhere.
    var project: String?
    @State private var answerError: String?

    private var isWaiting: Bool { session.state.needsAttention && !session.waitingOnNaib }
    private var isLive: Bool { session.state == .working && session.silence == nil }
    private var selected: Bool { store.selectedID == session.id }

    var body: some View {
        let _ = SidebarRenderCounter.agentRows += 1
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                AgentAvatar(kind: session.kind, dimmed: isExited)
                Text(session.label)
                    .font(Typeface.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let badge = session.cloudBadge { CloudSessionBadge(status: badge) } else { MacLabel(spec: session.spec) }
                if let risk = session.atRisk {
                    // A branch, not a dot: the unread dot beside it differed only by color.
                    Image(systemName: "arrow.triangle.branch")
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(Tone.muted)
                        .help(risk.headline(base: session.spec.baseBranch) + ". Closing it will ask first.")
                        .accessibilityLabel("Has work that isn't merged")
                }
                RowFacts(project: project, model: session.cloudMoveTarget == nil ? session.modelInUse : nil)
                    // Before the spacer, which would otherwise take half of the room there is.
                    .layoutPriority(0.5)
                Spacer(minLength: 0)
                if session.unread {
                    Circle().fill(Tone.text).frame(width: 6, height: 6).accessibilityLabel("Unread")
                }
                if (session.cloudMoveTarget == nil && session.cloudMoveIssue == nil) || session.state.needsAttention {
                    StateLabel(session: session)
                }
            }
            // Asking for something doesn't stop its work, so its state stays what it is.
            if session.isOnBrain, !session.state.needsAttention, let service = store.brain {
                BrainOpenRequests(session: session, service: service)
            }
            Group {
                if let exit = startupExit {
                    StartupExitCard(session: session, reason: exit, restart: { actions.restart(session) })
                } else if session.state.needsAttention {
                    if let screen = startupScreen {
                        Text("Waiting on " + screen).font(Typeface.callout).foregroundStyle(Palette.attention).lineLimit(1)
                    }
                    if let expired = session.expiredRequest {
                        ExpiredRequestNote(expired: expired, compact: true) { store.select(session) }
                    }
                    ApprovalStrip(session: session, store: store, actions: actions, error: answerError, answer: answer)
                } else if session.cloudMoveIssue == nil, let line = detailLine {
                    Text(line.text)
                        .font(line.mono ? Typeface.codeSmall : Typeface.callout)
                        .foregroundStyle(line.color)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                if let issue = session.cloudMoveIssue, session.cloudMoveTarget == nil {
                    CloudMoveNotice(session: session, store: store, issue: issue)
                }
                if session.limitStop != nil || session.signInNeeded { LimitActions(session: session, store: store) }
                badges
                if session.isOnBrain, let service = store.brain { BrainAgentMessages(session: session, service: service) }
                ChromeHelperStrip(session: session, helpers: store.chromeHelpers)
            }
            .padding(.leading, Size.avatar + Space.s)
        }
        .modifier(RowChrome(selected: selected, waiting: isWaiting, live: isLive, press: RowPress(session: session, store: store)))
        .anchorPreference(key: WaitingCards.self, value: .bounds) { [id = session.id, asks = session.needsUserAttention] in asks ? [id: $0] : [:] }
        .contextMenu {
            if session.isChromeHelper { ChromeHelperMenu(session: session) } else { SessionMenu(session: session, actions: actions) }
        }
        .opacity(session.isMinimized ? 0.6 : 1)
        .help(tooltip)
        // Sorted by state (only then is there a project to name), a limit or a sign-in can move the
        // row, and the store says nothing of either.
        .onChange(of: project == nil ? nil : SidebarSection(session)) { before, after in
            if before != nil, after != nil { store.objectWillChange.send() }
        }
        // The buttons on a request of the service have no other way in for VoiceOver.
        .accessibilityElement(children: session.isOnBrain && session.state.needsAttention ? .contain : .combine)
        .accessibilityLabel(session.cloudAwareReadout)
        .accessibilityActions {
            Button("Show maker activity") { actions.showActivity(session) }
            if let issue = session.cloudMoveIssue, session.cloudMoveTarget == nil {
                if !issue.connecting {
                    if let title = issue.signInAction(for: session, in: store) {
                        Button(title) { store.openMoveLogin(session) }
                    }
                    if SessionStore.canOfferMove(session, toCloud: !session.spec.isCloud, connected: CloudAvailability.shared.canMove) {
                        Button("Retry move") { store.requestCloudMove(session, toCloud: !session.spec.isCloud) }
                    }
                }
                Button("Dismiss move notice") { session.cloudMoveIssue = nil }
            }
            if asksPermission, !session.isOnBrain {
                Button(session.pendingPlan != nil ? "Approve plan" : session.asksTrust ? "Trust folder" : "Allow") { answer(.approve) }
                Button(session.pendingPlan != nil ? "Keep planning" : "Deny") { answer(.deny) }
                Button("Show") { store.select(session) }
            }
        }
    }

    /// The row shows Allow and Deny: waiting, and not on a question or a dead start.
    private var asksPermission: Bool {
        session.state.needsAttention && startupExit == nil && (session.pendingQuestion == nil || session.pendingPlan != nil || session.asksTrust)
    }

    private func answer(_ choice: PromptAnswer) {
        let reason = choice == .deny && session.pendingPlan != nil ? "Keep planning; the user wants to refine the plan before you start." : nil
        switch store.pressAnswer(session, choice, reason: reason) {
        case .success: answerError = nil
        case .failure(let failure):
            answerError = failure.description
            store.select(session)
        }
    }

    private var isExited: Bool {
        if case .exited = session.state { return true }
        return false
    }

    /// Before this start of the agent first reached its prompt. Once it has, the startup lines
    /// are gone for good (until a restart).
    private var inStartup: Bool {
        session.kind.isAgent && !store.startupHealth.reachedReady(session.id, startedAt: session.createdAt)
    }

    /// A screen only the user can get it past (trusting the folder, signing in, one Sandtrout
    /// doesn't know), named the way a person would.
    private var startupScreen: String? {
        guard inStartup, case .needsInput(let reason) = session.state, TerminalSession.isUsersOwn(reason) else { return nil }
        if reason == TerminalSession.trustReason { return "folder trust" }
        if reason == TerminalSession.accountReason { return "the account question" }
        if reason.hasPrefix("Sign in to ") { return "sign-in to " + reason.dropFirst("Sign in to ".count) }
        return "a startup screen"
    }

    /// Why it stopped, when it stopped before ever reaching its prompt.
    private var startupExit: String? {
        guard inStartup, case .exited(let why) = store.startupOutcome(session) else { return nil }
        return why
    }

    /// The one line under the name: what it's doing now, else what it last said.
    private var detailLine: (text: String, mono: Bool, color: Color)? {
        if let step = session.cloudMoveStep { return (step, false, Palette.working) }
        switch session.state {
        case .failed(let reason):
            if let resume = session.resumeAt { return (LimitActions.waiting(until: resume), false, Tone.muted) }
            return (session.limitStop?.text() ?? reason, false, Palette.failed)
        case .exited(let code):
            if session.isOnBrain { return ("The maker stopped. Restart it to go on with its conversation.", false, Tone.faint) }
            return (code == 0 ? "The maker quit. Its terminal is still open." : "The maker quit (code \(code)). Its terminal is still open.", false, Tone.faint)
        case .starting:
            if let silence = session.silence { return ("Can't hear it: " + silence.reason, false, Palette.attention) }
            return (session.isWaking ? "Waking…" : "Starting…", false, Tone.faint)
        case .idle, .working:
            if let silence = session.silence { return ("Can't hear it: " + silence.reason, false, Palette.attention) }
            if session.isWindowCut { return (TerminalSession.windowCutText, false, Palette.attention) }
            if let note = session.boxNote { return (note, false, Palette.failed) }
            if let pending = session.pendingWork() { return (pending.detail, false, Palette.working) }
            if session.state == .working, let activity = session.activity { return (activity, true, Tone.muted) }
        default: break
        }
        if let resume = session.resumeAt {
            return (LimitActions.waiting(until: resume), false, Tone.muted)
        }
        if let stop = session.limitStop { return (stop.text(), false, Palette.failed) }
        if let text = session.agentStatus ?? session.summary { return (text, false, Tone.muted) }
        guard session.state == .idle else { return nil }
        return ("Ready for a task", false, Tone.faint)
    }

    @ViewBuilder private var badges: some View {
        let queued = session.queue.count
        let stat: DiffStat? = session.diffStat
        let review: DiffStat? = session.readyForReview && (stat?.files ?? 0) > 0 ? stat : nil
        let racing = store.raceSiblings(of: session).count
        let overlap = session.overlapBadge
        let delegation = session.delegation
        let looping = store.startupHealth.isCrashLooping(session.id, now: Date())
        let onServer = session.workOnServer.flatMap { ($0.facts.changedFiles ?? 0) > 0 ? $0 : nil }
        let tight = session.brainFacts?.tightLimit()
        if tight != nil || onServer != nil || review != nil || queued > 0 || racing > 0 || overlap != nil || delegation != nil || session.isMinimized || looping {
            HStack(spacing: Space.xs) {
                if looping {
                    Tag(text: "Crash-looping", tint: Palette.failed)
                        .help("It keeps stopping: \(store.startupHealth.quickExitCount(session.id, now: Date()))× soon after starting, in the last hour. Read its terminal before you restart it.")
                }
                if session.isMinimized {
                    Tag(text: "Parked").help("It has no tile on screen. Click to bring it back.")
                }
                if let delegation, !session.waitingOnNaib {
                    // Indigo, like any work in progress: vermilion on a chip read as a failure.
                    Tag(text: "Naib", tint: Palette.working).help(delegation.help)
                }
                if let overlap {
                    Tag(text: overlap.title, tint: Palette.attention).help(overlap.detail)
                }
                if racing > 0 {
                    Tag(text: "Racing \(racing + 1)")
                        .help("Started with \(racing) other maker\(racing == 1 ? "" : "s") on the same task. To keep this one's work, right-click it and choose Pick this one.")
                }
                if let review {
                    Button { actions.review(session) } label: {
                        HStack(spacing: Space.xs) {
                            Text("Review")
                            DiffCount(added: review.added, removed: review.removed)
                        }
                        .font(Typeface.micro)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.xxs)
                        .background(Palette.running.opacity(0.12), in: Capsule())
                        .foregroundStyle(Palette.running)
                    }
                    .buttonStyle(.plain)
                    .help("Review \(review.files) changed file\(review.files == 1 ? "" : "s") (⌥⌘R)")
                }
                if let onServer {
                    if session.isOnBrain {
                        Button { actions.review(session) } label: { ServerChanges(work: onServer).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Show changes of @\(session.label)")
                    } else {
                        ServerChanges(work: onServer)
                    }
                }
                if let tight {
                    Tag(text: "\(tight.name) limit \(percentText(tight.usedPercent))", tint: Palette.attention)
                        .help("Its account's limit: " + tight.words())
                }
                if queued > 0 {
                    Button { actions.showActivity(session) } label: {
                        QueuedTag(session: session)
                            .frame(minHeight: Size.iconButton)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show \(queued) queued for @\(session.label)")
                }
            }
        }
    }

    private var tooltip: String {
        var lines = [session.kind.displayName + (session.spec.options?.summary.map { " · " + $0 } ?? "")]
        if let line = detailLine { lines.insert(line.text, at: 0) }
        if let project { lines.append("Project: " + project) }
        if let badge = session.cloudBadge { lines.append(session.cloudMoveStep ?? badge.label) }
        if let issue = session.cloudMoveIssue { lines.append(issue.message) }
        if let model = session.modelInUse { lines.append("Now on: " + model) }
        if let branch = session.git?.branch { lines.append("Branch: " + branch) }
        if let work = session.workOnServer {
            // The clock time: a tooltip's age would stand still.
            lines.append("On the server at \(work.readAt.formatted(date: .omitted, time: .shortened)): " + ServerWork(facts: work.facts, readAt: work.readAt).text(now: work.readAt))
        } else if session.spec.isCloud {
            lines.append("On the server: " + ServerWork.unread)
        }
        let tasks = session.tasks
        if tasks.total > 0 { lines.append("Tasks: \(tasks.done)/\(tasks.total)" + (tasks.current.map { " · " + $0 } ?? "")) }
        if let evidence = session.testEvidence { lines.append(evidence.passed.map { $0 ? "Tests pass" : "Tests fail" } ?? "Tests ran, result unknown") }
        for limit in session.brainFacts?.limits ?? [] { lines.append("Limit, \(limit.name): \(limit.words())") }
        if let cost = session.usage.costUSD, cost > 0 { lines.append(String(format: "Cost: $%.2f", cost)) }
        return lines.joined(separator: "\n")
    }
}

/// A server agent's changed lines, faint and with their age once they aren't from now.
private struct ServerChanges: View {
    let work: ServerWork

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = max(context.date, Date())
            let age = work.age(now: now)
            HStack(spacing: Space.xs) {
                if let stat = work.facts.stat {
                    DiffCount(added: stat.added, removed: stat.removed)
                } else if let files = work.filesText {
                    Text(files).font(Typeface.micro).foregroundStyle(Tone.faint)
                }
                if age != nil {
                    Text(Silence.ago(work.readAt, now: now)).font(Typeface.micro).foregroundStyle(Tone.faint)
                }
            }
            .opacity(age == nil ? 1 : 0.6)
            .help("Changes on the server: " + work.text(now: now))
        }
    }
}

/// An agent that stopped before reaching its prompt: why, its last words, and Restart.
private struct StartupExitCard: View {
    @ObservedObject var session: TerminalSession
    let reason: String
    let restart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Exited: " + reason).font(Typeface.callout).foregroundStyle(Palette.failed).lineLimit(2)
            let tail = lastLines
            if !tail.isEmpty {
                Text(tail.joined(separator: "\n"))
                    .font(Typeface.codeSmall)
                    .foregroundStyle(Tone.faint)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(tail.joined(separator: "\n"))
            }
            Button("Restart", action: restart)
                .buttonStyle(.secondaryAction)
                .help("Start the maker again in this terminal (⌘R)")
        }
        .accessibilityElement(children: .contain)
    }

    /// The screen's last few lines: usually the error that stopped it. Read only while this card
    /// shows, which is only for an agent that exited during startup.
    private var lastLines: [String] {
        Array(session.surface.readViewport().split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(3))
    }
}

/// "Working 4m", "Needs you", "Done 12m": state in words, colored only when it matters.
struct StateLabel: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        // Only the clock ticks; the rest of the row re-renders when the session changes.
        TimelineView(ElapsedSchedule(since: showsTime ? session.stateChangedAt : nil, step: 15)) { context in
            // The words name the state, the glyph shows it by shape; color is never the only cue.
            HStack(spacing: Space.xs) {
                StateGlyph(state: session.silence != nil ? .idle : session.pendingWork() == nil ? session.state : .working, done: isDone, asleep: session.isAsleep)
                Text(text(now: max(context.date, Date())))
                    .font(Typeface.caption.weight(session.state.needsAttention ? .medium : .regular).monospacedDigit())
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
            .fixedSize()
        }
    }

    private var isDone: Bool { session.state == .idle && session.statusWord == "Done" }

    /// The states whose words, in `text(now:)`, say how long.
    private var showsTime: Bool { session.state == .working || session.state == .idle || session.state.needsAttention || session.silence != nil }

    private func text(now: Date) -> String {
        if let silence = session.silence { return "Unknown · " + silence.age(now: now) }
        if let pending = session.pendingWork(now: now) { return "\(pending.label) · \(elapsed(since: pending.since, now: now))" }
        let since = elapsed(since: session.stateChangedAt, now: now)
        switch session.state {
        // Without a time: what is known is when its turn began, not when the waiting did.
        case .working: return session.waitsForItsOwn ? session.statusWord : "Working \(since)"
        case .needsInput: return "\(session.statusWord) \(since)"
        case .idle: return "\(session.statusWord) · \(since)"
        default: return session.statusWord
        }
    }

    private var color: Color {
        if session.silence != nil { return Tone.faint }
        switch session.state {
        case .working, .starting: return Palette.working
        case .needsInput: return session.waitingOnNaib ? Palette.working : Palette.attention
        case .failed: return Palette.failed
        case .idle where session.pendingWork() != nil: return Palette.working
        case .idle where isDone && (session.unread || session.finishedUnseen): return Palette.running
        default: return Tone.faint
        }
    }
}

/// One leaf's piece of the rail: the vertical line down the avatar's column (stopping at the tick
/// on the last leaf) and a short horizontal tick to the leaf.
struct HelperRail: Shape {
    let last: Bool

    func path(in rect: CGRect) -> Path {
        let x = Size.avatar / 2 - Space.xs, mid = rect.midY
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: last ? mid : rect.maxY))
        path.move(to: CGPoint(x: x, y: mid))
        path.addLine(to: CGPoint(x: rect.maxX - Space.xs, y: mid))
        return path
    }
}

/// What an agent is blocked on, with the answer right there. A plan in plan mode is shown as a
/// plan, with approving it as the primary action.
struct ApprovalStrip: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    let error: String?
    let answer: (PromptAnswer) -> Void

    private var asksTrust: Bool { session.asksTrust }

    var body: some View {
        if session.isOnBrain, let service = store.brain {
            BrainAgentRequests(session: session, service: service) { store.openTerminal(session) }
        } else {
            localRequest
        }
    }

    private var localRequest: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let place = session.approvalPlace?.text {
                Text(place)
                    .font(Typeface.micro.monospacedDigit())
                    .foregroundStyle(Palette.attention)
                    .help("This maker has more than one request waiting. The next appears when you answer this one.")
            }
            // A question shows what was asked; only permission requests get Allow / Deny.
            if let question = session.pendingQuestion, session.pendingPlan == nil, !asksTrust {
                QuestionCard(session: session, store: store, question: question)
            } else {
                // The row speaks the request and carries these buttons as its own named actions.
                permissionCard.accessibilityHidden(!session.spec.isSubagent)
            }
        }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let plan = session.pendingPlan {
                Text(planTitle(plan))
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.text)
                    .lineLimit(2)
                ShowMoreButton(title: "Read the plan (\(lineCount(plan)))") { actions.showPlan(session) }
            } else if let request = session.pendingDetail {
                RequestText(request: request, open: Binding(
                    get: { session.openedRequest?.id == request.id },
                    set: { session.openedRequest = $0 ? OpenedRequest(id: request.id) : nil }))
            } else {
                Text(session.pendingRequest ?? session.state.detail ?? "Waiting for you")
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
                // Read off the agent's screen or its notice, which can say less than it is asking.
                if !TerminalSession.isUsersOwn(session.state.detail ?? "") {
                    ShowMoreButton(title: "Only the terminal shows the whole request") { store.openTerminal(session) }
                }
            }
            // "Approve plan" and "Keep planning" don't fit beside each other in a narrow sidebar.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.xs) { approveButton; denyButton; Spacer(minLength: 0); moreMenu }
                VStack(alignment: .leading, spacing: Space.xs) {
                    approveButton
                    HStack(spacing: Space.xs) { denyButton; Spacer(minLength: 0); moreMenu }
                }
            }
            if let opened = session.openedRequest, opened.byAllow != nil, opened.id == session.pendingDetail?.id {
                Text(SessionStore.readFirst).font(Typeface.caption).foregroundStyle(Palette.attention)
            }
            if let error {
                Text(error).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
        }
    }

    private var approveButton: some View {
        Button(session.pendingPlan != nil ? "Approve plan" : asksTrust ? "Trust folder" : "Allow") { answer(.approve) }
            .buttonStyle(.primaryAction)
            .help(session.pendingPlan != nil ? "Approve the plan and let the maker start (⌥⌘Y)" : "Allow once (⌥⌘Y)")
    }

    private var denyButton: some View {
        Button(session.pendingPlan != nil ? "Keep planning" : "Deny") { answer(.deny) }
            .buttonStyle(.secondaryAction)
            .help("⌥⌘N")
    }

    private var moreMenu: some View {
        Menu {
            if session.pendingPlan != nil {
                Button("Read the plan") { actions.showPlan(session) }
            } else {
                Button(store.alwaysRuleText(for: session).map { "Always allow \($0)" } ?? "Always allow (what Claude suggests)") { answer(.always) }
            }
            Button("Show terminal") { store.openTerminal(session) }
        } label: {
            Image(systemName: "ellipsis").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
        }
        .tint(Tone.muted)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("More answers")
    }

    private func planTitle(_ plan: String) -> String {
        let firstLine = plan.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let title = firstLine.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces)) } ?? "Plan"
        return "Plan ready: " + title
    }

    private func lineCount(_ text: String) -> String {
        let count = text.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(count) line\(count == 1 ? "" : "s")"
    }
}

/// What the agent actually asked (AskUserQuestion): the question, its real options as numbered rows
/// that answer in the terminal on click, and a way into the terminal for anything else. Several
/// questions, multi-select, or an unreadable payload offer "Answer in terminal" / "Open terminal"
/// instead, since only a single-select list is driven reliably by keystrokes.
private struct QuestionCard: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let question: PendingQuestion
    @State private var expanded = false
    @State private var error: String?

    /// More options than this scroll inside a fixed height rather than growing the row.
    private static let visibleOptions = 4
    private static let listHeight: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(label).font(Typeface.micro).foregroundStyle(Palette.attention)
            switch question.mode {
            case .unavailable:
                Text(session.state.detail ?? "Waiting for you").font(Typeface.callout).foregroundStyle(Tone.muted)
                terminalButton("Open terminal")
            case .terminalOnly:
                questionText(question.items[0].question)
                terminalButton("Answer in terminal")
            case .options:
                let item = question.items[0]
                questionText(item.question)
                if item.options.count > Self.visibleOptions {
                    ScrollView { optionList(item) }
                        .scrollIndicators(.automatic)
                        .frame(height: Self.listHeight)
                } else {
                    optionList(item)
                }
            }
            if let error {
                Text(error).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
        }
    }

    private var label: String {
        question.items.count > 1 ? "Question · \(question.items.count) questions" : "Question"
    }

    /// Three lines, then tap to read the rest.
    private func questionText(_ text: String) -> some View {
        Text(text)
            .font(Typeface.callout)
            .foregroundStyle(Tone.text)
            .lineLimit(expanded ? nil : 3)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
            .help(expanded ? "" : text)
    }

    private func optionList(_ item: PendingQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ForEach(Array(item.options.enumerated()), id: \.offset) { index, option in
                QuestionOptionRow(number: index + 1, title: option.label, detail: option.description) { choose(index) }
            }
            QuestionOptionRow(number: nil, title: "Type something…", detail: nil, muted: true) { store.openTerminal(session) }
        }
    }

    private func terminalButton(_ title: String) -> some View {
        Button(title) { store.openTerminal(session) }
            .buttonStyle(.secondaryAction)
            .help("Show the terminal to answer there")
    }

    private func choose(_ index: Int) {
        store.answerQuestion(session, option: index) { result in
            switch result {
            case .success: error = nil
            case .failure(let failure):
                error = failure.description
                store.openTerminal(session)
            }
        }
    }
}

/// One numbered answer: the label on one line (tail-truncated, full text on hover) and, under it,
/// the option's description in at most two lines.
private struct QuestionOptionRow: View {
    let number: Int?
    let title: String
    let detail: String?
    var muted = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(number.map(String.init) ?? "…")
                    .font(Typeface.caption.monospacedDigit())
                    .foregroundStyle(Tone.faint)
                    .frame(minWidth: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(Typeface.callout)
                        .foregroundStyle(muted ? Tone.muted : Tone.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let detail {
                        Text(detail)
                            .font(Typeface.caption)
                            .foregroundStyle(Tone.faint)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.xs + Space.xxs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Tone.raised : Tone.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help([title, detail].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// Browsers, servers and shells: one line each.
struct UtilityRow: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    var nested = false

    private var driver: AgentBrowser.Activity? {
        AgentBrowser.shared.activity.flatMap { $0.browser == session.label ? $0 : nil }
    }

    var body: some View {
        HStack(spacing: Space.s) {
            KindMark(kind: session.kind, font: Typeface.body)
                .foregroundStyle(driver == nil ? Tone.muted : Palette.working)
                .frame(width: Size.avatar)
                .accessibilityLabel(session.kind.displayName)
            VStack(alignment: .leading, spacing: 0) {
                Text(session.label).font(Typeface.body).lineLimit(1)
                if session.kind == .browser {
                    Text(driver.map { "@\($0.agent) · \($0.action)" } ?? session.spec.url.map(abbreviateURL) ?? "New tab")
                        .font(Typeface.caption)
                        .foregroundStyle(driver == nil ? Tone.faint : Palette.working)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: Space.xs)
            if let cloudMark = session.cloudMark { CloudMark(text: cloudMark) }
            if session.isMinimized {
                Text("Parked").font(Typeface.micro).foregroundStyle(Tone.faint)
            }
            if session.kind != .browser {
                PortChips(ports: session.ports, boxPorts: session.boxPorts, compact: true)
                StateGlyph(state: session.state)
            }
        }
        .padding(.leading, nested ? Size.avatar + Space.s : 0)
        .modifier(RowChrome(selected: store.selectedID == session.id, press: RowPress(session: session, store: store)))
        .contextMenu { SessionMenu(session: session, actions: actions) }
        .opacity(session.isMinimized ? 0.6 : 1)
        .help(session.foregroundProcess ?? session.spec.command ?? session.spec.url ?? abbreviateHome(session.spec.cwd))
    }
}

struct ClosedRow: View {
    let spec: LaunchSpec
    let reopen: () -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            AgentAvatar(kind: spec.kind, dimmed: true)
            VStack(alignment: .leading, spacing: 0) {
                Text(spec.label).font(Typeface.body).foregroundStyle(Tone.muted).lineLimit(1)
                if let summary = spec.summary ?? spec.memory?.task {
                    Text(summary).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1)
                }
            }
            Spacer(minLength: Space.xs)
            Text("Reopen").font(Typeface.caption.weight(.medium)).foregroundStyle(Tone.text)
        }
        .modifier(RowChrome(selected: false, press: RowPress(other: reopen)))
        .help(spec.canResume ? "Reopen @\(spec.label) and resume its conversation"
                             : "Reopen @\(spec.label) as a new conversation in its folder")
    }
}

// MARK: - Top bar

/// The sidebar's top inset: room for the traffic lights, the sidebar toggle beside them, and
/// somewhere to drag the window by.
private struct SidebarTopBar: View {
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            IconButton(symbol: "sidebar.left", help: "Hide the sidebar (⌃⌘S)", action: toggle)
            Spacer(minLength: 0)
            IconButton(symbol: "list.bullet.rectangle", help: "Standup · catch up on all makers (⌥⌘J)") {
                NSApp.sendAction(#selector(AppDelegate.showStandup(_:)), to: nil, from: nil)
            }.padding(.trailing, Space.s)
        }
        .padding(.leading, Size.trafficLights)
        .frame(height: Size.titlebar)
        .background(WindowDragArea())
    }
}

// MARK: - Composer

/// What the composer shows of the store.
private struct ComposerPlace: Equatable {
    let launching: Bool
    /// The selected terminal's project.
    let selected: String?
    let folders: [String]

    @MainActor init(_ store: SessionStore) {
        launching = store.launchingCount > 0
        selected = store.selected.map { $0.git?.mainRoot ?? $0.spec.cwd }
        let roots = store.sessions.map { $0.git?.mainRoot ?? $0.spec.cwd }
        folders = Array(NSOrderedSet(array: roots).array as? [String] ?? [])
    }
}

/// Types a task straight to new agents, no naib in between. Several agents on one task race,
/// each in its own worktree. Given what it shows rather than the store, which changes many times a
/// second while agents work: its menus are costly to rebuild.
private struct Composer: View, Equatable {
    let place: ComposerPlace
    let actions: SessionActions
    @State private var text = ""
    @State private var pendingFiles = 0
    @State private var agents = ComposerAgents()
    @State private var mode: PermissionMode? = AppSettings.defaultMode
    @StateObject private var models = ModelPicker()
    @State private var folder: String?
    @FocusState private var focused: Bool

    private var targetFolder: String {
        folder ?? place.selected ?? NSHomeDirectory()
    }

    /// `actions` are the window's, the same for its whole life.
    nonisolated static func == (a: Composer, b: Composer) -> Bool { a.place == b.place }

    private var kinds: [SessionKind] { agents.kinds }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !kinds.isEmpty && pendingFiles == 0 }

    var body: some View {
        let _ = SidebarRenderCounter.chrome += 1
        VStack(alignment: .leading, spacing: Space.s) {
            TextField(place.launching ? "Starting…" : "Ask a new maker…", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Typeface.body)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(submit)
                .accessibilityLabel("Task for a new maker")
            choices
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, SidebarMetrics.inset)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .well(Radius.pane)
        .overlay(RoundedRectangle(cornerRadius: Radius.pane, style: .continuous)
            .strokeBorder(focused ? Tone.focus : Color.clear).allowsHitTesting(false))
        .acceptsAttachments($text, forNewAgentOf: TerminalSessionFactory.store, pending: $pendingFiles)
        .help(pendingFiles > 0 ? "Attaching files…" : "Drop files or images to attach them")
        .task(id: ModelPicker.Place(folder: targetFolder, kinds: modelKinds)) {
            await models.load(ModelPicker.Place(folder: targetFolder, kinds: modelKinds))
        }
    }

    private var choices: some View {
        HStack(spacing: Space.xs) {
            agentMenu
            permissionMenu
            if !kinds.isEmpty { ModelMenu(picker: models, kinds: modelKinds) }
            folderMenu
            Spacer(minLength: 0)
            if place.launching || pendingFiles > 0 { ProgressView().controlSize(.mini) }
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(Typeface.caption.weight(.bold))
                    .foregroundStyle(canSend ? Tone.onAccent : Tone.faint)
                    .frame(width: Size.iconButton, height: Size.iconButton)
                    .background(canSend ? Palette.accent : Tone.raised, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help("Start (Return)")
            .accessibilityLabel("Start maker")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .font(Typeface.caption.weight(.medium))
    }

    private var agentMenu: some View {
        Menu {
            Button("Claude Code") { agents = ComposerAgents() }
            Button("Codex") { agents = ComposerAgents(claude: 0, codex: 1) }
            Button("Antigravity") { agents = ComposerAgents(claude: 0, agy: 1) }
            Button("Claude and Codex, side by side") { agents = ComposerAgents(codex: 1) }
            Divider()
            countPicker("Claude makers", $agents.claude)
            countPicker("Codex makers", $agents.codex)
            countPicker("Antigravity makers", $agents.agy)
        } label: {
            Text(agents.title).foregroundStyle(kinds.count == 1 ? kinds[0].tint : Tone.text)
        }
        .tint(kinds.count == 1 ? kinds[0].tint : Tone.text)
        .fixedSize()
        .help("Which makers take the task. Several makers each get their own worktree.")
    }

    private var permissionMenu: some View {
        Menu {
            Picker("Permissions", selection: $mode) {
                Text("As configured").tag(PermissionMode?.none)
                ForEach(PermissionMode.allCases) { Label($0.title, systemImage: $0.symbol).tag(PermissionMode?.some($0)) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: mode?.symbol ?? "hand.raised")
                .foregroundStyle(mode == nil ? Tone.faint : Tone.text)
        }
        .tint(mode == nil ? Tone.faint : Tone.text)
        .fixedSize()
        .help(mode.map { "\($0.title): \($0.detail)" } ?? "Permissions: as configured in the maker")
        .accessibilityLabel("Permissions: " + (mode?.title ?? "as configured"))
    }

    private var folderMenu: some View {
        Menu {
            ForEach(place.folders, id: \.self) { dir in Button(abbreviateHome(dir)) { folder = dir } }
            if !place.folders.isEmpty { Divider() }
            Button("Choose folder…") { chooseFolder() }
        } label: {
            Text(URL(fileURLWithPath: targetFolder).lastPathComponent)
                .foregroundStyle(Tone.muted)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .tint(Tone.muted)
        .fixedSize()
        .help("Project: " + abbreviateHome(targetFolder))
    }

    /// Each CLI once, however many agents of it take the task.
    private var modelKinds: [SessionKind] { SessionKind.allCases.filter(kinds.contains) }

    private func submit() {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, canSend else { return }
        let sent = text
        text = ""
        let chosen = Dictionary(uniqueKeysWithValues: modelKinds.map { ($0, models.choice($0)) })
        models.used(for: modelKinds, in: targetFolder)
        actions.dispatch(task, kinds, targetFolder, mode.map { AgentOptions(mode: $0) }, chosen) { started in
            // Nothing took the task, so it goes back, in front of anything typed since.
            if !started { text = text.isEmpty ? sent : sent + "\n" + text }
        }
    }

    private func countPicker(_ title: String, _ count: Binding<Int>) -> some View {
        Picker(title, selection: count) {
            ForEach(0...4, id: \.self) { Text($0 == 0 ? "None" : "\($0)").tag($0) }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: expandTilde(targetFolder))
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}

// MARK: - Footer

/// What the footer shows of the store.
private struct FooterFacts: Equatable {
    struct Meter: Equatable {
        let name: String
        let limits: RateLimits
    }

    let layout: LayoutMode
    let phoneMode: Bool
    let meters: [Meter]
    /// The room Naib's mark takes on this screen.
    let markSize: CGFloat
    /// The mark keeps its distance to the window; the sidebar floats this far inside it.
    let paneInset: CGFloat
    /// Which terminal is Naib's, and whether its chat is on screen.
    let naib: UUID?
    let showsChat: Bool

    @MainActor init(_ store: SessionStore) {
        layout = store.layout
        phoneMode = store.phoneModeAvailable || store.isPhoneModeOn
        meters = store.usageMeters.map { Meter(name: $0.name, limits: $0.limits) }
        markSize = NaibDock.markSize(for: NSScreen.main) + Space.s
        paneInset = Theme.window.inset
        naib = store.naib?.id
        showsChat = store.place == .naib
    }
}

/// Given what it shows rather than the store, for the reason the composer is.
private struct SidebarFooter: View, Equatable {
    let facts: FooterFacts
    let store: SessionStore
    let actions: SessionActions

    /// The store and `actions` are the window's, the same for its whole life.
    nonisolated static func == (a: SidebarFooter, b: SidebarFooter) -> Bool { a.facts == b.facts }

    var body: some View {
        let _ = SidebarRenderCounter.chrome += 1
        VStack(alignment: .leading, spacing: Space.xs) {
            WindowControls(facts: facts, store: store, actions: actions)
            // The meters stack when several CLIs are in use; each is labeled then. A lone Codex
            // or Antigravity meter is labeled too: an unlabeled one reads as Claude's.
            let meters = facts.meters
            ForEach(meters, id: \.name) { meter in
                UsageMeter(limits: meter.limits, label: meters.count > 1 || meter.name != "Claude" ? meter.name : nil)
                    .padding(.horizontal, Space.xs)
            }
            HStack(alignment: .center, spacing: Space.s) {
                NaibFooterRow(naib: store.naib, isOpen: facts.showsChat, store: store)
                // Here rather than in the controls above, which already fill a narrow sidebar.
                MachineButton(steward: .shared, store: store)
            }
            // Naib's mark floats in this corner (NaibDock), so the row starts past it and is as tall
            // as its button. The clear edge of that button is the gap to what is above.
            .frame(minHeight: facts.markSize)
            .padding(.leading, facts.markSize + Space.xs - facts.paneInset)
            .padding(.top, -(Space.xs + Space.xxs))
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xs)
        .padding(.bottom, Space.s - facts.paneInset)
        // The list's own surface: the line is edge enough.
        .overlay(alignment: .top) { Hairline() }
    }
}

/// Naib's name and what it is doing, beside its mark. A click opens the chat, or Naib's terminal for
/// who has switched the chat off.
private struct NaibFooterRow: View {
    let naib: TerminalSession?
    let isOpen: Bool
    let store: SessionStore
    @AppStorage(SidebarPlace.naibKey) private var hasChat = true
    @State private var hovering = false

    var body: some View {
        Button {
            if hasChat { SidebarPlace.naib.open(in: store) } else { store.onShowNaib?() }
        } label: {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Naib").font(Typeface.headline).foregroundStyle(Tone.text).fixedSize()
                Group {
                    if let naib { NaibDoing(session: naib) } else { Text("Runs your makers for you") }
                }
                .font(Typeface.caption)
                .foregroundStyle(hovering ? Tone.text : Tone.muted)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(hasChat ? "Chat with Naib" : "Open Naib's terminal")
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}

/// "On your server, resting".
private struct NaibDoing: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        Text((session.spec.isCloud || session.isOnBrain ? "On your server, " : "On this Mac, ") + doing)
            .foregroundStyle(session.state.needsAttention ? Palette.attention : Tone.muted)
    }

    private var doing: String {
        if session.isAsleep { return "asleep" }
        if session.silence != nil { return "can't be heard" }
        switch session.state {
        case .starting: return "starting"
        case .working: return "working"
        case .needsInput: return "needs you"
        case .failed: return "stopped by a problem"
        case .exited: return "not running"
        case .idle, .running: return "resting"
        }
    }
}

/// The window's actions (there is no toolbar): search, run, editor, layout, inspector, and new.
/// Every one also has its menu item and shortcut.
private struct WindowControls: View {
    let facts: FooterFacts
    let store: SessionStore
    let actions: SessionActions
    /// Looked up when the controls appear, not as a default, which is worked out again every time
    /// they are drawn: finding installed editors asks Launch Services about each.
    @State private var editorName: String?

    var body: some View {
        // Phone Mode's button makes seven, which just fit the narrowest sidebar at this spacing.
        HStack(spacing: Space.xxs) {
            IconButton(symbol: "magnifyingglass", help: "Go to a terminal or run a command (⌘P)") {
                NSApp.sendAction(#selector(AppDelegate.showSwitcher(_:)), to: nil, from: nil)
            }
            IconButton(symbol: "play", help: "Run a project action: tests, dev server, build", action: actions.showProjectActions)
            IconButton(symbol: "chevron.left.forwardslash.chevron.right", help: "Open in \(editorName ?? "your editor") (⌥⌘O)") {
                NSApp.sendAction(#selector(AppDelegate.openInEditor(_:)), to: nil, from: nil)
            }
            LayoutPicker(selection: facts.layout, choose: store.setLayout)
            IconButton(symbol: "sidebar.right", help: "Show or hide the inspector (⌥⌘I)", action: actions.toggleInspector)
            if facts.phoneMode { PhoneModeButton(store: store) }
            Spacer(minLength: 0)
            Menu {
                Button("New terminal…", action: actions.newSession)
                Divider()
                ForEach(SessionKind.allCases) { kind in
                    Button { NSApp.sendAction(#selector(AppDelegate.newSessionOfKind(_:)), to: nil, from: KindSender(kind: kind)) } label: {
                        Label("New \(kind.displayName)", systemImage: kind.symbol)
                    }
                }
            } label: {
                // The same face as the IconButtons beside it.
                Image(systemName: "plus").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
                    .frame(width: Size.iconButton, height: Size.iconButton)
            } primaryAction: {
                actions.newSession()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("New terminal (⌘N)")
            .accessibilityLabel("New terminal")
        }
        .frame(height: Size.iconButton)
        .onAppear { editorName = Editors.preferred?.name }
    }
}

/// Focus, split, grid: three small icons in one pill.
private struct LayoutPicker: View {
    let selection: LayoutMode
    let choose: (LayoutMode) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(LayoutMode.allCases.enumerated()), id: \.element) { index, mode in
                let selected = mode == selection
                Button { choose(mode) } label: {
                    Image(systemName: mode.symbol)
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(selected ? Tone.text : Tone.muted)
                        .frame(width: Size.iconButton, height: Size.iconButton - Space.xs)
                        .background(selected ? Tone.raised : .clear, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(mode.title) (⌥⌘\(index + 1))")
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(Space.xxs)
        .background(Tone.well, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal layout")
    }
}

/// Messages other agents sent that haven't reached this one yet: it is mid-turn or blocked.
/// Gold once a sender has been told its message is stale.
private struct QueuedTag: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        let summary = session.queueSummary
        Tag(text: "\(summary.count) queued", tint: summary.stale ? Palette.attention : Palette.working)
            .help(help)
            .accessibilityLabel("\(summary.count) message\(summary.count == 1 ? "" : "s") queued, not delivered yet")
    }

    private var help: String {
        let lines = session.queue.prefix(6).map { message in
            let from = message.sender.map { "@" + $0 } ?? "you"
            return "• \(message.id) from \(from), \(elapsed(since: message.queuedAt)) ago: " + String(message.text.prefix(80))
        }
        return (["Open Activity to manage the queue for @\(session.label) (⌥⌘A)."] + lines)
            .joined(separator: "\n")
    }
}

/// Shown only while a card that needs you is out of sight, over the end of the list, so nothing in it moves. A click still takes you to the one that has waited
/// longest, as it always has; ⌥-click opens standup, every agent with what needs you first. It names
/// them, as with many agents their rows can be far up or down the list.
private struct WaitingBar: View {
    let count: Int
    /// Who is waiting, longest first: the coalesced banner's names, kept on screen.
    var labels: [String] = []
    let store: SessionStore
    let action: () -> Void
    @State private var showsStandup = false
    @State private var hovering = false

    private var who: String {
        guard !labels.isEmpty else { return "" }
        let named = labels.prefix(4).map { "@" + $0 }.joined(separator: ", ")
        return "\n" + named + (labels.count > 4 ? " and \(labels.count - 4) more" : "")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        Button {
            if NSEvent.modifierFlags.contains(.option) { showsStandup.toggle() } else { action() }
        } label: {
            HStack(spacing: Space.s) {
                StateGlyph(state: .needsInput(""))
                Text(count == 1 ? "1 needs you" : "\(count) need you").fontWeight(.medium).fixedSize()
                Text(labels.joined(separator: ", ")).foregroundStyle(Tone.muted).truncationMode(.tail)
                Spacer(minLength: 0)
                KeyboardHint(keys: "⌘J")
            }
            .lineLimit(1)
            .font(Typeface.callout)
            .foregroundStyle(Palette.attention)
            .padding(.horizontal, Space.s)
            .frame(maxWidth: .infinity, minHeight: Size.button)
            .background(hovering ? Tone.surface : .clear, in: shape)
            .needsYou(true)
            // Solid under its wash: rows pass below it.
            .background(Tone.deep, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help((count == 1 ? "1 needs you" : "\(count) need you") + " · go to the one that has waited longest (⌘J); ⌥-click for standup (⌥⌘J)" + who)
        .accessibilityLabel(count == 1 ? "1 maker needs you" : "\(count) makers need you")
        .accessibilityHint("Goes to the maker that has waited longest")
        .popover(isPresented: $showsStandup, arrowEdge: .top) {
            StandupView(store: store) { showsStandup = false }
        }
    }
}

/// What the hidden sidebar leaves on the canvas: the button to bring it back and, when anything
/// is waiting, the worded "N needs you" pill, so the waiting count never disappears with it.
struct CanvasBandControls: View {
    @ObservedObject var store: SessionStore
    let showSidebar: () -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            IconButton(symbol: "sidebar.left", help: "Show the sidebar (⌃⌘S)", action: showSidebar)
            let waiting = store.attentionCount
            if waiting > 0 {
                Button(action: store.selectNextNeedingAttention) {
                    HStack(spacing: Space.xs + 2) {
                        StateGlyph(state: .needsInput(""))
                        Text(waiting == 1 ? "1 needs you" : "\(waiting) need you")
                        KeyboardHint(keys: "⌘J")
                    }
                    .font(Typeface.callout.weight(.semibold))
                    .foregroundStyle(Palette.attention)
                    .padding(.horizontal, Space.s)
                    .frame(height: Size.iconButton)
                    .background(Palette.attentionWash, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Go to the maker that has waited longest (⌘J)")
                .accessibilityLabel(waiting == 1 ? "1 maker needs you" : "\(waiting) makers need you")
            }
        }
        .fixedSize()
    }
}

/// Account usage windows shared by every agent: the thing that actually caps parallelism. Both on one
/// line. The reading's age is in the tooltip, and beside it once it is old: it only moves when an agent
/// on that account takes a turn.
struct UsageMeter: View {
    let limits: RateLimits
    var label: String?

    /// Wide enough for "100%" in the micro face, so the bars line up.
    private static let percentWidth: CGFloat = 32

    var body: some View {
        TimelineView(.everyMinute) { time in
            // The timeline's date is the start of the minute, which a reading may be newer than.
            let now = max(time.date, limits.readAt ?? time.date)
            VStack(alignment: .leading, spacing: Space.xxs) {
                if label != nil || limits.isStale(now: now) {
                    HStack(spacing: Space.xs) {
                        if let label { Text(label).fontWeight(.medium).foregroundStyle(Tone.muted) }
                        if limits.isStale(now: now) { Text(limits.age(now: now)).foregroundStyle(Tone.faint) }
                    }
                    .font(Typeface.micro)
                    .lineLimit(1)
                }
                HStack(spacing: Space.m) {
                    gauge("5h", limits.fiveHourPercent, limits.fiveHourResets, now: now)
                    gauge("Week", limits.sevenDayPercent, limits.sevenDayResets, now: now)
                }
                .opacity(limits.isStale(now: now) ? 0.6 : 1)
            }
        }
    }

    @ViewBuilder private func gauge(_ title: String, _ percent: Double?, _ reset: Date?, now: Date) -> some View {
        if let percent {
            // Reset since it was read: what has been used after that isn't known, so not "0%".
            let isReset = reset.map { $0 <= now } ?? false
            let high = percent > 80 && !isReset
            let fraction = isReset ? 0 : max(0, min(percent, 100)) / 100
            HStack(spacing: Space.xs) {
                Text(title).foregroundStyle(Tone.faint).fixedSize()
                UsageBar(fraction: fraction, high: high)
                Text(isReset ? "reset" : percentText(percent)).monospacedDigit().foregroundStyle(high ? Palette.attention : Tone.faint)
                    .frame(width: Self.percentWidth, alignment: .trailing)
            }
            .font(Typeface.micro)
            .lineLimit(1)
            .help("\(title == "5h" ? "5-hour" : "Weekly") usage"
                  + (reset.map { " · \(isReset ? "reset" : "resets") \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
                  + " · " + limits.age(now: now))
        }
    }
}

/// The thin bar of a usage window.
struct UsageBar: View {
    let fraction: Double
    let high: Bool

    var body: some View {
        Capsule().fill(Tone.raised)
            .frame(height: 3)
            .overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule().fill(high ? Palette.attention : Tone.muted)
                        .frame(width: bar.size.width * fraction)
                }
            }
    }
}

// MARK: - Shared pieces

struct PortChips: View {
    let ports: [Int]
    var boxPorts: [BoxPort] = []
    var compact = false

    var body: some View {
        let room = compact ? 2 : 4
        HStack(spacing: Space.xs) {
            ForEach(ports.prefix(room), id: \.self) { port in
                let server = DevServer(port: port)
                Button { server.openOutside() } label: {
                    Tag(text: server.label, tint: Palette.running, mono: true)
                }
                .buttonStyle(.plain)
                .help(server.help)
                .contextMenu {
                    Button("Open in browser") { server.openOutside() }
                    Button("Open in Sandtrout") {
                        NSApp.sendAction(#selector(AppDelegate.openPreview(_:)), to: nil, from: PortSender(port: port))
                    }
                    if let there = ForwardedPorts.boxPort(port) { Button("Close on this Mac") { there.close() } }
                }
            }
            ForEach(boxPorts.prefix(max(0, room - ports.count)), id: \.self) { BoxPortChip(port: $0) }
        }
    }
}

final class PortSender: NSObject {
    let port: Int
    init(port: Int) { self.port = port }
}

struct SessionMenu: View {
    let session: TerminalSession
    let actions: SessionActions

    var body: some View {
        if session.kind.isAgent {
            if session.store?.canNest(session) == true {
                Button("Show as subagent") { session.store?.presentHelper(session, as: .subagent) }
            }
            Button("Review changes") { actions.review(session) }
            Button("Show maker activity") { actions.showActivity(session) }
            if session.kind == .claude, !session.isOnBrain {
                Button("Fork conversation") { _ = session.store?.fork(session) }
                    .disabled(session.spec.agentSessionId == nil)
            }
            Button("Change model…") {
                session.store?.select(session)
                if !session.openModelPicker() { NSSound.beep() }
            }
            .disabled(!session.atRest || session.isOnBrain)
            .help("Opens the maker's own model picker, when its prompt is empty")
            if let store = session.store { TurnStopItems(session: session, store: store) }
            if session.store?.rateLimitReset(for: session) != nil {
                Button("Continue when the limit resets") { session.store?.continueAtReset(session) }
            }
            if session.resumeAt != nil {
                Button("Cancel scheduled continue") { session.store?.cancelContinue(session) }
            }
            if session.spec.isCloud, !session.isOnBrain, let helpers = session.store?.chromeHelpers {
                ChromeHelperMenuItem(session: session, helpers: helpers)
            }
        }
        if session.kind != .browser {
            Button("Open in \(Editors.preferred?.name ?? "Editor")") { Editors.open(workOf: session) }
        }
        if let store = session.store, !store.raceSiblings(of: session).isEmpty {
            Button("Pick this one…") { actions.pickWinner(session) }
        }
        Divider()
        Button(session.isMinimized ? "Restore tile" : "Minimize tile") {
            session.store?.setMinimized(session, !session.isMinimized)
        }
        Button("Rename…") { actions.rename(session) }
        if let store = session.store, SessionStore.canGroup(session) { GroupItems(session: session, store: store, actions: actions) }
        if session.kind.isAgent && !session.spec.agentMayRename {
            Button("Let maker name it") { actions.releaseLabel(session) }
        }
        Button("Restart") { actions.restart(session) }
        if session.isAsleep {
            Button("Wake") { session.store?.wake(session) }
        } else if session.kind.isAgent, !session.isNaib {
            Button("Sleep") { session.store?.sleep(session) }
                .disabled(session.store?.canSleep(session) != true)
                .help("Quits the maker to free its memory. Its next message resumes the conversation.")
        }
        if session.kind.isAgent, !session.isOnBrain, AccountStore.shared.accounts(for: session.kind).count > 1 {
            Menu("Move to account") {
                ForEach(AccountStore.shared.accounts(for: session.kind)) { account in
                    let current = (session.spec.account ?? AgentAccount.defaultID) == account.id
                    let email = AccountStore.signedInEmail(account)
                    Button((current ? "✓ " : "") + account.name + (email.map { " · \($0)" } ?? " · not signed in")) {
                        session.store?.requestMove(session, to: account)
                    }
                    .disabled(current || email == nil)
                }
            }
        }
        if !session.isOnBrain { CloudMoveItems(session: session) }
        if session.kind == .claude, !session.isChromeHelper, !session.isOnBrain {
            let phase = session.phoneHandoff?.phase
            let existing = phase?.inFlight == true || phase == .interrupted || phase == .submitted
            let conversation = session.spec.agentSessionId
            Button(existing ? "Show phone request…" : "Continue on phone…") {
                // A menu can stay open while the terminal starts a new conversation.
                if !existing, session.spec.agentSessionId == conversation { session.openRemoteControl() }
                actions.showInfo(session)
            }
            .disabled(session.isExitedProcess)
        }
        Divider()
        Button("Copy label") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("@" + session.label, forType: .string)
        }
        if !session.isOnBrain {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.spec.workPath)])
            }
        }
        Divider()
        Button("Close", role: .destructive) { actions.close(session) }
    }
}

/// Window-level actions the views can trigger.
@MainActor
struct SessionActions {
    var newSession: () -> Void
    var rename: (TerminalSession) -> Void
    /// Asks for a name: for a new group of this agent, or for a group there is.
    var newGroup: (TerminalSession) -> Void = { _ in }
    var renameGroup: (SessionGroup) -> Void = { _ in }
    /// Opens the inspector on the group's messages.
    var showGroupChat: (SessionGroup) -> Void = { _ in }
    var releaseLabel: (TerminalSession) -> Void
    var restart: (TerminalSession) -> Void
    var close: (TerminalSession) -> Void
    var review: (TerminalSession) -> Void
    var showActivity: (TerminalSession) -> Void = { _ in }
    var showInfo: (TerminalSession) -> Void = { _ in }
    /// Opens the inspector on the agent's pending plan.
    var showPlan: (TerminalSession) -> Void = { _ in }
    /// Keeps one racing agent's work and closes the others, after confirming.
    var pickWinner: (TerminalSession) -> Void = { _ in }
    /// Starts agents on a task from the sidebar composer: (task, kinds, folder, options,
    /// each CLI's model, whether any started).
    var dispatch: (String, [SessionKind], String, AgentOptions?, [SessionKind: ModelChoice],
                   @escaping @MainActor (Bool) -> Void) -> Void = { _, _, _, _, _, _ in }
    /// The sidebar footer's and top bar's window controls.
    var toggleSidebar: () -> Void = {}
    var toggleInspector: () -> Void = {}
    /// Pops up the selected session's project actions under the pointer.
    var showProjectActions: () -> Void = {}
}

/// Wraps children onto new lines like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = Space.s - 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

enum CloudSessionStatus: Equatable {
    case toCloud, toMac, cloud

    var moving: Bool { self != .cloud }
    var label: String {
        switch self {
        case .toCloud: return "To VM"
        case .toMac: return "To Mac"
        case .cloud: return "VM"
        }
    }
}

extension TerminalSession {
    var cloudAwareReadout: String {
        let move = cloudMoveStep ?? cloudMoveIssue?.message
        let base = move == nil || state.needsAttention ? spokenReadout : label
        let location = cloudBadge?.label ?? (move == nil ? nil : "On this Mac")
        return [base, location, move].compactMap { $0 }.joined(separator: ", ")
    }

    var cloudBadge: CloudSessionStatus? {
        switch cloudMoveTarget {
        case .toBox: return .toCloud
        case .toMac: return .toMac
        case nil: return spec.isCloud ? .cloud : nil
        }
    }

    var cloudMoveStep: String? {
        if let move = cloudMove { return move.line }
        guard cloudMoveTarget != nil else { return nil }
        return "Checking cloud access and project…"
    }
}

private extension CloudMoveIssue {
    @MainActor func hasLoginPane(in store: SessionStore) -> Bool {
        guard let loginPane, let pane = store.sessions.first(where: { $0.id == loginPane }) else { return false }
        if case .exited = pane.state { return false }
        return true
    }

    @MainActor func signInAction(for session: TerminalSession, in store: SessionStore) -> String? {
        guard !signedIn, !connecting, !store.isPhoneModeOn, !session.spec.isCloud, let login,
              login.kind == session.kind, login.account == (session.spec.account ?? AgentAccount.defaultID) else { return nil }
        if hasLoginPane(in: store) { return "Show sign-in" }
        return "Sign in to " + login.kind.displayName
    }
}

private struct CloudMoveNotice: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var store: SessionStore
    let issue: CloudMoveIssue
    @ObservedObject private var cloud = CloudAvailability.shared

    private var tint: Color {
        if issue.connecting { return Palette.working }
        if issue.signedIn { return Palette.running }
        return issue.login == nil ? Palette.failed : Palette.attention
    }

    private var title: String {
        if issue.connecting { return "Connecting…" }
        if issue.signedIn { return "Signed in" }
        if issue.login != nil { return "Sign-in needed" }
        return "Move stopped"
    }

    private var detail: String {
        if issue.connecting { return "Opening sign-in on the cloud box…" }
        if issue.signedIn { return "Retry the move to continue this session in the cloud." }
        guard let login = issue.login, issue.signInAction(for: session, in: store) != nil else { return issue.message }
        let account = login.account == AgentAccount.defaultID ? "" : " as “\(login.account)”"
        let place = issue.project.map { "\($0.name) · Box \($0.box)" } ?? "this cloud box"
        if issue.hasLoginPane(in: store) {
            return "Finish signing in to \(login.kind.displayName)\(account) in the open pane, then retry here."
        }
        return "Sign in\(account) on \(place), then retry. The box keeps this login."
    }

    private var canRetry: Bool {
        SessionStore.canOfferMove(session, toCloud: !session.spec.isCloud, connected: cloud.canMove)
    }

    @ViewBuilder private var buttons: some View {
        let signIn = issue.signInAction(for: session, in: store)
        if let signIn {
            Button(signIn) { store.openMoveLogin(session) }
                .buttonStyle(.primaryAction)
                .help("Open the sign-in pane for this cloud box")
        }
        Button("Retry move") { store.requestCloudMove(session, toCloud: !session.spec.isCloud) }
            .buttonStyle(PanelButtonStyle(role: signIn == nil ? .primary : .secondary))
            .disabled(!canRetry)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                if issue.connecting {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: issue.signedIn ? "checkmark.circle.fill" : (issue.login == nil ? "exclamationmark.triangle.fill" : "key.fill"))
                }
                Text(title).font(Typeface.callout.weight(.semibold))
                Spacer(minLength: 0)
                IconButton(symbol: "xmark", help: "Dismiss move notice") { session.cloudMoveIssue = nil }
            }
            .foregroundStyle(tint)
            Label(session.spec.isCloud ? "Still in the cloud" : "Still on this Mac",
                  systemImage: session.spec.isCloud ? "cloud.fill" : "laptopcomputer")
                .font(Typeface.caption.weight(.medium))
                .foregroundStyle(Tone.text)
            Text(detail).font(Typeface.callout).foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            if !issue.connecting {
                if !cloud.canMove {
                    Text("Reconnect in Settings › Your server to retry.").font(Typeface.caption).foregroundStyle(Palette.attention)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.xs) { buttons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: Space.xs) { buttons }
                }
                .padding(.top, Space.xs)
            }
        }
        .padding(Space.s)
        .background(Tone.surface, in: shape)
    }
}

struct CloudSessionBadge: View {
    let status: CloudSessionStatus
    var compact = false

    var body: some View {
        HStack(spacing: Space.xs) {
            if status.moving {
                ProgressView().controlSize(.mini).progressViewStyle(.circular)
            } else {
                Image(systemName: "server.rack")
            }
            if !compact { Text(status.label) }
        }
        .font(Typeface.caption.weight(.semibold))
        .foregroundStyle(Palette.working)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, Space.xxs)
        .background(Palette.working.opacity(0.12), in: Capsule())
        .fixedSize()
        .layoutPriority(2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.moving ? status.label : "Personal VM")
        .help(status.moving ? "Moving " + status.label.lowercased() : "This session runs on your personal VM")
    }
}
