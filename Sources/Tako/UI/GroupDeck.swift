import SwiftUI

/// A group in the sidebar: its agents as a small deck of cards. Whoever asks the user something
/// comes to the front with the question and its answers; the rest wait behind. The frame is gold
/// while anyone waits and green once all are done.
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
            if expanded {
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
                            .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(Tone.raised)
                                .shadow(color: Tone.shadow.opacity(cards.count > 1 ? 0.35 : 0), radius: Space.s, y: -Space.xxs))
                    }
                }
                .animation(Motion.animation(reduceMotion), value: cards.map(\.id))
            }
        }
        .padding(Space.xs)
        .background(tint(phase).opacity(lit(phase) ? 0.08 : 0), in: shape)
        .background(shape.fill(Tone.surface).shadow(color: tint(phase).opacity(lit(phase) ? 0.25 : 0), radius: Space.s))
        .overlay(shape.strokeBorder(dropping ? Tone.focus : lit(phase) ? tint(phase).opacity(0.6) : isOpen ? Tone.muted : Tone.hairline,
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
                        .foregroundStyle(lit(phase) ? tint(phase) : Tone.muted)
                        .frame(width: Size.avatar)
                    Text(group.name).font(Typeface.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: Space.xs)
                    Text(phase.text).font(Typeface.caption.weight(lit(phase) ? .semibold : .regular)).foregroundStyle(tint(phase))
                        .lineLimit(1).fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show only this group. ⌘-click shows it beside the others on screen; the grid button shows every session.")
            .accessibilityLabel("Group \(group.name), \(phase.text)")
            IconButton(symbol: expanded ? "chevron.up" : "chevron.down", help: expanded ? "Stack the cards" : "Show every card in full") {
                withAnimation(Motion.animation(reduceMotion)) { expanded.toggle() }
            }
        }
        .padding(.leading, Space.s)
        .padding(.top, Space.xxs)
        .contextMenu {
            Button("Show Only This Group") { store.open(group) }
            if !isOpen { Button("Show Beside Current") { store.toggleBeside(group.id) } }
            else if store.groupsInView.count > 1 { Button("Take Off Screen") { store.toggleBeside(group.id) } }
            Button("Message Everyone…") { actions.showGroupChat(group) }
            let others = store.sessions.filter { SessionStore.canGroup($0) && !group.members.contains($0.id) }
            Menu("Add Agent") {
                ForEach(others) { session in Button(session.label) { store.add(session, to: group.id) } }
            }
            .disabled(others.isEmpty)
            Button("Rename…") { actions.renameGroup(group) }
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

    /// Someone waits, something failed, or it is all done: the frame says so.
    private func lit(_ phase: GroupPhase) -> Bool {
        switch phase {
        case .needsYou, .failed, .done: return true
        case .working, .ready: return false
        }
    }

    private func tint(_ phase: GroupPhase) -> Color {
        switch phase {
        case .needsYou: return Palette.attention
        case .failed: return Palette.failed
        case .working: return Palette.working
        case .done: return Palette.running
        case .ready: return Tone.faint
        }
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
            Text(session.label).font(Typeface.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: Space.xs)
            StateLabel(session: session)
        }
        .padding(.horizontal, Space.s)
        .padding(.top, Space.xs)
        // The next card covers the end of this one.
        .padding(.bottom, Space.s + Space.xs)
        .background(selected ? Tone.raised : Tone.surface, in: shape)
        .overlay(shape.strokeBorder(focused ? Tone.focus : selected ? Tone.muted : Tone.hairline, lineWidth: Size.hairline))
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
            Text("Question").font(Typeface.micro).foregroundStyle(Palette.attention)
            Text(question).font(Typeface.callout).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(question)
            HStack(spacing: Space.xs) {
                Button("Reply") { store.openTerminal(session) }.buttonStyle(.primaryAction)
                Button("No Reply Needed") { session.settledReply = session.replyCount }.buttonStyle(.secondaryAction)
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
        Menu(mine == nil ? "Add to Group" : "Move to Group") {
            ForEach(store.liveGroups.filter { $0.id != mine?.id }) { group in
                Button(group.name) { store.add(session, to: group.id) }
            }
            Divider()
            Button("New Group…") { actions.newGroup(session) }
        }
        if mine == nil, !store.liveGroups.isEmpty, !store.showsAll, store.openGroupID != nil || !store.besideIDs.isEmpty {
            Button(store.groupsInView.contains(SessionGroup.none) ? "Take Independent Sessions Off Screen" : "Show Independent Sessions Beside Current") {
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
        if beside, !groups.isEmpty, !session.isSumi, !session.spec.isSubagent {
            return toggleBeside(group(of: session)?.id ?? SessionGroup.none)
        }
        if !session.isSumi, !session.spec.isSubagent, !session.isDetached { showsAll = false }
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

/// The inspector's Group tab: what the group's agents, the user and Sumi said to all of it.
struct GroupChat: View {
    let group: SessionGroup
    let store: SessionStore
    @State private var text: String

    init(group: SessionGroup, store: SessionStore) {
        self.group = group
        self.store = store
        _text = State(initialValue: store.groupDrafts[group.id] ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Text(group.address).font(Typeface.callout.weight(.semibold)).lineLimit(1)
                Text(store.members(of: group).map { "@" + $0.label }.joined(separator: ", "))
                    .font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(Space.m)
            Hairline()
            if group.messages.isEmpty {
                EmptyMessage(symbol: "bubble.left.and.bubble.right", title: "No messages yet",
                             detail: "Write to everyone here. Its agents write to each other by sending to \(group.address).")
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
            Hairline()
            HStack(alignment: .bottom, spacing: Space.s) {
                TextField("Message everyone in \(group.name)…", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Typeface.body)
                    .lineLimit(1...5)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(Typeface.caption.weight(.bold))
                        .foregroundStyle(text.isEmpty ? Tone.faint : Tone.floor)
                        .frame(width: Size.iconButton, height: Size.iconButton)
                        .background(text.isEmpty ? Tone.raised : Palette.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(text.isEmpty)
                .help("Send to everyone (Return). Agents mid-turn get it after that turn.")
                .accessibilityLabel("Send to everyone")
            }
            .padding(Space.s)
            .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .acceptsAttachments($text)
            .onChange(of: text) { store.groupDrafts[group.id] = text }
            .padding(Space.m)
        }
    }

    private func message(_ message: GroupMessage) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.xs) {
                Text(message.from.map { "@" + $0 } ?? "You").font(Typeface.caption.weight(.semibold))
                    .foregroundStyle(message.from == nil ? Palette.accent : Tone.muted)
                Text(message.date.formatted(date: .omitted, time: .shortened)).font(Typeface.caption).foregroundStyle(Tone.faint)
            }
            Text(message.text).font(Typeface.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let missed = message.missed {
                Text("Not sent to " + missed.map { "@" + $0 }.joined(separator: ", ")).font(Typeface.caption).foregroundStyle(Palette.failed)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func send() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.sayToGroup(group.id, text)
        text = ""
    }
}
