import SwiftUI

/// Naib's page: a live map of every group and agent, with the chat beside it. In a narrow window the
/// chat comes first and the map is one of the tabs. With nobody at work yet, the chat has the page.
struct SwarmPage: View {
    enum Tab: Hashable { case chat, swarm, list, plan }

    @ObservedObject var store: SessionStore
    var actions: SessionActions? = nil
    /// Drawn in place of what the store and the service say, for captures.
    var preview: SwarmSnapshot? = nil
    var opens: Tab? = nil

    var body: some View {
        if let preview {
            following { SwarmBody(store: store, actions: actions, snapshot: preview, flights: [], isStale: $0, requests: $1, plan: store.naibPlanNow, opens: opens) }
        } else {
            LiveSwarm(store: store) { snapshot, flights in
                following { SwarmBody(store: store, actions: actions, snapshot: snapshot, flights: flights, isStale: $0, requests: $1, plan: store.naibPlanNow, opens: opens) }
            }
        }
    }

    @ViewBuilder private func following(_ page: @escaping (Bool, Int) -> SwarmBody) -> some View {
        if let service = store.brain {
            FollowingService(service: service) {
                page(service.isOn && !service.session.isLive && service.status != .connecting, service.session.openApprovals.count)
            }
        } else {
            page(false, 0)
        }
    }
}

/// Draws again when the service says something.
private struct FollowingService<Content: View>: View {
    @ObservedObject var service: BrainService
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

private struct LiveSwarm<Content: View>: View {
    @StateObject private var feed: SwarmFeed
    private let content: (SwarmSnapshot, [SwarmFlight]) -> Content

    init(store: SessionStore, @ViewBuilder content: @escaping (SwarmSnapshot, [SwarmFlight]) -> Content) {
        _feed = StateObject(wrappedValue: SwarmFeed(store: store))
        self.content = content
    }

    var body: some View { content(feed.snapshot, feed.flights) }
}

// MARK: - The page

private struct SwarmBody: View {
    @ObservedObject var store: SessionStore
    let actions: SessionActions?
    let snapshot: SwarmSnapshot
    let flights: [SwarmFlight]
    /// The server can't be reached, so what shows is what was last heard.
    let isStale: Bool
    /// Open requests on the server. They are answered in the chat, and Naib's own are not on the map.
    let requests: Int
    let plan: NaibPlan
    let opens: SwarmPage.Tab?

    @State private var chosen: SwarmPage.Tab?
    @State private var focus: SwarmPlace?
    /// How often this page put words into the chat's field.
    @State private var filled = 0
    /// Why the agent dropped last didn't join.
    @State private var refusal: String?
    @AppStorage("swarmChatWidth") private var chatWidth = Double(SwarmSizes.chat)
    @AppStorage("swarmChatIsHidden") private var isChatHidden = false

    var body: some View {
        GeometryReader { page in
            if page.size.width < SwarmSizes.narrow || chatLeads {
                onePart(isWide: page.size.width >= SwarmSizes.narrow)
            } else {
                wide(page.size.width)
            }
        }
        .buttonStyle(.secondaryAction)
        .asksToReturnNaib(store)
    }

    /// Whether the chat's column has something to do here: the chat, or a step for Naib's move. A Naib that
    /// just runs on this Mac has its own panel, and a column that only says so would waste a third of the page.
    private var hasChat: Bool {
        guard let service = store.brain else { return false }
        return service.naibPlace != .mac || service.canMoveNaib || service.isOn && !service.session.isLive
            || store.naibMove.step != nil || store.naibMove.trouble != nil
    }

    /// With nobody at work the chat is where things begin, so it has the page and the map waits. Not before
    /// the server's first answer: its agents may be about to show, and the page would jump.
    private var chatLeads: Bool {
        guard snapshot.agents.isEmpty, let service = store.brain, service.naibPlace == .server else { return false }
        return service.session.state.epoch != nil || service.status != .connecting
    }

    /// One tab at a time: in a narrow window, and as long as the chat leads.
    private func onePart(isWide: Bool) -> some View {
        let all: [SwarmPage.Tab] = chatLeads ? [.chat, .plan] : hasChat ? [.chat, .swarm, .list, .plan] : [.swarm, .list, .plan]
        let picked = chosen ?? opens ?? all[0], tab = all.contains(picked) ? picked : all[0]
        return VStack(alignment: .leading, spacing: Space.m) {
            PlaceHeader(title: title, detail: detail) {
                if isWide { tabs(tab, among: all) }
                if chatLeads, let actions { Button("New maker…", action: actions.newSession) }
                openNaib
            }
            .padding(.horizontal, Space.s)
            if !isWide { tabs(tab, among: all) }
            if tab == .chat {
                NaibColumn(store: store, snapshot: snapshot, hide: nil, showGroups: { chosen = .list }, filled: filled)
                    .frame(maxWidth: SwarmSizes.leadingChat).frame(maxWidth: .infinity)
            } else {
                foldedNotices
                content(tab, chatIsTab: hasChat)
            }
        }
        .padding(.top, Space.l).padding([.horizontal, .bottom], Space.m)
    }

    /// Where no chat is on this page.
    @ViewBuilder private var openNaib: some View {
        if !hasChat, let open = store.onShowNaib { Button("Open Naib", action: open).help("Naib runs on this Mac and has its own panel") }
    }

    private func wide(_ width: CGFloat) -> some View {
        let picked = chosen ?? opens ?? .swarm
        let tab = picked == .chat ? .swarm : picked, showsChat = hasChat && !isChatHidden
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Space.m) {
                PlaceHeader(title: title, detail: detail) {
                    tabs(tab, among: [.swarm, .list, .plan])
                    openNaib
                    if hasChat, isChatHidden { Button(requests == 0 ? "Show chat" : "Show chat (\(requests))") { isChatHidden = false }.help("Show the chat with Naib") }
                }
                .padding(.horizontal, Space.s)
                if !showsChat { foldedNotices }
                content(tab, chatIsTab: false)
            }
            .padding(.top, Space.l).padding(.leading, Space.m)
            .padding(.trailing, showsChat ? 0 : Space.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if showsChat {
                ChatDivider(width: $chatWidth, most: width - SwarmSizes.leastMap)
                NaibColumn(store: store, snapshot: snapshot, hide: { isChatHidden = true }, showGroups: { chosen = .list }, filled: filled)
                    .frame(width: SwarmSizes.chat(chatWidth, most: width - SwarmSizes.leastMap))
                    .padding(.vertical, Space.s).padding(.trailing, Space.s)
            }
        }
        .padding(.bottom, Space.s)
    }

    private func tabs(_ tab: SwarmPage.Tab, among all: [SwarmPage.Tab]) -> some View {
        SegmentedTabs(options: all.map { ($0, name($0)) }, selection: Binding(get: { tab }, set: { chosen = $0 })).fixedSize()
    }

    private func name(_ tab: SwarmPage.Tab) -> String {
        switch tab {
        case .chat: return requests == 0 ? "Chat" : "Chat (\(requests))"
        case .swarm: return "Swarm"
        case .list: return "List"
        case .plan:
            let done = plan.tasks.filter { $0.status == .done }.count
            return plan.tasks.isEmpty ? "Plan" : "Plan \(done)/\(plan.tasks.count)"
        }
    }

    /// What is wrong with Naib itself shows wherever the owner is on this page.
    @ViewBuilder private var foldedNotices: some View {
        if let service = store.brain { NaibNotices(store: store, service: service) }
    }

    @ViewBuilder private func content(_ tab: SwarmPage.Tab, chatIsTab: Bool) -> some View {
        switch tab {
        case .chat, .swarm:
            if snapshot.agents.isEmpty { nobody(chatIsTab: chatIsTab) } else { map }
        case .list:
            if snapshot.agents.isEmpty { nobody(chatIsTab: chatIsTab) } else { SwarmList(snapshot: snapshot, store: store, actions: actions, open: { open($0) }) }
        case .plan:
            if plan.tasks.isEmpty {
                NaibEmpty(symbol: "list.bullet.indent", title: "No plan yet",
                          detail: "Ask Naib to plan a piece of work. Its tasks show here, with who does each and what waits for what.") {
                    Button("Ask for a plan") { ask("Help me plan a piece of work. Ask me first what it is.", chatIsTab: chatIsTab) }.buttonStyle(.primaryAction)
                }
            } else {
                NaibPlanBoard(plan: plan, select: { label in
                    if let session = store.sessions.first(where: { $0.label == label }) { store.select(session) }
                }, isPage: true)
                .glass()
            }
        }
    }

    private func nobody(chatIsTab: Bool) -> some View {
        NaibEmpty(title: "No makers yet", detail: "Ask Naib for a piece of work and it can start a ring for it. Every ring and maker shows here while it works.") {
            Button("Ask for a first ring") { ask("Start a ring of makers for a piece of work. Ask me first what it is.", chatIsTab: chatIsTab) }.buttonStyle(.primaryAction)
            if let actions { Button("New maker…", action: actions.newSession) }
        }
    }

    /// Puts the words into the chat, where they wait for Send. Words already there stay. A Naib that
    /// runs on this Mac has its own panel, and that opens instead.
    private func ask(_ words: String, chatIsTab: Bool) {
        guard store.brain?.naibPlace == .server else {
            store.onShowNaib?()
            return
        }
        if store.naibDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { store.naibDraft = words }
        if chatIsTab { chosen = .chat } else { isChatHidden = false }
        filled += 1
    }

    // MARK: - The map

    @ViewBuilder private var map: some View {
        if let refusal { NaibBanner(text: refusal) { Button("OK") { self.refusal = nil } } }
        SwarmMap(snapshot: snapshot, flights: flights, focus: $focus, open: { open($0) }, onDrop: { add($0, to: $1) }, insets: SwarmSizes.finder)
            .overlay(alignment: .topLeading) { SwarmFinder(snapshot: snapshot, asking: asking, focus: $focus).padding(Space.s) }
            .overlay(alignment: .bottomLeading) { card.padding(Space.s) }
            .onExitCommand(perform: focus == nil ? nil : { focus = nil })
    }

    @ViewBuilder private var card: some View {
        switch focus {
        case .agent(let id):
            if let agent = snapshot.agents[id] {
                if let session = store.swarmSession(id) {
                    SwarmAgentCard(session: session, agent: agent, store: store, actions: actions) { focus = nil }.id(id)
                } else {
                    SwarmCard(title: "@" + agent.label, close: { focus = nil }) { BrainNote(text: agent.doing.isEmpty ? agent.state.word : agent.doing) }
                }
            }
        case .pool(let id):
            if let pool = snapshot.pools.first(where: { $0.id == id }) {
                SwarmPoolCard(pool: pool, agents: snapshot.agents(of: pool), group: store.swarmGroup(pool), store: store, actions: actions) { focus = nil }.id(id)
            }
        case .naib, .owner, nil: EmptyView()
        }
    }

    /// As from the sidebar: the page closes and the agent or group is on screen.
    private func open(_ place: SwarmPlace) {
        switch place {
        case .agent(let id): if let session = store.swarmSession(id) { store.choose(session) }
        case .pool(let id):
            if let pool = snapshot.pools.first(where: { $0.id == id }), let group = store.swarmGroup(pool) { store.open(group) } else { focus = place }
        case .naib: if hasChat { (isChatHidden, chosen) = (false, .chat) } else { store.onShowNaib?() }
        case .owner: break
        }
    }

    /// The sidebar's "Add to group": who is in another group moves over, and the store says it when
    /// agents of this Mac and of the server can't be in one.
    private func add(_ agentID: String, to poolID: String) {
        refusal = nil
        guard let session = store.swarmSession(agentID),
              let pool = snapshot.pools.first(where: { $0.id == poolID }), let group = store.swarmGroup(pool) else {
            refusal = "That maker or ring is gone, so nothing changed."
            return
        }
        guard SessionStore.canGroup(session) else {
            refusal = "@\(session.label) can't join \(group.name): it works for another maker and stays with it."
            return
        }
        store.add(session, to: group.id)
    }

    // MARK: - In words

    /// Who waits on the owner, in the order of the pools.
    private var asking: [String] { snapshot.pools.flatMap(\.agentIDs).filter { snapshot.agents[$0]?.state == .asks } }

    private var title: String {
        let busy = snapshot.pools.filter { pool in pool.isGroup && pool.agentIDs.contains { snapshot.agents[$0]?.state == .working } }.count
        if busy > 0 { return busy == 1 ? "1 ring at work" : "\(busy) rings at work" }
        let working = snapshot.agents.values.filter { $0.state == .working }.count
        if working > 0 { return working == 1 ? "1 maker at work" : "\(working) makers at work" }
        return "Nobody is working"
    }

    private var detail: String {
        if isStale { return "Can't reach your server. You see what Sandtrout last heard." }
        let asks = asking.count
        if asks == 0, requests > 0 { return requests == 1 ? "1 request for you in the chat" : "\(requests) requests for you in the chat" }
        return asks == 0 ? "Nothing needs you right now" : asks == 1 ? "1 maker needs you" : "\(asks) makers need you"
    }
}

private enum SwarmSizes {
    static let chat: CGFloat = 370
    static let leastChat: CGFloat = 320
    static let mostChat: CGFloat = 560
    static let leastMap: CGFloat = 440
    /// The chat with the page to itself: its lines stay short enough to read.
    static let leadingChat: CGFloat = 800
    /// Below this the chat and the map don't fit side by side.
    static let narrow: CGFloat = leastMap + leastChat
    static let card: CGFloat = 320
    /// The row with the search field. The card isn't counted: it comes and goes with a click, and the
    /// groups must not move for it.
    static let finder = SwarmInsets(top: Size.button + 2 * Space.s)

    static func chat(_ width: Double, most: CGFloat) -> CGFloat { max(leastChat, min(CGFloat(width), mostChat, most)) }
}

/// The gap between map and chat. Dragging it gives one of them more room.
private struct ChatDivider: View {
    @Binding var width: Double
    let most: CGFloat
    @State private var startWidth: CGFloat?
    @State private var hovering = false

    var body: some View {
        Color.clear
            .frame(width: Space.m)
            .frame(maxHeight: .infinity)
            .overlay {
                RoundedRectangle(cornerRadius: Radius.line)
                    .fill(hovering || startWidth != nil ? Tone.muted : .clear)
                    .frame(width: Space.xxs, height: Space.xxl)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = startWidth ?? SwarmSizes.chat(width, most: most)
                    startWidth = start
                    width = Double(SwarmSizes.chat(Double(start - drag.translation.width), most: most))
                }
                .onEnded { _ in startWidth = nil })
            .accessibilityElement()
            .accessibilityLabel("Width of the chat")
            .accessibilityValue("\(Int(SwarmSizes.chat(width, most: most))) points")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? Space.xl : -Space.xl
                width = Double(SwarmSizes.chat(Double(SwarmSizes.chat(width, most: most) + step), most: most))
            }
    }
}

// MARK: - Finding someone

/// Goes to a group or agent by name, and from one that needs the owner to the next.
private struct SwarmFinder: View {
    let snapshot: SwarmSnapshot
    let asking: [String]
    @Binding var focus: SwarmPlace?
    @State private var text = ""
    @FocusState private var isFocused: Bool
    private static let mostShown = 6

    private struct Match: Identifiable {
        let place: SwarmPlace
        let name: String
        let home: String
        var id: SwarmPlace { place }
    }

    var body: some View {
        let found = isFocused ? matches : []
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                TextField("Find a ring or maker", text: $text)
                    .textFieldStyle(.plain).font(Typeface.body)
                    .padding(.horizontal, Space.m)
                    .frame(width: 200, height: Size.button)
                    .fieldWell(focused: isFocused)
                    .focused($isFocused)
                    .onSubmit { if let first = matches.first { go(first) } }
                if !asking.isEmpty {
                    Button("Next question (\(asking.count))", action: nextQuestion).help("Go to the next maker that needs you")
                }
            }
            if isFocused, !text.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    if found.isEmpty { BrainNote(text: "No ring or maker has that name.").padding(Space.s) }
                    ForEach(found) { match in
                        Button { go(match) } label: {
                            HStack(spacing: Space.s) {
                                Text(match.name).font(Typeface.body).foregroundStyle(Tone.text)
                                Spacer(minLength: Space.s)
                                Text(match.home).font(Typeface.caption).foregroundStyle(Tone.muted)
                            }
                            .lineLimit(1)
                            .padding(.horizontal, Space.s)
                            .frame(minHeight: Size.button)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NaibPressStyle(radius: Radius.control))
                    }
                }
                .padding(Space.xs)
                .frame(width: SwarmSizes.card)
                .floatingSurface()
            }
        }
    }

    /// Names that start with the words come before names that have them inside.
    private var matches: [Match] {
        let wanted = text.trimmingCharacters(in: CharacterSet(charactersIn: " @#")).lowercased()
        guard !wanted.isEmpty else { return [] }
        let pools = snapshot.pools.filter { $0.name.lowercased().contains(wanted) }
            .map { Match(place: .pool($0.id), name: $0.name, home: $0.isGroup ? "Ring" : "Project") }
        let agents = snapshot.pools.flatMap { pool in
            snapshot.agents(of: pool).filter { $0.label.lowercased().contains(wanted) }
                .map { Match(place: .agent($0.id), name: "@" + $0.label, home: pool.name) }
        }
        let all = pools + agents
        let starts: (Match) -> Bool = { $0.name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "@")).hasPrefix(wanted) }
        return Array((all.filter(starts) + all.filter { !starts($0) }).prefix(Self.mostShown))
    }

    private func go(_ match: Match) {
        focus = match.place
        (text, isFocused) = ("", false)
    }

    private func nextQuestion() {
        guard !asking.isEmpty else { return }
        var next = 0
        if case .agent(let id) = focus, let now = asking.firstIndex(of: id) { next = (now + 1) % asking.count }
        focus = .agent(asking[next])
    }
}

// MARK: - Cards

private struct SwarmCard<Content: View>: View {
    let title: String
    var kind: SessionKind? = nil
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                if let kind { AgentAvatar(kind: kind) }
                Text(title).font(Typeface.headline).foregroundStyle(Tone.text).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Space.s)
                IconButton(symbol: "xmark", help: "Close this card", action: close)
            }
            content
        }
        .padding(Space.m)
        .frame(width: SwarmSizes.card, alignment: .leading)
        .floatingSurface()
    }
}

private struct SwarmAgentCard: View {
    @ObservedObject var session: TerminalSession
    let agent: SwarmAgent
    let store: SessionStore
    let actions: SessionActions?
    let close: () -> Void

    var body: some View {
        SwarmCard(title: "@" + session.label, kind: session.kind, close: close) {
            HStack(spacing: Space.s) {
                StateLabel(session: session)
                if agent.isLead { StatePill(text: "Lead", tint: Tone.muted) }
            }
            if !agent.doing.isEmpty {
                Text(agent.doing).font(Typeface.callout).foregroundStyle(agent.state == .asks ? Palette.attention : Tone.text)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if let said = session.lastReply, !said.isEmpty, said != agent.doing {
                Text(said).font(Typeface.callout).foregroundStyle(Tone.muted).lineLimit(4).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A request of the service is answered right here, a question in a terminal over there.
            if session.isOnBrain, let service = store.brain { BrainOpenRequests(session: session, service: service) }
            SwarmMessageField(prompt: "Message @\(session.label)", send: { send($0) })
            HStack(spacing: Space.s) {
                Button("Open") { store.choose(session) }.help("Show this maker's terminal")
                Spacer(minLength: 0)
                if let actions {
                    Menu {
                        if session.isChromeHelper { ChromeHelperMenu(session: session) } else { SessionMenu(session: session, actions: actions) }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("More for @\(session.label)")
                }
            }
        }
    }

    /// Nil once Sandtrout has it. A busy agent gets it when its turn ends.
    private func send(_ text: String) -> String? {
        guard let sent = session.sendFollowUp(text, now: false) else { return "There was nothing to send." }
        guard sent.accepted else { return "Not sent: " + (sent.outcome.failure ?? sent.reply) }
        store.messagesChanged()
        return nil
    }
}

private struct SwarmPoolCard: View {
    let pool: SwarmPool
    let agents: [SwarmAgent]
    /// Nil for the agents of a project that are in no group.
    let group: SessionGroup?
    @ObservedObject var store: SessionStore
    let actions: SessionActions?
    let close: () -> Void

    var body: some View {
        SwarmCard(title: pool.name, close: close) {
            SwarmProgress(agents: agents, standing: group.map { store.swarmStanding($0) } ?? "In no ring")
            if let group, let reason = store.pauseReason(group) { BrainNote(text: "Paused because: " + reason) }
            if let lead = agents.first(where: \.isLead) { BrainNote(text: "Led by @\(lead.label)") }
            else if let group, store.isLedByNaib(group) { BrainNote(text: "Led by Naib") }
            if let group {
                SwarmMessageField(prompt: "Message everyone in \(group.name)") { send($0, to: group) }
                HStack(spacing: Space.s) {
                    Button("Open ring") { store.open(group) }
                    GroupPauseItems(group: group, store: store)
                    Spacer(minLength: 0)
                    Menu { SwarmPoolMenu(id: pool.id, store: store, actions: actions) } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("More for \(group.name)")
                }
            }
        }
    }

    private func send(_ text: String, to group: SessionGroup) -> String? {
        guard let missed = store.sayToGroup(group.id, text) else { return "There was nobody to send it to." }
        if missed.isEmpty { return nil }
        if missed.count >= store.everyone(in: group).count { return "Nobody got this message. Your text is still here, so you can send it again." }
        // The others have it, so sending the same words again would reach them twice.
        return "Sent, but not to " + missed.map { "@" + $0 }.joined(separator: ", ") + ". Write to them separately."
    }
}

/// One line to an agent or a group. The words stay until they are taken.
private struct SwarmMessageField: View {
    let prompt: String
    /// Why it wasn't sent, or nil.
    let send: (String) -> String?
    @State private var text = ""
    @State private var trouble: String?
    @FocusState private var isFocused: Bool

    private var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .bottom, spacing: Space.s) {
                TextField(prompt, text: $text, axis: .vertical)
                    .textFieldStyle(.plain).font(Typeface.body).lineLimit(1...4)
                    .frame(minHeight: Size.button)
                    .focused($isFocused)
                    .onSubmit(submit)
                Button("Send", action: submit).disabled(isBlank).help("Send (Return). Whoever is busy gets it when their turn ends.")
            }
            .padding(.leading, Space.m).padding([.vertical, .trailing], Space.xs)
            .fieldWell(focused: isFocused)
            if let trouble { BrainNote(text: trouble, tint: Palette.attention) }
        }
    }

    private func submit() {
        guard !isBlank else { return }
        trouble = send(text)
        if trouble == nil { text = "" }
    }
}

// MARK: - Groups in the chat

/// The groups that matter now, live, after the last line of the chat. All of them are on the map and
/// in the list.
struct SwarmGroupCards: View {
    let snapshot: SwarmSnapshot
    @ObservedObject var store: SessionStore
    let showAll: () -> Void
    private static let mostShown = 3
    private static let mostMarks = 8

    var body: some View {
        let groups = snapshot.pools.filter(\.isGroup)
        let shown = groups.map { ($0, rank($0)) }.sorted { $0.1 < $1.1 }.prefix(Self.mostShown).map(\.0)
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                ForEach(shown) { pool in if let group = store.swarmGroup(pool) { card(pool, group) } }
                if groups.count > shown.count { Button("Show all \(groups.count) rings", action: showAll) }
            }
        }
    }

    /// Asking, then failed, working, and the rest.
    private func rank(_ pool: SwarmPool) -> Int {
        let states = Set(snapshot.agents(of: pool).map(\.state))
        return states.contains(.asks) ? 0 : states.contains(.failed) ? 1 : states.contains(.working) ? 2 : 3
    }

    private func card(_ pool: SwarmPool, _ group: SessionGroup) -> some View {
        let agents = snapshot.agents(of: pool)
        return VStack(alignment: .leading, spacing: Space.s) {
            Text(pool.name).font(Typeface.headline).foregroundStyle(Tone.text).lineLimit(1).truncationMode(.middle)
            SwarmProgress(agents: agents, standing: store.swarmStanding(group))
            HStack(spacing: Space.xxs) {
                ForEach(agents.prefix(Self.mostMarks)) { agent in AgentAvatar(kind: agent.kind, dimmed: agent.state == .resting).help("@" + agent.label) }
                if agents.count > Self.mostMarks { Text("+\(agents.count - Self.mostMarks)").font(Typeface.caption).foregroundStyle(Tone.muted) }
                Spacer(minLength: Space.s)
                Button("Open ring") { store.open(group) }.accessibilityLabel("Open ring \(pool.name)")
            }
        }
        .padding(Space.m)
        .needsYou(agents.contains { $0.state == .asks }, radius: Radius.pane)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
    }
}

/// How many of a group are done, as a line and in words.
private struct SwarmProgress: View {
    let agents: [SwarmAgent]
    let standing: String

    var body: some View {
        let done = agents.filter { $0.state == .done }.count
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Text(standing).foregroundStyle(agents.contains { $0.state == .asks } ? Palette.attention : Tone.muted)
                Spacer(minLength: Space.s)
                Text("\(done) of \(agents.count) done").foregroundStyle(Tone.muted).monospacedDigit()
            }
            .font(Typeface.caption).lineLimit(1)
            Meter(fraction: agents.isEmpty ? 0 : Double(done) / Double(agents.count)).accessibilityHidden(true)
        }
    }
}

// MARK: - From the map to what is behind it

private extension SwarmSnapshot {
    func agents(of pool: SwarmPool) -> [SwarmAgent] { pool.agentIDs.compactMap { agents[$0] } }
}

private extension SwarmState {
    var word: String {
        switch self {
        case .asks: return "Needs you"
        case .working: return "Working"
        case .done: return "Done"
        case .resting: return "Resting"
        case .failed: return "Failed"
        }
    }
}

private extension SessionStore {
    func swarmSession(_ id: String) -> TerminalSession? { sessions.first { $0.id.uuidString == id } }

    func swarmGroup(_ pool: SwarmPool) -> SessionGroup? {
        pool.isGroup ? groups.first { $0.id.uuidString == pool.id } : nil
    }

    func swarmStanding(_ group: SessionGroup) -> String { pauseTitle(group) ?? phase(of: group).text }
}
