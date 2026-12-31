import SwiftUI

/// Naib's place in the window: the map of everyone at work, with the chat beside it.
struct NaibChatView: View {
    @ObservedObject var store: SessionStore
    /// The window's, for the menus of the agents and groups shown.
    var actions: SessionActions? = nil

    var body: some View { SwarmPage(store: store, actions: actions) }
}

/// Naib beside the map, or by itself in a narrow window. On the server: what needs the owner, the
/// chat and the groups in it. On this Mac: the step that moves it there.
struct NaibColumn: View {
    @ObservedObject var store: SessionStore
    let snapshot: SwarmSnapshot
    /// Folds the chat away. Nil where it has the page to itself.
    var hide: (() -> Void)?
    let showGroups: () -> Void
    /// Goes up when the page has put words into the field: it takes them, and the cursor.
    var filled = 0

    var body: some View {
        if let service = store.brain {
            NaibServiceColumn(store: store, service: service, snapshot: snapshot, hide: hide, showGroups: showGroups, filled: filled)
        }
    }
}

private struct NaibServiceColumn: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BrainService
    let snapshot: SwarmSnapshot
    let hide: (() -> Void)?
    let showGroups: () -> Void
    let filled: Int

    var body: some View {
        if service.naibPlace == .server {
            NaibThereView(store: store, service: service, snapshot: snapshot, hide: hide, showGroups: showGroups, filled: filled)
        } else {
            // Its parts are panes of their own, so this column has none round them.
            VStack(spacing: Space.m) {
                NaibColumnHeader(standing: service.naibPlace == .moving ? "Its move isn't finished" : "On this Mac", mood: .resting, hide: hide) { EmptyView() }
                NaibNotices(store: store, service: service)
                NaibMoveView(store: store, service: service)
            }
        }
    }
}

/// Says in the middle of the room there is why nothing shows, with what helps.
struct NaibEmpty<Actions: View>: View {
    var symbol = SidebarPlace.naib.symbol
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions
    private static var widest: CGFloat { 340 }

    var body: some View {
        VStack(spacing: Space.s) {
            Image(systemName: symbol).font(Typeface.title.weight(.light)).foregroundStyle(Tone.muted).accessibilityHidden(true)
            Text(title).font(Typeface.title).foregroundStyle(Tone.text)
            Text(detail).font(Typeface.body).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) { actions }.padding(.top, Space.s)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: Self.widest)
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Who this is and how it's doing, over the chat.
private struct NaibColumnHeader<Actions: View>: View {
    let standing: String
    let mood: KuronamiMark.Mood
    let hide: (() -> Void)?
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: Space.s) {
            KuronamiMark(mood: mood).frame(width: Size.button, height: Size.button).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Naib").font(Typeface.headline).foregroundStyle(Tone.text).accessibilityAddTraits(.isHeader)
                Text(standing).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.s)
            actions
            if let hide { IconButton(symbol: "sidebar.trailing", help: "Hide the chat", action: hide) }
        }
        .padding(.horizontal, Space.l).padding(.vertical, Space.m)
    }
}

extension View {
    /// Asks before Naib leaves the server. The page holds it, so it shows with the chat folded too.
    func asksToReturnNaib(_ store: SessionStore) -> some View { modifier(NaibReturnDialog(store: store)) }
}

private struct NaibReturnDialog: ViewModifier {
    @ObservedObject var store: SessionStore

    func body(content: Content) -> some View {
        content.confirmationDialog("Bring Naib back to this Mac?", isPresented: $store.naibMove.asksToReturn) {
            if store.brain?.session.isLive == true {
                Button("Bring Naib back") { Task { await store.bringNaibBack() } }
            } else {
                Button("Bring Naib back without the server") { Task { await store.bringNaibBack(withoutServer: true) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(store.brain?.session.isLive == true
                ? "Naib stops on your server and goes on here, with its memory, plan and notes. Your makers on the server keep working. From then on, Naib rests whenever this Mac sleeps."
                : store.brain?.naibPlace == .moving
                    ? "Naib goes on here with everything it had. It may also be running on your server already, so its plan starts nothing until Sandtrout reaches the server. If Naib is running there, Sandtrout stops that one."
                    : "Sandtrout can't reach your server, so what Naib learned there stays there for now. Naib goes on here with the plan from before it moved. The one on your server may still be working, so the plan here starts nothing until Sandtrout reaches the server and stops that one.")
        }
    }
}

/// What has to be known or answered about Naib itself: a move under way, no connection, a question of
/// its own, a turn that failed. Over the chat, or over the map while the chat is folded away.
struct NaibNotices: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BrainService

    private var state: BrainState { service.session.state }

    var body: some View {
        if let step = store.naibMove.step, step != .looking { progress(step) }
        if let trouble = store.naibMove.trouble {
            NaibBanner(text: trouble) { Button("OK") { store.naibMove.trouble = nil } }
        }
        if service.naibPlace == .server { standing }
    }

    private func progress(_ step: NaibMove.Step) -> some View {
        HStack(spacing: Space.s) {
            ProgressView().controlSize(.small)
            Text(step == .returning ? "Bringing Naib back…" : step == .restarting ? "Starting Naib again…" : "Moving Naib…").font(Typeface.callout)
            Spacer(minLength: 0)
        }
        .modifier(NaibNotice())
    }

    @ViewBuilder private var standing: some View {
        if !service.session.isLive {
            if service.status != .connecting || state.epoch != nil {
                NaibBanner(text: BrainWords.unreachable(service.status) + (state.epoch == nil ? "" : " You see what Sandtrout last heard.")) {
                    if service.isOn { Button("Try again") { service.tryAgain() } } else { Button("Turn on") { service.setOn(true) } }
                    Button("Bring Naib back…") { store.naibMove.asksToReturn = true }
                }
            }
        } else if let naib = state.naib, naib.isOpen {
            switch naib.state {
            case .needsYou where !service.session.openApprovals.contains { $0.agentID == naib.id && $0.holdsAgent }:
                NaibQuestion(store: store, service: service, naib: naib)
            case .failed:
                NaibBanner(text: "Naib's last turn failed: " + BrainWords.clean(naib.lastError ?? "it gave no reason").trimmingCharacters(in: CharacterSet(charactersIn: ". ")) + ". Write to it again, or look in its terminal.") { Button("Open terminal") { store.onShowNaib?() } }
            default: EmptyView()
            }
        } else if store.naibMove.step == nil {
            NaibBanner(text: "Naib isn't running on your server. Start it to write to it again.") { Button("Start Naib") { store.startNaib() } }
        }
    }
}

/// The pane a line about Naib stands on, above the chat.
private struct NaibNotice: ViewModifier {
    var needsYou = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Space.l).padding(.vertical, Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .needsYou(needsYou, radius: Radius.pane)
            .modifier(NaibGround())
            .padding(.horizontal, Space.m)
    }
}

extension EnvironmentValues {
    /// The chat's own pane is under it, and glass doesn't lie on glass.
    var isOnNaibPane: Bool {
        get { self[OnNaibPaneKey.self] }
        set { self[OnNaibPaneKey.self] = newValue }
    }
}

private struct OnNaibPaneKey: EnvironmentKey {
    static let defaultValue = false
}

private struct NaibGround: ViewModifier {
    @Environment(\.isOnNaibPane) private var isOnPane

    @ViewBuilder func body(content: Content) -> some View {
        if isOnPane {
            content.background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
        } else {
            content.glass()
        }
    }
}

/// One line across the top that says what is wrong, with what helps.
struct NaibBanner<Actions: View>: View {
    let text: String
    @ViewBuilder let actions: Actions

    var body: some View {
        // Beside the words where they fit on one line, else under them.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s) {
                words
                Spacer(minLength: Space.s)
                actions
            }
            VStack(alignment: .leading, spacing: Space.s) {
                words
                HStack(spacing: Space.s) { actions }
            }
        }
        .modifier(NaibNotice())
    }

    private var words: some View {
        Text(text).font(Typeface.callout).foregroundStyle(Palette.attention).fixedSize(horizontal: false, vertical: true)
    }
}

/// What Naib asks in its terminal. The choices are here when the service could read them all; else, and for
/// words of the owner's own, the terminal is one click away.
private struct NaibQuestion: View {
    let store: SessionStore
    let service: BrainService
    let naib: BrainAgent
    @State private var question: BrainQuestion?
    @State private var trouble: String?
    @State private var isAnswering = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text(question == nil ? "Naib needs an answer in its terminal: " + BrainWords.clean(naib.reason ?? "it has a question") : "Naib has a question for you")
                    .font(Typeface.callout.weight(.medium)).foregroundStyle(Palette.attention).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.s)
                Button("Open terminal") { store.onShowNaib?() }
            }
            if let question {
                Text(question.text).font(Typeface.headline).foregroundStyle(Tone.text).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: Space.xs) {
                    ForEach(question.options) { option in
                        Button { choose(option, of: question) } label: {
                            VStack(alignment: .leading, spacing: Space.xxs) {
                                Text(option.label).font(Typeface.body).foregroundStyle(Tone.text)
                                if let detail = option.detail { Text(detail).font(Typeface.caption).foregroundStyle(Tone.muted) }
                            }
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(NaibChoiceStyle())
                        .disabled(isAnswering)
                    }
                }
            }
            if let trouble { BrainNote(text: trouble, tint: Palette.attention) }
        }
        .modifier(NaibNotice(needsYou: true))
        // The questions of one form follow each other without a word from the service.
        .task(id: naib.stateSince) {
            while !Task.isCancelled {
                await look()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func look() async {
        guard !isAnswering else { return }
        let now: BrainQuestion?
        if case .gave(let json) = await service.read(.question(agent: naib.id)) { now = BrainQuestion(json["question"]) } else { now = nil }
        if now != question { (question, trouble) = (now, nil) }
    }

    private func choose(_ option: BrainQuestion.Option, of question: BrainQuestion) {
        guard !isAnswering else { return }
        isAnswering = true
        Task {
            let why = await store.whyNotOnBrain(.choose(agent: naib.id, question: question.id, option: option.id))
            isAnswering = false
            await look()
            trouble = why
        }
    }
}

/// A choice as wide as its card. A capsule button holds one line, and an answer may take several.
private struct NaibChoiceStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Choice(configuration: configuration) }

    private struct Choice: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
            configuration.label
                .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                .frame(maxWidth: .infinity, minHeight: Size.barHeight, alignment: .leading)
                .background(hovering && !configuration.isPressed ? Tone.raised : Tone.surface, in: shape)
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - On the server

private struct NaibThereView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BrainService
    let snapshot: SwarmSnapshot
    let hide: (() -> Void)?
    let showGroups: () -> Void
    let filled: Int
    @State private var topHeight: CGFloat = 0
    @State private var highestTop = Self.mostTop
    private static let mostTop: CGFloat = 380

    private var state: BrainState { service.session.state }
    private var isWorking: Bool { state.naib?.state == .working && service.session.isLive }

    var body: some View {
        VStack(spacing: Space.s) {
            header
            NaibNotices(store: store, service: service)
            if state.epoch == nil {
                waiting
            } else {
                // Scrolls by itself, so that what needs the owner stays in sight above the chat.
                ScrollView {
                    NaibNeedsYou(store: store, service: service)
                        .padding(.horizontal, Space.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
                }
                .frame(height: min(topHeight, highestTop))
                NaibLines(lines: state.naibChat, session: store.naib, isWorking: isWorking, activity: state.naib?.activity.map(BrainWords.clean)) {
                    SwarmGroupCards(snapshot: snapshot, store: store, showAll: showGroups)
                }
                NaibInput(store: store, isReady: service.session.isLive && state.naib?.isOpen == true, isFirst: state.naibChat.isEmpty)
                    .id(filled)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(\.isOnNaibPane, true)
        .clipShape(RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
        .glass()
        .liveRing(isWorking, radius: Radius.pane)
        // In a low window the chat keeps most of the height.
        .onGeometryChange(for: CGFloat.self) { min(Self.mostTop, ($0.size.height * 0.4).rounded()) } action: { highestTop = $0 }
    }

    private var header: some View {
        NaibColumnHeader(standing: standing, mood: isWorking ? .working : state.naib?.state == .needsYou ? .needsYou : .resting, hide: hide) {
            IconButton(symbol: "terminal", help: "Open Naib's terminal") { store.onShowNaib?() }
            Menu {
                Button("Bring Naib back to this Mac…") { store.naibMove.asksToReturn = true }.disabled(store.naibMove.step != nil)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More for Naib")
        }
    }

    private var standing: String {
        guard service.session.isLive else { return "On your server, not connected right now" }
        switch state.naib?.state {
        case .working: return "Working on your server"
        case .starting: return "Starting on your server"
        case .idle: return "Ready on your server"
        case .needsYou: return "Waiting for your answer"
        case .failed: return "Its last turn failed"
        case .unknown: return "On your server, but not heard from lately"
        case .exited, nil: return "Not running"
        }
    }

    @ViewBuilder private var waiting: some View {
        if service.status == .connecting {
            VStack(spacing: Space.s) {
                ProgressView()
                Text("Connecting to your server…").font(Typeface.callout).foregroundStyle(Tone.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            NaibEmpty(title: "Naib is on your server", detail: "Your chat shows here as soon as Sandtrout reaches the server. Naib can keep working there meanwhile.") { EmptyView() }
        }
    }
}

/// What only the owner can answer, from any agent.
private struct NaibNeedsYou: View {
    let store: SessionStore
    @ObservedObject var service: BrainService

    /// Questions in a terminal, which have no request to answer here.
    private var asking: [TerminalSession] {
        let held = Set(service.session.openApprovals.filter(\.holdsAgent).compactMap(\.agentID))
        return store.sessions.filter { $0.isOnBrain && !$0.isNaib && $0.needsUserAttention && $0.spec.brain?.agent.map(held.contains) != true }
    }

    var body: some View {
        let requests = service.session.openApprovals, asking = asking
        VStack(alignment: .leading, spacing: Space.s) {
            if !requests.isEmpty || !asking.isEmpty {
                SectionHeader("Needs you") { Text(String(requests.count + asking.count)).monospacedDigit() }
                    .padding(.horizontal, Space.s)
            }
            ForEach(requests) { request in
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    BrainRequestRow(service: service, approval: request, now: context.date).modifier(NaibCard(isLit: true))
                }
            }
            ForEach(asking) { session in
                HStack(spacing: Space.s) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text("@" + session.label).font(Typeface.headline)
                        BrainNote(text: session.state.detail ?? "It needs your answer in its terminal.")
                    }
                    Spacer(minLength: Space.s)
                    Button("Open terminal") { store.select(session) }
                }
                .padding(Space.m)
                .modifier(NaibCard(isLit: true))
            }
            BrainTroubles(service: service, agent: nil, isForAll: true)
        }
    }
}

private struct NaibCard: ViewModifier {
    var isLit = false

    func body(content: Content) -> some View {
        content.needsYou(isLit, radius: Radius.pane).modifier(NaibGround())
    }
}

// MARK: - The chat

/// The chat and its field share one column, narrow enough to read.
private let chatWidth: CGFloat = 760
private let mostLinesShown = 200
private let chatEnd = "end"

private struct NaibLines<Cards: View>: View {
    let lines: [NaibLine]
    let session: TerminalSession?
    let isWorking: Bool
    let activity: String?
    /// The groups at work, after the last line.
    @ViewBuilder let cards: Cards
    /// Whoever reads older lines isn't pulled down by a new one.
    @State private var atEnd = true

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.l) {
                    if lines.isEmpty {
                        EmptyMessage(symbol: SidebarPlace.naib.symbol, title: "Say hello to Naib", detail: "It can start makers, follow their work and lead a plan. What you write to each other shows here.")
                    }
                    if lines.count > mostLinesShown { BrainNote(text: "Older messages are in Naib's terminal.") }
                    ForEach(lines.suffix(mostLinesShown)) { NaibLineView(line: $0).equatable() }
                    cards
                    if isWorking { BrainNote(text: "Naib is working" + (activity.map { ": " + $0 } ?? "…"), tint: Palette.working) }
                    Color.clear.frame(height: 1).id(chatEnd)
                }
                .frame(maxWidth: chatWidth)
                .padding(.horizontal, Space.l).padding(.vertical, Space.s)
                .frame(maxWidth: .infinity)
            }
            .opensLinks(from: session)
            .onAppear { reader.scrollTo(chatEnd, anchor: .bottom) }
            .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY >= $0.contentSize.height - Space.xl } action: { _, near in atEnd = near }
            .onChange(of: lines.last?.id) { if atEnd || lines.last?.isOwners == true { reader.scrollTo(chatEnd, anchor: .bottom) } }
            .onChange(of: isWorking) { if atEnd { reader.scrollTo(chatEnd, anchor: .bottom) } }
            .overlay(alignment: .bottom) {
                if !atEnd {
                    Button("Jump to latest") { reader.scrollTo(chatEnd, anchor: .bottom) }
                        .background(Tone.deep, in: Capsule())
                        .padding(Space.m)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }
}

private struct NaibLineView: View, Equatable {
    let line: NaibLine

    var body: some View {
        VStack(alignment: line.isOwners ? .trailing : .leading, spacing: Space.xs) {
            if line.isOwners {
                // The owner's own words show as they were written.
                Text(line.text).font(Typeface.body).textSelection(.enabled)
                    .lineSpacing(Space.xxs)
                    .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                    .background(Tone.raised, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
            } else {
                ChatText(text: line.text)
            }
            if let standing { Text(standing).font(Typeface.caption).foregroundStyle(isBad ? Palette.attention : Tone.faint) }
        }
        .frame(maxWidth: .infinity, alignment: line.isOwners ? .trailing : .leading)
        .padding(line.isOwners ? .leading : .trailing, Space.xxl)
        .accessibilityElement(children: .combine)
        .accessibilityLabel((line.isOwners ? "You: " : "Naib: ") + line.text + (standing.map { ". " + $0 } ?? ""))
        .help(line.at.formatted(date: .abbreviated, time: .shortened))
    }

    private var standing: String? {
        switch line.step {
        case .arrived: return nil
        case .waiting: return "Waiting until Naib can read it"
        case .unsure: return "This may not have arrived. Check Naib's terminal before you send it again"
        case .refused(let why): return "Not sent: " + why
        }
    }

    private var isBad: Bool {
        switch line.step {
        case .arrived, .waiting: return false
        case .unsure, .refused: return true
        }
    }
}

private struct NaibInput: View {
    @ObservedObject var store: SessionStore
    let isReady: Bool
    /// Nothing was said yet.
    let isFirst: Bool
    @State private var text = ""
    @State private var trouble: String?
    @State private var isSending = false
    @FocusState private var isFocused: Bool

    /// They fill the field and wait for Send, so a first click starts nothing.
    private static let firstQuestions = ["What is everyone working on?", "Does anything need me?", "Help me plan a piece of work"]

    /// Agents whose name goes on from the "@…" at the end of the text.
    private var offered: [String] { NaibMention.offers(for: text, among: store.sessions.filter { $0.kind.isAgent && !$0.isNaib }.map(\.label)) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let trouble { BrainNote(text: trouble, tint: Palette.attention).padding(.horizontal, Space.l) }
            if isFirst, isReady, isBlank {
                FlowLayout(spacing: Space.xs) {
                    ForEach(Self.firstQuestions, id: \.self) { question in Button(question) { (text, isFocused) = (question, true) } }
                }
            }
            if isFocused, !offered.isEmpty {
                FlowLayout(spacing: Space.xs) {
                    ForEach(offered, id: \.self) { label in Button("@" + label) { text = NaibMention.complete(text, with: label) } }
                    Text("Press Tab for the first").font(Typeface.caption).foregroundStyle(Tone.faint)
                }
            }
            HStack(alignment: .bottom, spacing: Space.s) {
                TextField("Ask Naib, or type @ for a maker", text: $text, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...8).font(Typeface.body)
                    .frame(minHeight: Size.button)
                    .focused($isFocused)
                    .onSubmit(send)
                    .onKeyPress(.tab) {
                        guard let first = offered.first else { return .ignored }
                        text = NaibMention.complete(text, with: first)
                        return .handled
                    }
                if let naib = store.naib, naib.isOnBrain, naib.state == .working {
                    let refusal = store.turnStopRefusal(naib)
                    Button("Stop") { store.stopTurn(naib) }.disabled(refusal != nil).help(refusal ?? TurnStop.help)
                }
                if isSending { ProgressView().controlSize(.small).frame(height: Size.button).accessibilityLabel("Sending") }
                Button("Send", action: send).buttonStyle(.primaryAction).help("Send (Return)").disabled(!isReady || isSending || isBlank)
            }
            .padding(.leading, Space.l).padding([.vertical, .trailing], Space.s)
            // One line high it is a capsule; with more lines its corners stay.
            .well(Radius.panel)
            .overlay(CapsuleEdge(radius: Radius.panel).ink(isFocused ? Tone.focus : .clear))
        }
        .frame(maxWidth: chatWidth)
        .padding([.horizontal, .bottom], Space.m)
        .frame(maxWidth: .infinity)
        .onAppear { (text, isFocused) = (store.naibDraft, true) }
        .onChange(of: text) { store.naibDraft = text }
    }

    private var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The text stays until the service has it.
    private func send() {
        guard isReady, !isSending, !isBlank else { return }
        let sent = text
        (isSending, trouble) = (true, nil)
        Task {
            trouble = await store.writeToNaib(sent.trimmingCharacters(in: .whitespacesAndNewlines))
            if trouble == nil {
                if text == sent { text = "" }
                if store.naibDraft == sent { store.naibDraft = "" }
            }
            isSending = false
        }
    }
}

/// Completing an agent's name after an @ in the chat.
enum NaibMention {
    private static func begun(_ text: String) -> String? {
        guard let word = text.split(whereSeparator: \.isWhitespace).last, text.hasSuffix(word), word.hasPrefix("@") else { return nil }
        return String(word.dropFirst()).lowercased()
    }

    static func offers(for text: String, among labels: [String]) -> [String] {
        guard let begun = begun(text) else { return [] }
        return Array(labels.filter { $0.lowercased().hasPrefix(begun) && $0.lowercased() != begun }.sorted().prefix(5))
    }

    static func complete(_ text: String, with label: String) -> String {
        guard let begun = begun(text) else { return text }
        return text.dropLast(begun.count) + label + " "
    }
}
