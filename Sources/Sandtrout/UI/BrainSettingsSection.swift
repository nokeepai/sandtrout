import SwiftUI

/// The owner's own press on a button that answers a request. Only the buttons in this file can make
/// one, so no agent's tool, `ht` command, Naib or Phone Mode can answer: the compiler won't let them.
struct BrainOwnerClick {
    fileprivate init() {}
}

/// Settings › Your server › Server service: the switch, how the connection is, and what the service on the
/// server knows. While it is off only the switches show.
struct BrainSettingsSection: View {
    @ObservedObject var service: BrainService

    var body: some View {
        SettingsGroup(BrainWords.title) {
            serviceRow
            if service.isOn, service.session.state.epoch != nil { BrainRecordsView(service: service) }
            SettingsDivider()
            naibRow
        }
        .buttonStyle(.secondaryAction)
    }

    private var serviceRow: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SettingsLine(title: "Use the service on my server", detail: "Works while this Mac sleeps. Off: its makers go on without showing here.",
                         more: BrainWords.about) {
                Toggle("Use the service on my server", isOn: Binding(get: { service.isOn }, set: { service.setOn($0) }))
                    .labelsHidden().toggleStyle(.inkSwitch)
            }
            if service.isOn { statusLine }
            if let notice = service.notice { BrainNote(text: notice, tint: Palette.attention) }
        }
        .settingsRow()
    }

    private var statusLine: some View {
        HStack(spacing: Space.m) {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                BrainNote(text: BrainWords.status(service.status, now: context.date), tint: tint)
            }
            Spacer(minLength: Space.m)
            switch service.status {
            case .refused(_, needsNewToken: true): Button("Sign in again") { service.signInAgain() }
            case .off, .connecting, .connected: EmptyView()
            case .noServer, .notInstalled, .notRunning, .lost, .refused: Button("Try again") { service.tryAgain() }
            }
        }
    }

    private var tint: Color {
        switch service.status {
        case .connected: return Palette.running
        case .off, .connecting: return Tone.muted
        case .noServer, .notInstalled, .notRunning, .lost, .refused: return Palette.attention
        }
    }

    private var naibRow: some View {
        SettingsLine(title: BrainWords.naibTitle, detail: naibNote) {
            Toggle(BrainWords.naibTitle, isOn: Binding(get: { service.naibPlace != .mac }, set: { _ in showNaib() }))
                .labelsHidden().toggleStyle(.inkSwitch)
                .disabled(service.naibPlace == .mac && !service.canMoveNaib)
        }
        .settingsRow()
    }

    private var naibNote: String {
        switch service.naibPlace {
        case .server: return BrainWords.naibAway
        case .moving: return BrainWords.naibMoving
        case .mac: return service.canMoveNaib ? BrainWords.naibReady : BrainWords.naibNotReady
        }
    }

    /// The switch only leads to the step, which says what will happen and asks.
    private func showNaib() {
        guard let store = TerminalSessionFactory.store else { return }
        if service.naibPlace != .mac { store.naibMove.asksToReturn = true }
        store.place = .naib
        NSApp.mainWindow?.makeKeyAndOrderFront(nil)
    }
}

private struct BrainRowPadding: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, Space.m).padding(.vertical, Space.s)
    }
}

/// A small line under a name.
struct BrainNote: View {
    let text: String
    var tint: Color = Tone.muted

    var body: some View {
        Text(text).font(Typeface.caption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }
}

/// Requests first, then agents, groups and the messages that wait. After a lost connection it shows
/// what was last heard, and nothing can be answered or sent.
private struct BrainRecordsView: View {
    @ObservedObject var service: BrainService
    /// Longer lists say how many more there are.
    private static let mostRows = 30

    private var state: BrainState { service.session.state }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            VStack(alignment: .leading, spacing: 0) {
                requests(service.session.openApprovals, now: context.date)
                if !service.troubles().isEmpty { BrainTroubles(service: service, agent: nil).settingsRow() }
                agents(state.liveAgents, now: context.date)
                groups(state.allGroups)
                messages(state.waitingMessages, now: context.date)
            }
        }
        SettingsDivider()
        BrainMessageField(service: service)
    }

    @ViewBuilder private func requests(_ all: [BrainApproval], now: Date) -> some View {
        ForEach(all.prefix(Self.mostRows)) { approval in
            BrainRequestRow(service: service, approval: approval, now: now)
                .needsYou(true)
                .padding(.horizontal, Space.s)
                .padding(.bottom, Space.s)
        }
        more(all.count, "requests")
    }

    @ViewBuilder private func agents(_ all: [BrainAgent], now: Date) -> some View {
        heading("Makers", all.count)
        if all.isEmpty { BrainNote(text: "No makers run in the service now.").padding(.horizontal, Space.l).padding(.vertical, Space.xs) }
        ForEach(all.prefix(Self.mostRows)) { agent in
            line("@" + BrainWords.clean(agent.label), BrainWords.agent(agent, now: now), agent.note.map(BrainWords.clean),
                 tint: agent.state == .needsYou ? Palette.attention : Tone.muted)
        }
        more(all.count, "agents")
    }

    @ViewBuilder private func groups(_ all: [BrainGroup]) -> some View {
        if !all.isEmpty { heading("Rings", all.count) }
        ForEach(all.prefix(Self.mostRows)) { group in
            line("#" + BrainWords.clean(group.name), BrainWords.group(group, agents: state.agents, news: state.groupNews[group.id]), nil)
        }
        more(all.count, "groups")
    }

    @ViewBuilder private func messages(_ all: [BrainMessage], now: Date) -> some View {
        if !all.isEmpty { heading("Waiting messages", all.count) }
        ForEach(all.prefix(Self.mostRows)) { message in
            line("To @" + BrainWords.clean(message.target), BrainWords.message(message), BrainWords.clean(message.text),
                 tint: message.state == .uncertain ? Palette.attention : Tone.muted)
        }
        more(all.count, "messages")
    }

    @ViewBuilder private func more(_ count: Int, _ what: String) -> some View {
        if count > Self.mostRows { BrainNote(text: "And \(count - Self.mostRows) more \(what).").padding(.horizontal, Space.l).padding(.vertical, Space.xs) }
    }

    private func heading(_ title: String, _ count: Int) -> some View {
        SectionHeader(title) { Text(String(count)).monospacedDigit() }
            .padding(.horizontal, Space.l)
            .padding(.top, Space.m)
            .padding(.bottom, Space.xs)
    }

    private func line(_ name: String, _ status: String, _ note: String?, tint: Color = Tone.muted) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(name).font(Typeface.callout).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: Space.s)
                Text(status).font(Typeface.caption).foregroundStyle(tint).multilineTextAlignment(.trailing)
            }
            if let note, !note.isEmpty {
                Text(note).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(2)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.xs)
        .accessibilityElement(children: .combine)
    }
}

/// One request with everything it asks for, and the answers it allows.
struct BrainRequestRow: View {
    @ObservedObject var service: BrainService
    let approval: BrainApproval
    let now: Date
    /// Open while the owner writes terms of their own, or why not.
    @State private var writing: Writing?
    @State private var values: [[String]: String] = [:]
    @State private var why = ""
    /// A long one was opened in full. Before that there is no yes.
    @State private var isRead = false

    private enum Writing { case terms, refusal }

    private var isLong: Bool {
        let shown = approval.action.map { BrainJSON.object($0.terms) } ?? approval.detail
        return [shown, approval.choices.contains(.always) ? approval.lastingRule : nil].compactMap { $0 }.contains(where: BrainDetailText.isLong)
    }

    private var mayAllow: Bool { isRead || !isLong }

    /// Sent, and the service hasn't said yes to it yet.
    private var isPending: Bool { service.session.commands.contains { $0.approval == approval.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(Typeface.headline)
            BrainNote(text: asked)
            if let action = approval.action {
                if !action.terms.isEmpty { BrainDetailText(json: .object(action.terms), isWhole: $isRead) }
                if let reason = action.reason { BrainNote(text: "In its own words: " + BrainWords.clean(reason)) }
                if writing == .terms { terms(of: action) }
            } else if let detail = approval.detail {
                BrainDetailText(json: detail, isWhole: $isRead)
            }
            if writing == .refusal {
                TextField("Why not? (optional)", text: $why).font(Typeface.body).settingsField().onSubmit { deny() }
            }
            if approval.isCut {
                BrainNote(text: approval.isForAction ? "You can only say no here: this version of Sandtrout can't show the whole request. A newer Sandtrout may be able to."
                              : "You can only deny it here, because this isn't the whole request. To allow it, answer in the maker's own terminal.",
                          tint: Palette.attention)
            }
            if approval.choices.contains(.always), let rule = approval.lastingRule {
                BrainNote(text: "“Always allow” also allows this from now on:")
                BrainDetailText(json: rule, isWhole: $isRead)
            }
            buttons
        }
        .modifier(BrainRowPadding())
        .onExitCommand { (writing, values, why) = (nil, [:], "") }
    }

    /// One field for each term the owner may change.
    private func terms(of action: BrainAction) -> some View {
        ForEach(action.changeable, id: \.self) { path in
            let old = action.value(at: path) ?? ""
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(BrainWords.term(path)).font(Typeface.caption).foregroundStyle(Tone.muted)
                TextField(BrainWords.term(path), text: Binding(get: { values[path] ?? old }, set: { values[path] = $0 }), axis: .vertical)
                    .font(Typeface.body).lineLimit(1...8).settingsField()
            }
        }
    }

    /// Only what was really changed; nil when a number is none.
    private func changed(_ action: BrainAction) -> [String: BrainJSON]? {
        action.changed(values.filter { $0.value != action.value(at: $0.key) })
    }

    private func deny() {
        let reason = why.trimmingCharacters(in: .whitespacesAndNewlines)
        service.answer(approval, .deny, terms: BrainTerms(reason: reason.isEmpty ? nil : String(reason.prefix(500))), click: BrainOwnerClick())
    }

    private var title: String {
        if approval.action != nil { return BrainWords.clean(approval.summary) }
        return "@" + BrainWords.clean(approval.agent) + (approval.isForGroup ? " asks for a ring of its own" : " asks to use " + BrainWords.clean(approval.tool))
    }

    private var asked: String {
        let since = (approval.action == nil ? "Asked " : "@\(BrainWords.clean(approval.agent)) asked ") + (BrainWords.ago(approval.createdAt, now: now) ?? "at an unknown time")
        guard let end = approval.expiresAt else { return since + "." }
        let left = end.timeIntervalSince(now)
        return since + (left > 0 ? ", \(BrainWords.age(now, now: end) ?? "") left." : ", its time is up.")
    }

    private var buttons: some View {
        HStack(spacing: Space.s) {
            if isPending { BrainNote(text: "Sending your answer…") }
            Spacer(minLength: 0)
            if let action = approval.action, !approval.choices.isEmpty { answers(to: action) } else { permissionAnswers }
        }
        .disabled(isPending || !service.session.isLive)
    }

    @ViewBuilder private func answers(to action: BrainAction) -> some View {
        switch writing {
        case .terms:
            Button("Back") { (writing, values) = (nil, [:]) }
            Button("Yes, like this") {
                guard let fields = changed(action) else { return }
                service.answer(approval, .allow, terms: BrainTerms(changed: fields == action.fields ? nil : fields), click: BrainOwnerClick())
            }
            .buttonStyle(.primaryAction)
            .disabled(changed(action) == nil || !mayAllow)
        case .refusal:
            Button("Back") { (writing, why) = (nil, "") }
            Button("Say no") { deny() }.buttonStyle(.destructiveAction)
        case nil:
            if !action.changeable.isEmpty, approval.choices.contains(.allow) { Button("Change…") { writing = .terms } }
            Button("No…") { writing = .refusal }
            if approval.choices.contains(.allow) {
                Button("Yes") { service.answer(approval, .allow, click: BrainOwnerClick()) }.buttonStyle(.primaryAction).disabled(!mayAllow)
            }
        }
    }

    @ViewBuilder private var permissionAnswers: some View {
        if approval.choices.contains(.deny) {
            Button("Deny") { service.answer(approval, .deny, click: BrainOwnerClick()) }.buttonStyle(.destructiveAction)
        }
        if approval.choices.contains(.always) {
            Button("Always allow") { service.answer(approval, .always, click: BrainOwnerClick()) }.disabled(!mayAllow)
        }
        if approval.choices.contains(.allow) {
            Button("Allow") { service.answer(approval, .allow, click: BrainOwnerClick()) }.buttonStyle(.primaryAction).disabled(!mayAllow)
        }
    }
}

/// On the card of an agent the service runs: what it asks, with the buttons only the owner can press.
struct BrainAgentRequests: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var service: BrainService
    let openTerminal: () -> Void

    private var requests: [BrainApproval] { service.session.openApprovals.filter { $0.agentID != nil && $0.agentID == session.spec.brain?.agent } }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(requests) { request in
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    BrainRequestRow(service: service, approval: request, now: context.date)
                }
            }
            if !requests.contains(where: \.holdsAgent) {
                BrainNote(text: session.state.detail ?? "It waits for you in its terminal.", tint: Palette.attention)
                Button("Open terminal", action: openTerminal).buttonStyle(.secondaryAction)
            }
            BrainTroubles(service: service, agent: session.spec.brain?.agent)
        }
    }
}

/// What an agent wants to have done, on its card while it goes on with its work.
struct BrainOpenRequests: View {
    let session: TerminalSession
    @ObservedObject var service: BrainService

    var body: some View {
        let requests = service.session.openApprovals.filter { $0.agentID != nil && $0.agentID == session.spec.brain?.agent }
        ForEach(requests) { request in
            TimelineView(.periodic(from: .now, by: 15)) { context in
                BrainRequestRow(service: service, approval: request, now: context.date)
            }
        }
        BrainTroubles(service: service, agent: session.spec.brain?.agent)
    }
}

/// What became of the owner's answers when it wasn't what they wanted, until they put it away. With
/// no agent: of all, for the settings, which show the notice themselves.
struct BrainTroubles: View {
    @ObservedObject var service: BrainService
    let agent: String?
    /// Those of every agent, for Naib's place.
    var isForAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if isForAll || agent != nil && service.noticeAgent == agent, let notice = service.notice { BrainNote(text: notice, tint: Palette.attention) }
            ForEach(isForAll ? service.troubles() : service.troubles(of: agent)) { trouble in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    BrainNote(text: BrainWords.trouble(trouble) ?? "", tint: Palette.attention)
                    Spacer(minLength: 0)
                    Button("OK") { service.dismiss(trouble) }.buttonStyle(.secondaryAction)
                }
            }
        }
    }
}

/// What still waits for an agent of the service, each to be taken back while it can be.
struct BrainAgentMessages: View {
    let session: TerminalSession
    @ObservedObject var service: BrainService
    private static let mostRows = 3

    private var waiting: [BrainMessage] {
        service.session.state.waitingMessages.filter { $0.targetID != nil && $0.targetID == session.spec.brain?.agent }
    }

    var body: some View {
        let waiting = waiting
        ForEach(waiting.prefix(Self.mostRows)) { message in
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                BrainNote(text: BrainWords.message(message) + ": " + BrainWords.clean(message.text),
                          tint: message.state == .uncertain ? Palette.attention : Tone.muted).lineLimit(2)
                Spacer(minLength: 0)
                if message.state == .queued {
                    Button("Cancel") { session.store?.askBrain(.cancelMessage(message.id), "The message wasn't taken back.") }
                        .buttonStyle(.secondaryAction)
                        .disabled(!service.session.isLive)
                }
            }
        }
        if waiting.count > Self.mostRows { BrainNote(text: "And \(waiting.count - Self.mostRows) more messages wait.") }
    }
}

/// All of it, never shortened: a long one scrolls in its own box until it is opened in full.
private struct BrainDetailText: View {
    private let lines: [String]
    private let hidden: Int
    private static let rowsInView = 12

    @Binding private var isWhole: Bool

    init(json: BrainJSON, isWhole: Binding<Bool>) {
        (lines, hidden) = BrainWords.detail(json)
        _isWhole = isWhole
    }

    static func isLong(_ json: BrainJSON) -> Bool { BrainWords.detail(json).lines.count > rowsInView }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if lines.count > Self.rowsInView, !isWhole {
                ScrollView { text }.frame(height: Size.barHeight * 7).well()
                HStack(spacing: Space.s) {
                    BrainNote(text: "\(lines.count) lines. Open it in full before you say yes.")
                    Button("Show all") { isWhole = true }.buttonStyle(.secondaryAction)
                }
            } else {
                text.well()
            }
            if hidden > 0 {
                BrainNote(text: "\(hidden) invisible character\(hidden == 1 ? "" : "s") left out here.", tint: Palette.attention)
            }
        }
    }

    private var text: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
                Text(lines[index]).font(Typeface.codeSmall).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "To" and a message, for one agent or a whole group.
private struct BrainMessageField: View {
    @ObservedObject var service: BrainService
    @State private var target = ""
    @State private var text = ""

    /// Names as the service knows them, which is what it takes back.
    private var targets: [String] {
        service.session.state.liveAgents.map { "@" + $0.label } + service.session.state.allGroups.map { "#" + $0.name }
    }

    private var canSend: Bool {
        service.session.isLive && targets.contains(target) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: Space.s) {
            GlowChoice("Send to", selection: $target, options: [.init("", "Send to…")] + targets.map { .init($0, BrainWords.clean($0)) })
                .fixedSize()
            TextField("Message", text: $text, prompt: Text("Message a maker or ring"))
                .labelsHidden()
                .font(Typeface.body)
                .settingsField()
                .onSubmit(send)
                .accessibilityLabel("Message")
            Button("Send", action: send).disabled(!canSend)
        }
        .settingsRow()
    }

    private func send() {
        guard canSend, service.send(text, to: target) else { return }
        text = ""
    }
}
