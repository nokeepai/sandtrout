import SwiftUI

/// A group in the sidebar: its agents as a small deck of cards. Whoever asks the user something
/// comes to the front with the question and its answers; the rest wait behind. The frame is gold
/// while anyone waits and red when something failed; done, only its word and check are green.
struct GroupDeck: View {
    let group: SessionGroup
    let store: SessionStore
    let actions: SessionActions
    let helpers: SidebarHelpers
    let tree: SidebarGroups
    @State private var expanded = false
    @State private var dropping = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.pane, style: .continuous) }
    private var isOpen: Bool { !store.showsAll && store.groupsInView.contains(group.id) }

    var body: some View {
        let phase = store.phase(of: group)
        let cards = store.cardOrder(of: group)
        VStack(alignment: .leading, spacing: Space.xs) {
            header(phase)
            if let reason = store.pauseReason(group) {
                Text(reason).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(2).help(reason)
                    .padding(.leading, Space.s + Size.avatar + Space.s).padding(.trailing, Space.s)
                    .accessibilityLabel("Paused because: \(reason)")
            }
            if cards.isEmpty {
                Text(store.everyone(in: group).isEmpty ? "Nobody works in it now" : "Its makers show as subagents")
                    .font(Typeface.caption).foregroundStyle(Tone.muted)
                    .padding(.leading, Space.s + Size.avatar + Space.s).padding(.bottom, Space.xs)
            } else if expanded {
                // The order ⌘1–9 counts in.
                ForEach(store.members(of: group)) { full($0) }
            } else {
                VStack(spacing: -Space.s) {
                    ForEach(cards.dropLast()) { session in
                        BackCard(session: session, store: store, actions: actions)
                            .grouping(session, in: store)
                    }
                    if let front = cards.last {
                        full(front)
                            .background(CardBase(wash: Tone.surface))
                    }
                }
                .animation(Motion.animation(reduceMotion), value: cards.map(\.id))
            }
        }
        .padding(Space.xs)
        .background(Tone.surface, in: shape)
        .overlay(shape.strokeBorder(dropping ? Tone.focus : isUrgent(phase) ? tint(phase).opacity(0.6) : isOpen ? Tone.muted : Tone.hairline,
                                    lineWidth: Size.hairline))
        .dropDestination(for: String.self) { items, _ in
            let dropped = store.draggedSessions(items)
            dropped.forEach { store.add($0, to: group.id) }
            return !dropped.isEmpty
        } isTargeted: { dropping = $0 }
        .padding(.bottom, Space.xs)
    }

    private func header(_ phase: GroupPhase) -> some View {
        HStack(spacing: Space.s) {
            Button {
                if NSEvent.modifierFlags.contains(.command) { store.toggleBeside(group.id) } else { store.open(group) }
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: isOpen ? "rectangle.stack.fill" : "rectangle.stack")
                        .font(Typeface.callout)
                        .foregroundStyle(Tone.muted)
                        .frame(width: Size.avatar)
                    Text(group.name).font(Typeface.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: Space.xs)
                    if phase == .done, store.pauseTitle(group) == nil {
                        StateGlyph(state: .idle, done: true).accessibilityHidden(true)
                    }
                    Text(store.pauseTitle(group) ?? phase.text).font(Typeface.caption.weight(lit(phase) ? .medium : .regular)).foregroundStyle(tint(phase))
                        .lineLimit(1).fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show only this ring. ⌘-click shows it beside the others on screen; the grid button shows every session.")
            .accessibilityLabel("Ring \(group.name), \(store.pauseTitle(group) ?? phase.text)")
            IconButton(symbol: expanded ? "chevron.up" : "chevron.down", help: expanded ? "Stack the cards" : "Show every card in full") {
                withAnimation(Motion.animation(reduceMotion)) { expanded.toggle() }
            }
        }
        .padding(.leading, Space.s)
        .padding(.top, Space.xxs)
        .contextMenu {
            Button("Show only this ring") { store.open(group) }
            if !isOpen { Button("Show beside current") { store.toggleBeside(group.id) } }
            else if store.groupsInView.count > 1 { Button("Take off screen") { store.toggleBeside(group.id) } }
            Button("Message everyone…") { actions.showGroupChat(group) }
            let others = store.sessions.filter { SessionStore.canGroup($0) && !group.members.contains($0.id) }
            Menu("Add maker") {
                ForEach(others) { session in Button(session.label) { store.add(session, to: group.id) } }
            }
            .disabled(others.isEmpty)
            Button("Rename…") { actions.renameGroup(group) }
            GroupPauseItems(group: group, store: store)
            Divider()
            Button("Ungroup") { store.ungroup(group.id) }
        }
    }

    @ViewBuilder private func full(_ session: TerminalSession) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            AgentRow(session: session, store: store, actions: actions)
                .grouping(session, in: store)
            if let question = session.askedInReply { PlainQuestion(session: session, store: store, question: question) }
            AgentBelongings(session: session, store: store, actions: actions, helpers: helpers, tree: tree)
        }
        .id(session.id)
    }

    /// Someone waits or something failed: the frame says so.
    private func isUrgent(_ phase: GroupPhase) -> Bool { lit(phase) && phase != .done }

    /// These and "All done" have a word that stands out.
    private func lit(_ phase: GroupPhase) -> Bool {
        switch phase {
        case .needsYou, .failed, .done: return true
        case .working, .unheard, .queued, .ready: return false
        }
    }

    private func tint(_ phase: GroupPhase) -> Color {
        switch phase {
        case .needsYou: return Palette.attention
        case .failed: return Palette.failed
        case .working, .queued: return Palette.working
        case .unheard: return Palette.attention
        case .done: return Palette.running
        case .ready: return Tone.faint
        }
    }
}

/// A card's own ground in the deck: solid under its wash, so the card behind doesn't show through.
private struct CardBase: View {
    let wash: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        shape.fill(Tone.deep).overlay(shape.fill(wash)).overlay(shape.strokeBorder(Tone.hairline, lineWidth: Size.hairline))
    }
}

/// A card behind the front one: who it is and how it's doing.
private struct BackCard: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        let selected = store.selectedID == session.id
        HStack(spacing: Space.s) {
            AgentAvatar(kind: session.kind)
            Text(session.label).font(Typeface.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: Space.xs)
            StateLabel(session: session)
        }
        .padding(.horizontal, Space.s)
        .padding(.top, Space.xs)
        // The next card covers the end of this one.
        .padding(.bottom, Space.s + Space.xs)
        .background(CardBase(wash: selected ? Tone.raised : Tone.surface))
        .overlay(shape.strokeBorder(focused ? Tone.focus : selected ? Tone.muted : .clear, lineWidth: Size.hairline))
        .contentShape(Rectangle())
        // A tap, not a button: a button would take the press that starts a drag.
        .onTapGesture { store.choose(session, beside: NSEvent.modifierFlags.contains(.command)) }
        .focusable(interactions: .activate)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            store.choose(session)
            return .handled
        }
        .contextMenu { SessionMenu(session: session, actions: actions) }
        .padding(.horizontal, Space.s)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.cloudAwareReadout)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) { store.choose(session) }
    }
}

/// A question an agent ended its turn on, in plain words, so there are no options to click.
private struct PlainQuestion: View {
    let session: TerminalSession
    let store: SessionStore
    let question: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Question").font(Typeface.caption.weight(.medium)).foregroundStyle(Palette.attention)
            Text(question).font(Typeface.callout).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(question)
            HStack(spacing: Space.xs) {
                Button("Reply") { store.openTerminal(session) }.buttonStyle(.primaryAction)
                Button("No reply needed") { session.settledReply = session.replyCount }.buttonStyle(.secondaryAction)
            }
        }
        .padding(.leading, Space.s + Size.avatar + Space.s)
        .padding([.trailing, .bottom], Space.s)
    }
}

/// The group part of an agent's menu.
struct GroupItems: View {
    let session: TerminalSession
    let store: SessionStore
    let actions: SessionActions

    var body: some View {
        let mine = store.group(of: session)
        Menu(mine == nil ? "Add to ring" : "Move to ring") {
            ForEach(store.liveGroups.filter { $0.id != mine?.id }) { group in
                Button(group.name) { store.add(session, to: group.id) }
            }
            Divider()
            Button("New ring…") { actions.newGroup(session) }
        }
        if mine == nil, !store.liveGroups.isEmpty, !store.showsAll, store.openGroupID != nil || !store.besideIDs.isEmpty {
            Button(store.groupsInView.contains(SessionGroup.none) ? "Take independent sessions off screen" : "Show independent sessions beside current") {
                store.toggleBeside(SessionGroup.none)
            }
        }
        if let mine { Button("Remove from “\(mine.name)”") { store.removeFromGroup(session) } }
    }
}

extension SessionStore {
    /// A card in the sidebar was clicked: a grouped agent shows with its group, any
    /// other with those in no group.
    /// `beside` (⌘-click) puts those beside what the canvas shows instead, or takes them away.
    func choose(_ session: TerminalSession, beside: Bool = false) {
        if beside, !groups.isEmpty, !session.isNaib, !session.spec.isSubagent {
            return toggleBeside(group(of: session)?.id ?? SessionGroup.none)
        }
        if !session.isNaib, !session.spec.isSubagent, !session.isDetached { showsAll = false }
        select(session)
    }

    /// Cards are dragged as "@label", which also reads right when dropped into a terminal.
    func draggedSessions(_ items: [String]) -> [TerminalSession] {
        items.compactMap { item in item.hasPrefix("@") ? sessions.first { "@" + $0.label == item && Self.canGroup($0) } : nil }
    }
}

/// Drag an agent's card onto another to put the two in a group.
private struct Grouping: ViewModifier {
    let session: TerminalSession
    let store: SessionStore
    @State private var dropping = false

    func body(content: Content) -> some View {
        content
            .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(dropping ? Tone.focus : .clear))
            .draggable("@" + session.label)
            .dropDestination(for: String.self) { items, _ in
                let dropped = store.draggedSessions(items).filter { $0.id != session.id }
                guard !dropped.isEmpty, SessionStore.canGroup(session) else { return false }
                if let group = store.group(of: session) { dropped.forEach { store.add($0, to: group.id) } }
                else { store.createGroup(of: [session] + dropped) }
                return true
            } isTargeted: { dropping = $0 }
    }
}

extension View {
    func grouping(_ session: TerminalSession, in store: SessionStore) -> some View { modifier(Grouping(session: session, store: store)) }
}

/// The inspector's Group tab: what the group's agents, the user and Naib said to all of it.
struct GroupChat: View {
    let group: SessionGroup
    let store: SessionStore
    @ObservedObject private var deliveries: GroupDeliveries
    @State private var text: String
    @State private var problem: String?
    @State private var page = Page.messages
    @FocusState private var focused: Bool

    /// Of a group on the server. One of this Mac's own has messages alone.
    enum Page: String, CaseIterable { case messages = "Messages", board = "Board" }

    init(group: SessionGroup, store: SessionStore, page: Page = .messages) {
        _page = State(initialValue: page)
        self.group = group
        self.store = store
        self.deliveries = store.groupDeliveries
        _text = State(initialValue: store.groupDrafts[group.id] ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Text(group.address).font(Typeface.headline).lineLimit(1)
                Text(store.members(of: group).map { "@" + $0.label }.joined(separator: ", "))
                    .font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(Space.m)
            if let brain = store.brain, let id = store.brainGroup(group.id) {
                HStack {
                    SegmentedTabs(options: Page.allCases.map { ($0, $0.rawValue) }, selection: $page)
                    Spacer(minLength: 0)
                }
                .padding([.horizontal, .bottom], Space.m)
                switch page {
                case .messages:
                    BrainTalkView(brain: brain, group: id, address: group.address, agent: serverMember)
                    composer
                case .board:
                    BrainBoardView(brain: brain, store: store, scope: .group(id), agent: serverMember)
                }
            } else {
                ownMessages
                composer
            }
        }
    }

    @ViewBuilder private var ownMessages: some View {
        if group.messages.isEmpty {
            EmptyMessage(symbol: "bubble.left.and.bubble.right", title: "No messages yet",
                         detail: "Write below to reach every maker in this ring. They reach each other at \(group.address).")
                .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.m) {
                    ForEach(group.messages) { message(_: $0) }
                }
                .padding(Space.m)
            }
            .defaultScrollAnchor(.bottom)
        }
    }

    /// Any of them when all are on the server: they share its files, so one copy is enough.
    private var serverMember: TerminalSession? {
        let members = store.members(of: group)
        return members.allSatisfy(\.isOnBrain) ? members.first : nil
    }

    private var composer: some View {
        let busy = store.members(of: group).contains { $0.state == .working || $0.state == .starting }
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: Space.s) {
            TextField("Message everyone in \(group.name)…", text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(Typeface.body).lineLimit(1...5)
                .focused($focused)
                .onSubmit { send(now: false) }
            if let problem {
                Text(problem).font(Typeface.caption).foregroundStyle(Palette.failed)
            }
            HStack(spacing: Space.s) {
                Spacer(minLength: 0)
                if busy {
                    Button("After turn") { send(now: false) }
                        .buttonStyle(.secondaryAction)
                        .help("Wait for each busy maker to finish (Return)")
                }
                Button(busy ? "Send now" : "Send") { send(now: busy) }
                    .buttonStyle(.primaryAction)
                    .keyboardShortcut(focused && busy ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .help(busy ? "Send to everyone as soon as each prompt is safe (⌘Return)" : "Send to everyone (Return)")
            }
            .disabled(blank)
        }
        .padding(Space.m)
        .well()
        .acceptsAttachments($text, for: serverMember)
        .onChange(of: text) { store.groupDrafts[group.id] = text; problem = nil }
        .padding(Space.m)
    }

    private func message(_ message: GroupMessage) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.xs) {
                Text(message.from.map { "@" + $0 } ?? "You").font(Typeface.caption.weight(.semibold))
                    .foregroundStyle(message.from == nil ? Tone.text : Tone.muted)
                Text(message.date.formatted(date: .omitted, time: .shortened)).font(Typeface.caption).foregroundStyle(Tone.faint)
            }
            Text(message.text).font(Typeface.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let missed = message.missed {
                Text("Not sent to " + missed.map { "@" + $0 }.joined(separator: ", ")).font(Typeface.caption).foregroundStyle(Palette.failed)
            }
            if let rows = deliveries.recipients[message.id] {
                GroupDeliveryLine(rows: rows, store: store)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func send(now: Bool) {
        guard let missed = store.sayToGroup(group.id, text, now: now),
              missed.count < store.everyone(in: group).count else {
            problem = "Nobody got this message. Your text is still here, so you can send it again."
            return
        }
        text = ""
        store.groupDrafts[group.id] = nil
    }
}

private struct GroupDeliveryLine: View {
    let rows: [GroupDeliveries.Recipient]
    let store: SessionStore
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(rows) { row in
                let agent = store.sessions.first { $0.id == row.id }
                Button {
                    guard let agent else { return }
                    store.select(agent)
                    store.inspectorTab = .activity
                } label: {
                    HStack {
                        Text("@" + (agent?.label ?? row.label)).lineLimit(1)
                        Spacer(minLength: Space.xs)
                        Tag(text: row.outcome.receiptName, tint: SentMessagesSection.tint(row.outcome))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(agent == nil)
                .help(row.outcome.failure ?? (agent == nil ? "Session closed" : "Show maker activity"))
            }
        } label: {
            Text(GroupDeliveries.summary(rows))
                .foregroundStyle(rows.contains { $0.outcome.failure != nil } ? Palette.failed : Tone.muted)
        }
        .font(Typeface.caption)
    }
}
