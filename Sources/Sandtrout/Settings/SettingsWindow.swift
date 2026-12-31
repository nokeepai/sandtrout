import AppKit
import Combine
import SwiftUI

/// The Settings window: every setting in clear groups, with a search over all of them. Those with
/// more to them (accounts, the server, Link) open their own page from here.
struct SettingsWindow: View {
    let signIn: (AgentAccount) -> Void
    let newCloudAgent: () -> Void
    @State private var page: SettingsView.Pane?
    @State private var query: String
    /// The setting a page was opened from: the page starts at it, and Back returns to it.
    @State private var opened: String?
    /// Where the list goes next: a setting's key or a group's name.
    @State private var target: String?

    /// `general` and `integrations` are the list itself.
    init(pane: SettingsView.Pane, query: String = "", signIn: @escaping (AgentAccount) -> Void, newCloudAgent: @escaping () -> Void = {}) {
        self.signIn = signIn
        self.newCloudAgent = newCloudAgent
        _page = State(initialValue: Self.page(for: pane))
        _query = State(initialValue: query)
    }

    static func page(for pane: SettingsView.Pane) -> SettingsView.Pane? {
        switch pane {
        case .general, .integrations: return nil
        case .accounts, .cloud, .link: return pane
        }
    }

    /// Pages are never lower than the list, so the window jumps as little as it can.
    fileprivate static var height: CGFloat { min(640, (NSScreen.main?.visibleFrame.height ?? 640) - Size.titlebar * 4) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            SettingsPlaces(page: page, jump: { group in
                query = ""
                page = nil
                target = group.rawValue
            }, open: { pane in
                opened = nil
                page = pane
            })
            VStack(spacing: 0) {
                if let page {
                    back
                    content(of: page)
                } else {
                    SettingsList(query: $query, target: $target, signIn: signIn) { key, pane in
                        opened = key
                        page = pane
                    }
                }
            }
            .frame(width: 560)
            .frame(minHeight: Self.height, alignment: .top)
        }
        .foregroundStyle(Tone.text)
        .background(Tone.floor)
        .tint(Palette.accent)
    }

    private var back: some View {
        HStack {
            Button {
                target = opened
                page = nil
            } label: { Label("All settings", systemImage: "chevron.left").labelStyle(CompactLabelStyle()) }
                .buttonStyle(.secondaryAction)
                .keyboardShortcut(.cancelAction)
            Spacer()
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.m)
    }

    @ViewBuilder private func content(of page: SettingsView.Pane) -> some View {
        switch page {
        case .accounts:
            if let store = TerminalSessionFactory.store {
                AccountsView(accounts: AccountStore.shared, usages: store.accountUsages, signIn: signIn)
            } else { notReady }
        case .cloud:
            CloudSettingsView(setup: .shared, connectClaude: { TerminalSessionFactory.store?.openClaudeTokenPane() }, newCloudAgent: newCloudAgent,
                              start: opened.flatMap(CloudSettingsView.Part.init(setting:)))
        case .link:
            if let link = TerminalSessionFactory.store?.link {
                PlaceHeader(title: "Sandtrout Link") { EmptyView() }.padding([.horizontal, .top], Space.xl)
                LinkSettings(link: link)
            } else { notReady }
        case .general, .integrations: EmptyView()
        }
    }

    private var notReady: some View {
        EmptyMessage(symbol: "hourglass", title: "Sandtrout is still starting", detail: "Go back and open this page again in a moment.").frame(height: Size.picker)
    }
}

/// Everything in Settings in one glance, beside the list and its pages: a group is scrolled to, a
/// page opens at once.
private struct SettingsPlaces: View {
    let page: SettingsView.Pane?
    let jump: (SettingGroup) -> Void
    let open: (SettingsView.Pane) -> Void

    private static let width: CGFloat = 200
    private static let groups: [(SettingGroup, String)] = [(.newAgents, "plus.circle"), (.naib, "bubble.left"), (.app, "macwindow"),
                                                           (.access, "hand.raised"), (.mac, "laptopcomputer")]
    private static let pages: [(SettingsView.Pane, String, String)] = [(.cloud, "Your server", "server.rack"), (.accounts, "Accounts", "person.crop.circle"),
                                                                      (.link, "Sandtrout Link", "antenna.radiowaves.left.and.right")]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ForEach(Self.pages, id: \.1) { pane, title, symbol in
                PlaceButton(title: title, symbol: symbol, isOpen: page == pane) { open(pane) }
            }
            Color.clear.frame(height: Space.m)
            ForEach(Self.groups, id: \.0) { group, symbol in
                PlaceButton(title: group.rawValue, symbol: symbol, isOpen: false) { jump(group) }
            }
        }
        .padding(Space.s)
        .frame(width: Self.width, alignment: .topLeading)
        .glass(Radius.pane)
        .padding([.leading, .vertical], Space.m)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Parts of Settings")
    }

    private struct PlaceButton: View {
        let title: String
        let symbol: String
        let isOpen: Bool
        let action: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                HStack(spacing: Space.s) {
                    Image(systemName: symbol).foregroundStyle(isOpen ? Tone.text : Tone.muted).frame(width: Size.mark + Space.xs)
                    Text(title).foregroundStyle(Tone.text).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(Typeface.callout)
                .padding(.horizontal, Space.s)
                .frame(minHeight: Size.button)
                .background(isOpen ? Tone.raised : isHovered ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityAddTraits(isOpen ? .isSelected : [])
        }
    }
}

private struct SettingsList: View {
    @Binding var query: String
    @Binding var target: String?
    let signIn: (AgentAccount) -> Void
    /// The setting it was opened from, if any, and the page.
    let open: (String?, SettingsView.Pane) -> Void
    /// Read again after every change, here or in a menu.
    @State private var settings = SettingsTable.all
    @ObservedObject private var installed = InstalledAgents.shared
    @FocusState private var isSearching: Bool

    /// Anything in Sandtrout may write a default, often many at once. Reading all settings asks the Mac for
    /// its editors, so it waits for a pause. One publisher, or each redraw would start the wait anew.
    private static let changes = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
        .debounce(for: .milliseconds(150), scheduler: RunLoop.main)

    var body: some View {
        VStack(spacing: 0) {
            PlaceHeader(title: "Settings") { EmptyView() }.padding([.horizontal, .top], Space.xl)
            search
            ScrollViewReader { proxy in
                ScrollView { groups }
                    .onAppear { go(proxy) }
                    .onChange(of: target) { go(proxy) }
            }
        }
        // One height, so the window doesn't jump while somebody types.
        .frame(height: SettingsWindow.height)
        .onAppear {
            installed.refresh()
            isSearching = true
            TerminalSessionFactory.store?.accountUsages.identifyAll()
        }
        .onChange(of: installed.kinds) { settings = SettingsTable.all }
        // A sign-in finishes in another window.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            TerminalSessionFactory.store?.accountUsages.identifyAll()
        }
        .onReceive(Self.changes) { _ in settings = SettingsTable.all }
    }

    /// After the list is laid out: leaving a search brings back the groups in the same step.
    private func go(_ proxy: ScrollViewProxy) {
        guard let place = target else { return }
        Task {
            proxy.scrollTo(place, anchor: SettingGroup(rawValue: place) == nil ? .center : .top)
            target = nil
        }
    }

    /// Return opens the first page among what was found.
    private func openFirst() {
        guard !query.isEmpty else { return }
        for setting in settings where setting.matches(query) {
            if case .page(let pane) = setting.control { return open(setting.key, pane) }
        }
    }

    private var groups: some View {
        let found = settings.filter { $0.matches(query) }
        return VStack(alignment: .leading, spacing: Space.xl) {
            if query.isEmpty, let store = TerminalSessionFactory.store {
                SettingsTroubles(store: store, usages: store.accountUsages, signIn: signIn) { open("server.connection", .cloud) }
            }
            if found.isEmpty {
                VStack(spacing: Space.m) {
                    EmptyMessage(symbol: "magnifyingglass", title: "No setting found", detail: "Try another word, like “editor” or “memory”.")
                    Button("Show all settings") { query = "" }.buttonStyle(.secondaryAction)
                }
            }
            ForEach(SettingGroup.allCases) { group in
                let rows = found.filter { $0.group == group }
                if !rows.isEmpty { section(group, rows).id(group.rawValue) }
            }
            if query.isEmpty {
                Text(BuildInfo.current.summary).font(Typeface.caption).foregroundStyle(Tone.faint).textSelection(.enabled)
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.s)
        .padding(.bottom, Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var search: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass").font(Typeface.callout).foregroundStyle(Tone.muted)
            TextField("Search settings", text: $query)
                .textFieldStyle(.plain)
                .font(Typeface.body)
                .focused($isSearching)
                .onSubmit(openFirst)
                .accessibilityLabel("Search settings")
            if !query.isEmpty { IconButton(symbol: "xmark", help: "Clear the search (Esc)") { query = "" }.keyboardShortcut(.cancelAction) }
        }
        .padding(.horizontal, Space.m)
        .frame(minHeight: Size.barHeight)
        .fieldWell(focused: isSearching)
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.m)
    }

    private func section(_ group: SettingGroup, _ rows: [Setting]) -> some View {
        SettingsGroup(group.rawValue) {
            ForEach(rows) { setting in
                if setting.key != rows.first?.key { SettingsDivider() }
                SettingRow(setting: setting, open: { open($0.key, $1) }) { settings = SettingsTable.all }.id(setting.key)
            }
        }
    }
}

private struct SettingRow: View {
    let setting: Setting
    let open: (Setting, SettingsView.Pane) -> Void
    let changed: () -> Void
    @State private var isHovered = false

    /// Set when a click anywhere on the row opens a page.
    private var pane: SettingsView.Pane? { if case .page(let pane) = setting.control { return pane } else { return nil } }

    private var value: Binding<String> {
        Binding(get: { setting.value ?? "" }, set: {
            setting.set($0)
            changed()
        })
    }

    var body: some View {
        SettingsLine(title: setting.name, detail: setting.about, more: setting.more) { control }
            .settingsRow()
            .background {
                if isHovered, pane != nil {
                    RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(Tone.surface).padding(.horizontal, Space.xs)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .gesture(TapGesture().onEnded { if let pane { open(setting, pane) } }, including: pane == nil ? .subviews : .all)
    }

    @ViewBuilder private var control: some View {
        switch setting.control {
        case .toggle:
            Toggle(setting.name, isOn: Binding(get: { value.wrappedValue == "on" }, set: { value.wrappedValue = $0 ? "on" : "off" }))
                .labelsHidden()
                .toggleStyle(.inkSwitch)
        case .choice:
            GlowChoice(setting.name, selection: value, options: setting.values.map { .init($0.name, $0.title) }).fixedSize()
        case .page(let pane):
            HStack(spacing: Space.s) {
                if setting.key == "server.service" { ServiceState(service: .shared) }
                Button("Open") { open(setting, pane) }.buttonStyle(.secondaryAction).accessibilityLabel("Open \(setting.name)")
            }
        case .button(let title, let press):
            Button(title, action: press).buttonStyle(.secondaryAction).accessibilityLabel("\(title) \(setting.name)")
        }
    }
}

/// Whether the service on the server is on, before its page is opened. A view of its own, because the
/// service has news often and the list shouldn't be drawn again for it.
private struct ServiceState: View {
    @ObservedObject var service: BrainService

    var body: some View {
        switch service.status {
        case .off: StatePill(text: "Off", tint: Tone.muted)
        case .connecting: StatePill(text: "Connecting…", tint: Tone.muted)
        case .connected: StatePill(text: "Connected", tint: Palette.running)
        case .noServer, .notInstalled, .notRunning, .lost, .refused: StatePill(text: "Not connected")
        }
    }
}

/// What is wrong with an account in use or with the server, first, each with the button that fixes it.
/// Nothing at all while all is well.
struct SettingsTroubles: View {
    let store: SessionStore
    @ObservedObject var usages: AccountUsages
    @ObservedObject private var service = BrainService.shared
    let scope: Scope
    let signIn: (AgentAccount) -> Void
    /// Opens the server's page.
    let openServer: () -> Void

    enum Scope { case all, accounts, server }

    init(store: SessionStore, usages: AccountUsages, scope: Scope = .all, signIn: @escaping (AgentAccount) -> Void, openServer: @escaping () -> Void) {
        self.store = store
        self.usages = usages
        self.scope = scope
        self.signIn = signIn
        self.openServer = openServer
    }

    private struct Trouble: Identifiable {
        let id: String
        let title: String
        let detail: String
        let fix: String
        let act: () -> Void
    }

    var body: some View {
        let accounts = scope == .server ? [] : usages.all.compactMap { trouble($0) }
        let troubles = accounts + (scope == .accounts ? [] : [serverTrouble].compactMap { $0 })
        if !troubles.isEmpty {
            SettingsGroup("Needs you") {
                ForEach(troubles) { trouble in
                    SettingsLine(title: trouble.title, detail: trouble.detail) {
                        Button(trouble.fix, action: trouble.act).buttonStyle(.secondaryAction).accessibilityLabel("\(trouble.fix): \(trouble.title)")
                    }
                    .padding(Space.m)
                    .needsYou(true)
                    .padding(.horizontal, Space.xs)
                    .padding(.bottom, trouble.id == troubles.last?.id ? 0 : Space.xs)
                }
            }
        }
    }

    private func trouble(_ usage: AccountUsage) -> Trouble? {
        let account = usage.account, name = "\(account.kind.displayName), \(account.name)"
        if usage.signIn == .signedOut, isInUse(account) {
            return Trouble(id: account.key, title: "\(name): not signed in", detail: "Makers on this account can't work until you sign in.", fix: "Sign in") { signIn(account) }
        }
        guard let ending = SignInCheck.warning(endsAt: usage.signInEnds) else { return nil }
        return Trouble(id: account.key, title: "\(name): sign in again", detail: ending + ". Sign in again before makers on it stop.", fix: "Sign in again") { signIn(account) }
    }

    /// An agent's CLI that nobody uses may well be signed out.
    private func isInUse(_ account: AgentAccount) -> Bool {
        guard InstalledAgents.shared.isInstalled(account.kind) else { return false }
        return !account.isDefault || store.sessions.contains {
            $0.kind == account.kind && !$0.spec.isCloud && ($0.spec.account ?? AgentAccount.defaultID) == account.id
        }
    }

    private var serverTrouble: Trouble? {
        let title = "Your server isn't connected", why = BrainWords.status(service.status, now: Date())
        switch service.status {
        case .off, .connecting, .connected: return nil
        case .noServer:
            // Its own page says so at the top, and somebody who works on this Mac needs none.
            guard scope == .all, !MacAgents.areOn else { return nil }
            return Trouble(id: "server", title: title, detail: "New makers start on your server. Set it up, or turn on “Run makers on this Mac”.", fix: "Set up…", act: openServer)
        case .refused(_, needsNewToken: true):
            return Trouble(id: "server", title: title, detail: why, fix: "Sign in again") { service.signInAgain() }
        case .notInstalled, .notRunning, .lost, .refused:
            return Trouble(id: "server", title: title, detail: why, fix: "Try again") { service.tryAgain() }
        }
    }
}
