import SwiftUI

/// One live view of the desk. Look up a project, return to a queue, or jump directly
/// to a waiting agent. Refresh ages while the card is open, with one git read at open.
struct StandupView: View {
    @ObservedObject var store: SessionStore
    let dismiss: () -> Void
    @State private var git: [UUID: (stat: DiffStat?, dirty: Int?)] = [:]
    @State private var selection: UUID?
    @State private var query = ""
    @State private var followUp = false
    @FocusState private var focused: Bool
    @FocusState private var searching: Bool

    static let width: CGFloat = 468

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            panel(store.standupRows(git: git, now: context.date), now: context.date)
        }
        .frame(width: Self.width)
        .foregroundStyle(Tone.text)
        .onAppear {
            focused = true
            store.probeStandupGit { git = $0 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Standup")
    }

    private func panel(_ rows: [StandupRow], now: Date) -> some View {
        let shown = rows.filter { $0.matches(query) && (!followUp || $0.needsFollowUp) }
        let active = shown.first(where: { $0.id == selection }) ?? shown.first
        return VStack(spacing: 0) {
            header(rows)
            if rows.count > 5 || searching || !query.isEmpty || followUp { filters(rows, active: active) }
            if rows.isEmpty {
                EmptyMessage(symbol: "person.2", title: "No makers yet",
                             detail: "Start one with ⌘N or from the sidebar to see its progress.")
                    .frame(height: 160)
            } else if shown.isEmpty {
                VStack(spacing: Space.l) {
                    EmptyMessage(symbol: "magnifyingglass", title: "No matching makers",
                                 detail: "Clear the search or turn off the follow-up filter.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Show all makers") { query = ""; followUp = false; focused = true }.buttonStyle(.secondaryAction)
                    Spacer(minLength: 0)
                }
                .frame(height: max(Self.listHeight(rows), 200))
            } else {
                list(shown, selected: active?.id, now: now).frame(height: Self.listHeight(rows))
            }
            footer(active)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onChange(of: shown.map(\.id), initial: true) { _, ids in
            if let selection, ids.contains(selection) { return }
            selection = ids.first
        }
        .onKeyPress(.downArrow) { move(1, in: shown); return .handled }
        .onKeyPress(.upArrow) { move(-1, in: shown); return .handled }
        .onKeyPress(keys: [.return]) { press in
            guard press.modifiers.isEmpty || press.modifiers == .command else { return .ignored }
            open(active, activity: press.modifiers == .command)
            return .handled
        }
        .onKeyPress(.escape) {
            if query.isEmpty && !followUp { dismiss() }
            else { query = ""; followUp = false; focused = true }
            return .handled
        }
    }

    private func header(_ rows: [StandupRow]) -> some View {
        let cost = rows.compactMap(\.cost).reduce(0, +)
        let waiting = rows.filter { $0.group == .needsYou && !$0.delegated }.count
        let working = rows.filter { $0.group == .working }.count
        var summary = ["\(rows.count) maker\(rows.count == 1 ? "" : "s")"]
        if working > 0 { summary.append("\(working) working") }
        if waiting > 0 { summary.append("\(waiting) need\(waiting == 1 ? "s" : "") you") }
        if cost > 0 { summary.append(String(format: "$%.2f", cost)) }
        return HStack(spacing: Space.s) {
            Text("Standup").font(Typeface.title).accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.s)
            Text(summary.joined(separator: " · ")).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
        }
        .padding(.horizontal, Space.l + Space.xxs)
        .frame(height: 48)
    }

    private func filters(_ rows: [StandupRow], active: StandupRow?) -> some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.xs) {
                Image(systemName: "magnifyingglass").foregroundStyle(Tone.muted)
                TextField("Maker, ring or project", text: $query)
                    .focused($searching).textFieldStyle(.plain).font(Typeface.callout)
                    .accessibilityLabel("Find a maker, ring or project")
                    .onSubmit { open(active) }
                if !query.isEmpty { IconButton(symbol: "xmark.circle.fill", help: "Clear search") { query = "" } }
            }
            .padding(.horizontal, Space.m).frame(height: Size.barHeight)
            .fieldWell(focused: searching)
            Button { followUp.toggle() } label: {
                Label("Follow up \(rows.filter(\.needsFollowUp).count)",
                      systemImage: followUp ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(Typeface.callout.weight(.medium)).foregroundStyle(followUp ? Tone.text : Tone.muted)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(followUp ? .isSelected : [])
            .help("Waiting, failed, queued, unread or ready for review")
        }
        .padding(.horizontal, Space.l).padding(.bottom, Space.s)
    }

    private func list(_ rows: [StandupRow], selected: UUID?, now: Date) -> some View {
        let counts = Dictionary(grouping: rows, by: \.group).mapValues(\.count)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.xxs) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index == 0 || rows[index - 1].group != row.group {
                            SectionHeader(row.group.title) { Text(String(counts[row.group] ?? 0)).monospacedDigit() }
                                .padding(.horizontal, Space.s + 2)
                                .padding(.top, index == 0 ? Space.xs : Space.m)
                                .padding(.bottom, Space.xs)
                        }
                        Button { open(row) } label: {
                            StandupRowView(row: row, selected: row.id == selected, now: now)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAction(named: "Show activity") { open(row, activity: true) }
                        .contextMenu {
                            Button("Show activity") { open(row, activity: true) }
                            Button("Go to maker") { open(row) }
                        }
                        .id(row.id)
                    }
                }.padding(Space.s)
            }
            .onChange(of: selected) { _, new in if let new { proxy.scrollTo(new) } }
        }
    }

    static func listHeight(_ rows: [StandupRow]) -> CGFloat {
        var height = Space.s * 2
        for (index, row) in rows.enumerated() {
            if index == 0 || rows[index - 1].group != row.group { height += (index == 0 ? 24 : 32) + Space.xxs }
            height += 32 + Space.xxs
            if let blocker = row.blocker { height += blocker.count > 60 ? 32 : 17 } else if row.doing != nil { height += 17 }
            if row.todosTotal > 0 || row.diff != nil || (row.uncommitted ?? 0) > 0 { height += 18 }
        }
        return min(height, 438)
    }

    private func footer(_ active: StandupRow?) -> some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.xs) { KeyboardHint(keys: "↑↓"); Text("Move") }
            HStack(spacing: Space.xs) { KeyboardHint(keys: "↵"); Text("Go to maker") }
            Spacer()
            Button { open(active, activity: true) } label: {
                HStack(spacing: Space.xs) { KeyboardHint(keys: "⌘↵"); Text("Activity") }
            }.buttonStyle(.plain).keyboardShortcut(.return, modifiers: .command).disabled(active == nil)
            HStack(spacing: Space.xs) { KeyboardHint(keys: "⌘J"); Text("Next waiting") }
        }
        .font(Typeface.caption)
        .foregroundStyle(Tone.muted)
        .padding(.horizontal, Space.l + Space.xxs)
        .frame(height: Size.titlebar)
    }

    private func move(_ offset: Int, in rows: [StandupRow]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection } ?? 0
        selection = rows[max(0, min(index + offset, rows.count - 1))].id
    }

    private func open(_ row: StandupRow?, activity: Bool = false) {
        guard let row, let session = store.sessions.first(where: { $0.id == row.id }) else { return }
        dismiss()
        store.select(session)
        if activity {
            NSApp.sendAction(#selector(AppDelegate.showAgentActivity(_:)), to: nil, from: nil)
        }
    }
}

/// One agent: name, state and for how long, cost; then what it's doing or what blocks it; then
/// its todos, diff and uncommitted files.
struct StandupRowView: View {
    let row: StandupRow
    var selected = false
    var now = Date()
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.s) {
                StatusDot(state: row.silence != nil ? .idle : row.job == nil ? row.state : .working, size: 6)
                Text(row.label).font(Typeface.headline).lineLimit(1).truncationMode(.middle)
                if row.cloud { Tag(text: "VM", tint: Palette.working) }
                if row.queued > 0 { Tag(text: "\(row.queued) queued", tint: Palette.attention) }
                if row.readyForReview { Tag(text: "Review", tint: Palette.running) }
                else if row.unread { Tag(text: "New", tint: Palette.working) }
                Text(stateText).font(Typeface.caption.monospacedDigit()).foregroundStyle(stateColor).lineLimit(1).fixedSize()
                Spacer(minLength: Space.s)
                if let cost = row.cost, cost > 0 {
                    Text(String(format: "$%.2f", cost)).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.faint)
                }
            }
            if let blocker = row.blocker {
                Text(blocker)
                    .font(Typeface.callout)
                    .foregroundStyle(row.group == .failed ? Palette.failed : row.group == .needsYou ? Palette.attention : Tone.muted)
                    .lineLimit(2)
                    .padding(.leading, Space.l)
            } else if let doing = row.doing {
                Text(verbatim: doing).font(Typeface.callout).foregroundStyle(Tone.muted).lineLimit(1).truncationMode(.tail)
                    .padding(.leading, Space.l)
            }
            if hasFacts {
                HStack(spacing: Space.s) {
                    if row.todosTotal > 0 {
                        Tag(text: "\(row.todosDone)/\(row.todosTotal) todos", tint: row.todosDone == row.todosTotal ? Palette.running : Tone.muted)
                            .help(row.currentTodo.map { "Now: " + $0 } ?? "All todos done")
                    }
                    if row.shared && (row.diff != nil || (row.uncommitted ?? 0) > 0) {
                        Text("Shared folder").font(Typeface.micro).foregroundStyle(Tone.muted)
                    }
                    if let diff = row.diff {
                        DiffCount(added: diff.added, removed: diff.removed)
                        Text("\(diff.files) file\(diff.files == 1 ? "" : "s")").font(Typeface.micro).foregroundStyle(Tone.faint)
                    }
                    if let dirty = row.uncommitted, dirty > 0 {
                        Text("\(dirty) uncommitted").font(Typeface.micro).foregroundStyle(Tone.faint)
                    }
                    if let unpushed = row.unpushed, unpushed > 0 {
                        Text("\(unpushed) unpushed").font(Typeface.micro).foregroundStyle(Tone.faint)
                    }
                    if let note = row.changesNote {
                        Text(note).font(Typeface.micro).foregroundStyle(Tone.faint).lineLimit(1).truncationMode(.tail)
                    }
                    if let current = row.currentTodo, row.todosTotal > 0 {
                        Text(current).font(Typeface.micro).foregroundStyle(Tone.faint).lineLimit(1).truncationMode(.tail)
                    }
                }
                .padding(.leading, Space.l)
            }
        }
        .padding(.horizontal, Space.s + 2)
        .padding(.vertical, Space.s - 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        // Naib handles a delegated one, so it doesn't wait for the user.
        .needsYou(row.group == .needsYou && !row.delegated)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var hasFacts: Bool {
        row.todosTotal > 0 || row.diff != nil || (row.uncommitted ?? 0) > 0 || (row.unpushed ?? 0) > 0 || row.changesNote != nil
    }

    private var stateText: String {
        if let silence = row.silence { return "Unknown · " + silence.age(now: now) }
        if now.timeIntervalSince(row.since) < 5 {
            if row.asleep { return "Asleep" }
            if let job = row.job { return job }
            if case .needsInput = row.state { return "Waiting" }
            if row.state == .idle && !row.idle { return "Just finished" }
            return row.state.phrase
        }
        let since = elapsed(since: row.since, now: now)
        if row.asleep { return "Asleep \(since)" }
        if let job = row.job { return "\(job) \(since)" }
        if row.idle { return "Idle" }
        switch row.state {
        case .needsInput: return "Waiting \(since)"
        case .working: return "Working \(since)"
        case .starting: return "Starting \(since)"
        case .idle: return "Done \(since) ago"
        default: return row.state.phrase + " · \(since) ago"
        }
    }

    private var stateColor: Color {
        switch row.group {
        case .needsYou: return Palette.attention
        case .failed: return Palette.failed
        case .withNaib, .working: return Palette.working
        case .done, .unknown: return Tone.faint
        }
    }

    private var accessibilityText: String {
        var parts = [row.label, stateText]
        if row.cloud { parts.append("on the VM") }
        if row.queued > 0 { parts.append("\(row.queued) queued") }
        if row.readyForReview { parts.append("ready for review") }
        if row.unread { parts.append("unread") }
        if let blocker = row.blocker { parts.append(blocker) } else if let doing = row.doing { parts.append(doing) }
        if row.todosTotal > 0 { parts.append("\(row.todosDone) of \(row.todosTotal) todos") }
        if let diff = row.diff { parts.append("\(diff.added) added, \(diff.removed) removed") }
        if let unpushed = row.unpushed, unpushed > 0 { parts.append("\(unpushed) unpushed") }
        if let note = row.changesNote { parts.append(note) }
        if let cost = row.cost, cost > 0 { parts.append(String(format: "$%.2f", cost)) }
        return parts.joined(separator: ", ")
    }
}
