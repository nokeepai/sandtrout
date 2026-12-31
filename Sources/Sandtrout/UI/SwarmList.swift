import SwiftUI

/// The swarm as a list: the same groups and agents as the map, for the keyboard, VoiceOver and
/// anybody who would rather read. Groups that need the user come first, finished ones last and
/// folded; all else keeps its place. Without a store (captures) the rows have no menus.
struct SwarmList: View {
    let snapshot: SwarmSnapshot
    var store: SessionStore? = nil
    var actions: SessionActions? = nil
    let open: (SwarmPlace) -> Void
    @State private var query = ""
    /// Pools the user folded or unfolded, against what they are by themselves.
    @State private var turned: Set<String> = []
    @State private var selection: String?
    @FocusState private var searching: Bool
    @FocusState private var focused: Bool

    var body: some View {
        let rows = SwarmRow.rows(of: snapshot, matching: query.trimmingCharacters(in: .whitespaces), turned: turned)
        VStack(spacing: Space.s) {
            if snapshot.pools.isEmpty {
                EmptyMessage(symbol: "person.2", title: "No makers yet",
                             detail: "Tell Naib what you need. The rings and makers it starts appear here.")
            } else {
                search(rows)
                if rows.isEmpty { noMatch } else { list(rows) }
            }
        }
        .foregroundStyle(Tone.text)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rings and makers")
    }

    private func search(_ rows: [SwarmRow]) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass").font(Typeface.callout).foregroundStyle(Tone.muted).accessibilityHidden(true)
            TextField("Find a maker, a ring or what it does", text: $query)
                .textFieldStyle(.plain).font(Typeface.body).focused($searching)
                .accessibilityLabel("Find a maker or ring")
                .onSubmit { if let first = rows.first(where: \.isAgent) ?? rows.first { open(first.place) } }
                .onExitCommand { query = ""; focused = true }
            if !query.isEmpty { IconButton(symbol: "xmark.circle.fill", help: "Clear search") { query = "" } }
        }
        .padding(.leading, Space.m).padding(.trailing, Space.xs)
        .frame(height: Size.barHeight)
        .fieldWell(focused: searching)
        .padding(.horizontal, Space.s)
    }

    private var noMatch: some View {
        VStack(spacing: Space.l) {
            EmptyMessage(symbol: "magnifyingglass", title: "Nothing matches", detail: "No maker or ring has “\(query)” in its name or work.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Show all") { query = "" }.buttonStyle(.secondaryAction)
            Spacer(minLength: 0)
        }
    }

    private func list(_ rows: [SwarmRow]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Space.xxs) {
                    ForEach(rows) { row in line(row).id(row.id) }
                }
                .padding(.horizontal, Space.s)
                .padding(.bottom, Space.l)
            }
            .onChange(of: selection) { _, id in if let id { proxy.scrollTo(id) } }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.downArrow) { move(1, in: rows) }
        .onKeyPress(.upArrow) { move(-1, in: rows) }
        .onKeyPress(.leftArrow) { fold(true, in: rows) }
        .onKeyPress(.rightArrow) { fold(false, in: rows) }
        .onKeyPress(.return) {
            guard let row = rows.first(where: { $0.id == selection }) else { return .ignored }
            open(row.place)
            return .handled
        }
    }

    @ViewBuilder private func line(_ row: SwarmRow) -> some View {
        let isSelected = focused && row.id == selection
        switch row {
        case .pool(let line):
            SwarmPoolLine(line: line, isSelected: isSelected, fold: { turn(line.pool.id) }, open: { open(.pool(line.pool.id)) })
                .equatable()
                .contextMenu { if let store { SwarmPoolMenu(id: line.pool.id, store: store, actions: actions) } }
        case .agent(let agent):
            SwarmAgentLine(agent: agent, isSelected: isSelected) { open(.agent(agent.id)) }
                .equatable()
                .contextMenu { if let store, let actions { SwarmAgentMenu(id: agent.id, store: store, actions: actions) } }
        }
    }

    // MARK: Keyboard

    private func move(_ offset: Int, in rows: [SwarmRow]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        guard let index = rows.firstIndex(where: { $0.id == selection }) else {
            selection = rows.first?.id
            return .handled
        }
        selection = rows[min(max(index + offset, 0), rows.count - 1)].id
        return .handled
    }

    private func fold(_ folds: Bool, in rows: [SwarmRow]) -> KeyPress.Result {
        guard case .pool(let line)? = rows.first(where: { $0.id == selection }) else { return .ignored }
        if line.isOpen == folds { turn(line.pool.id) }
        return .handled
    }

    private func turn(_ id: String) {
        if turned.remove(id) == nil { turned.insert(id) }
    }
}

// MARK: - What it shows

private struct StateCount: Equatable {
    let state: SwarmState
    let text: String
}

private struct PoolLine: Equatable {
    let pool: SwarmPool
    let counts: [SwarmState: Int]
    let isOpen: Bool

    /// "2 need you, 5 working, 1 done": the strongest first, and only what there is.
    var parts: [StateCount] {
        SwarmState.strongestFirst.compactMap { state in counts[state].map { StateCount(state: state, text: state.counted($0)) } }
    }
}

private enum SwarmRow: Identifiable, Equatable {
    case pool(PoolLine), agent(SwarmAgent)

    var id: String {
        switch self {
        case .pool(let line): return "pool " + line.pool.id
        case .agent(let agent): return "agent " + agent.id
        }
    }

    var isAgent: Bool { if case .agent = self { return true } else { return false } }

    var place: SwarmPlace {
        switch self {
        case .pool(let line): return .pool(line.pool.id)
        case .agent(let agent): return .agent(agent.id)
        }
    }

    static func rows(of snapshot: SwarmSnapshot, matching query: String, turned: Set<String>) -> [SwarmRow] {
        var asking: [SwarmRow] = [], others: [SwarmRow] = [], finished: [SwarmRow] = []
        for pool in snapshot.pools {
            let all = pool.agentIDs.compactMap { snapshot.agents[$0] }
            let isNamed = query.isEmpty || pool.name.localizedCaseInsensitiveContains(query)
            let shown = isNamed ? all : all.filter { $0.matches(query) }
            guard isNamed || !shown.isEmpty else { continue }
            let counts = all.reduce(into: [SwarmState: Int]()) { $0[$1.state, default: 0] += 1 }
            // As on the map: a group that only rests may just have been made, and a project is never done.
            let isFinished = pool.isGroup && counts[.done] != nil && all.allSatisfy { $0.state == .done || $0.state == .resting }
            // What is searched for is never folded away.
            let isOpen = !query.isEmpty || isFinished == turned.contains(pool.id)
            var rows: [SwarmRow] = [.pool(PoolLine(pool: pool, counts: counts, isOpen: isOpen))]
            if isOpen { rows += ordered(shown).map { .agent($0) } }
            if counts[.asks] != nil { asking += rows } else if isFinished { finished += rows } else { others += rows }
        }
        return asking + others + finished
    }

    /// Who needs the user, then the lead; the others stay where they were.
    private static func ordered(_ agents: [SwarmAgent]) -> [SwarmAgent] {
        agents.filter { $0.state == .asks } + agents.filter { $0.state != .asks && $0.isLead } + agents.filter { $0.state != .asks && !$0.isLead }
    }
}

private extension SwarmAgent {
    func matches(_ query: String) -> Bool {
        label.localizedCaseInsensitiveContains(query) || doing.localizedCaseInsensitiveContains(query)
    }
}

private extension SwarmState {
    static let strongestFirst: [SwarmState] = [.asks, .failed, .working, .done, .resting]

    var word: String {
        switch self {
        case .asks: return "Needs you"
        case .failed: return "Failed"
        case .working: return "Working"
        case .done: return "Done"
        case .resting: return "Resting"
        }
    }

    func counted(_ count: Int) -> String {
        self == .asks ? (count == 1 ? "1 needs you" : "\(count) need you") : "\(count) \(word.lowercased())"
    }

    /// No two share a shape, so they stay apart without colour.
    var symbol: String {
        switch self {
        case .asks: return "exclamationmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .working: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        case .resting: return "circle"
        }
    }

    var listColor: Color {
        switch self {
        case .asks: return Palette.attention
        case .failed: return Palette.failed
        case .working: return Palette.working
        case .done: return Palette.running
        case .resting: return Tone.faint
        }
    }
}

// MARK: - Rows

/// Equatable, so an agent that changes redraws its own row and not a thousand.
private struct SwarmPoolLine: View, Equatable {
    let line: PoolLine
    let isSelected: Bool
    let fold: () -> Void
    let open: () -> Void
    @State private var hovering = false

    nonisolated static func == (one: SwarmPoolLine, other: SwarmPoolLine) -> Bool { one.line == other.line && one.isSelected == other.isSelected }

    var body: some View {
        HStack(spacing: Space.s) {
            Button(action: fold) {
                HStack(spacing: Space.s) {
                    Image(systemName: line.isOpen ? "chevron.down" : "chevron.right")
                        .font(Typeface.micro).foregroundStyle(Tone.muted).frame(width: Size.stateGlyph)
                    Text(line.pool.name).font(Typeface.headline).truncationMode(.middle).layoutPriority(1)
                    if line.pool.isPaused { Tag(text: "Paused").layoutPriority(1) }
                    Spacer(minLength: Space.s)
                    counts
                }
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(line.isOpen ? "Hide its makers" : "Show its makers")
            .accessibilityLabel(spoken)
            .accessibilityValue(line.isOpen ? "Open" : "Folded")
            .accessibilityAddTraits(.isHeader)
            if line.pool.isGroup {
                Button("Open", action: open).buttonStyle(.secondaryAction).fixedSize()
                    .help("Shows this ring").accessibilityLabel("Open \(line.pool.name)")
            }
        }
        .padding(.horizontal, Space.s)
        .frame(height: Size.titlebar)
        .background(isSelected ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .onHover { hovering = $0 }
        .padding(.top, Space.xs)
    }

    private var counts: some View {
        HStack(spacing: Space.m) {
            ForEach(line.parts, id: \.state) { part in
                Text(part.text).foregroundStyle(part.state == .resting ? Tone.muted : part.state.listColor)
            }
        }
        .font(Typeface.caption.monospacedDigit())
    }

    private var spoken: String {
        ([(line.pool.isGroup ? "Ring " : "Project ") + line.pool.name] + (line.pool.isPaused ? ["paused"] : []) + line.parts.map(\.text))
            .joined(separator: ", ")
    }
}

private struct SwarmAgentLine: View, Equatable {
    let agent: SwarmAgent
    let isSelected: Bool
    let open: () -> Void
    @State private var hovering = false

    nonisolated static func == (one: SwarmAgentLine, other: SwarmAgentLine) -> Bool { one.agent == other.agent && one.isSelected == other.isSelected }

    var body: some View {
        Button(action: open) {
            HStack(spacing: Space.s) {
                Image(systemName: agent.state.symbol).font(Typeface.caption).foregroundStyle(agent.state.listColor).frame(width: Size.stateGlyph)
                KindMark(kind: agent.kind).foregroundStyle(agent.kind.tint).frame(width: Size.mark)
                Text(agent.label).font(Typeface.callout.weight(.medium)).foregroundStyle(Tone.text).truncationMode(.middle).layoutPriority(1)
                if agent.isLead { Tag(text: "Lead").layoutPriority(1) }
                Text(agent.doing).font(Typeface.callout).foregroundStyle(Tone.muted).truncationMode(.tail)
                Spacer(minLength: Space.s)
                Text(agent.state.word).font(Typeface.caption.weight(.medium)).foregroundStyle(agent.state.listColor).fixedSize()
            }
            .lineLimit(1)
            .padding(.leading, Space.l + Space.xs).padding(.trailing, Space.m)
            .frame(height: Size.barHeight)
            .background(isSelected ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .needsYou(agent.state == .asks)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(agent.doing.isEmpty ? agent.label : "\(agent.label): \(agent.doing)")
        .accessibilityLabel([agent.label, agent.isLead ? "lead" : "", agent.state.word, agent.doing].filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

// MARK: - Menus

/// What the sidebar offers for this agent. The session is looked up only when the menu opens.
private struct SwarmAgentMenu: View {
    let id: String
    let store: SessionStore
    let actions: SessionActions

    var body: some View {
        if let session = store.sessions.first(where: { $0.id.uuidString == id }) {
            SessionMenu(session: session, actions: actions)
        }
    }
}

/// What the sidebar offers for this group, in the list and on the map. `id` is the pool's; a
/// project's pool has no menu.
struct SwarmPoolMenu: View {
    let id: String
    let store: SessionStore
    let actions: SessionActions?

    var body: some View {
        if let group = store.groups.first(where: { $0.id.uuidString == id }) {
            Button("Show only this ring") { store.open(group) }
            // While everything shows, `groupsInView` has every group, and none can be taken away.
            if store.showsAll || !store.groupsInView.contains(group.id) {
                Button("Show beside current") { toggleBeside(group) }
            } else if store.groupsInView.count > 1 {
                Button("Take off screen") { toggleBeside(group) }
            }
            if let actions { Button("Message everyone…") { actions.showGroupChat(group) } }
            addAgent(to: group)
            if let actions { Button("Rename…") { actions.renameGroup(group) } }
            GroupPauseItems(group: group, store: store)
            Divider()
            Button("Ungroup") { store.ungroup(group.id) }
        }
    }

    /// The page lies over the tiles: left open, nothing would seem to happen.
    private func toggleBeside(_ group: SessionGroup) {
        store.toggleBeside(group.id)
        store.place = nil
    }

    private func addAgent(to group: SessionGroup) -> some View {
        let others = store.sessions.filter { SessionStore.canGroup($0) && !group.members.contains($0.id) }
        return Menu("Add maker") {
            ForEach(others) { session in Button(session.label) { store.add(session, to: group.id) } }
        }
        .disabled(others.isEmpty)
    }
}
