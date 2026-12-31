import AppKit
import Combine
import SwiftUI

/// Every account: who it is signed in as, how much of its limits is left, which one new agents
/// use, and adding or signing in another.
struct AccountsView: View {
    @ObservedObject var accounts: AccountStore
    @ObservedObject var usages: AccountUsages
    let signIn: (AgentAccount) -> Void

    /// The window grows with the accounts; on a small screen they scroll instead of leaving it.
    private var tallest: CGFloat { (NSScreen.main?.visibleFrame.height ?? .infinity) - Size.titlebar * 4 }

    var body: some View {
        ScrollView { content }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: tallest)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 560)
            .background(Tone.floor)
            .onAppear {
                usages.identifyAll()
                usages.refreshStale()
            }
            // A sign-in finishes in another window: read again who is signed in when one becomes key,
            // instead of polling.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in usages.identifyAll() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            VStack(alignment: .leading, spacing: Space.s) {
                PlaceHeader(title: "Accounts") {
                    Button("Refresh usage") { usages.refreshAll() }
                        .buttonStyle(.secondaryAction)
                        .disabled(!usages.all.contains { $0.refresh == .ready })
                        .help("Asks each maker's own app what is left. It uses none of your limits.")
                }
                Text("A maker stays on the account it started with. At a limit, move it from its card or menu. Add only accounts that are yours: your provider's terms apply to each.")
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let store = TerminalSessionFactory.store {
                SettingsTroubles(store: store, usages: usages, scope: .accounts, signIn: signIn, openServer: {})
            }
            ForEach(FirstRun.agentKinds) { kind in
                AccountSection(kind: kind, accounts: accounts, usages: usages, signIn: signIn)
            }
        }
        .padding(Space.xl)
    }
}

private struct AccountSection: View {
    let kind: SessionKind
    @ObservedObject var accounts: AccountStore
    @ObservedObject var usages: AccountUsages
    let signIn: (AgentAccount) -> Void
    @State private var newName = ""

    var body: some View {
        SettingsGroup(kind.displayName, kind: kind) {
            ForEach(usages.accounts(kind)) { usage in
                let account = usage.account
                AccountRow(usage: usage,
                           makePreferred: { accounts.setPreferred(account) },
                           signIn: { signIn(account) },
                           remove: account.isDefault ? nil : {
                               accounts.remove(account)
                               Task {
                                   guard let problem = await CloudSignIns.shared.accountRemoved(account) else { return }
                                   TerminalSessionFactory.store?.report(UserFacingError(headline: "“\(account.name)” was removed from Sandtrout.", detail: problem))
                               }
                           })
                if canAdd { SettingsDivider() }
            }
            if canAdd { addField }
        }
    }

    /// agy keeps one sign-in and has no folder to point a second one at.
    private var canAdd: Bool { kind.adapter?.homeVariable.isEmpty == false }

    private var addField: some View {
        HStack(spacing: Space.s) {
            TextField("Add an account (e.g. work)", text: $newName)
                .font(Typeface.body)
                .settingsField()
                .onSubmit(add)
            Button("Add", action: add)
                .buttonStyle(.secondaryAction)
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .settingsRow()
    }

    private func add() {
        guard let account = accounts.add(kind: kind, name: newName) else { NSSound.beep(); return }
        newName = ""
        signIn(account)
    }
}

/// What agents moved to this account may bring from the others. Off until turned on: a client's
/// notes or a server's key may be in either.
private struct AccountTakes: View {
    let account: AgentAccount
    @State private var memory = false
    @State private var servers = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            line("Bring project memory here", isOn: $memory)
                .help("A maker moved to this account brings its project memory notes. Only notes this account doesn't have are copied.")
                .onChange(of: memory) { AccountSharing.set(memory, .memory, for: account) }
            if !account.isDefault {
                line("Bring my MCP servers here", isOn: $servers)
                    .help("Makers on this account can also use the MCP servers set up on this Mac in the default account. Their keys come along.")
                    .onChange(of: servers) { AccountSharing.set(servers, .mcpServers, for: account) }
            }
        }
        .onAppear {
            memory = AccountSharing.isOn(.memory, for: account)
            servers = AccountSharing.isOn(.mcpServers, for: account)
        }
    }

    private func line(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: Space.m) {
            Text(title).font(Typeface.callout).foregroundStyle(Tone.text)
            Spacer(minLength: Space.m)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.inkSwitch)
        }
    }
}

private struct AccountRow: View {
    let usage: AccountUsage
    let makePreferred: () -> Void
    let signIn: () -> Void
    let remove: (() -> Void)?

    private var account: AgentAccount { usage.account }

    private var isSignedIn: Bool { usage.signIn != .signedOut }

    private var identity: String {
        switch usage.signIn {
        case .signedIn(let email): return email
        case .signedOut: return "Not signed in"
        case .unknown(let reason): return reason
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.s) {
                        Text(account.name).font(Typeface.headline).foregroundStyle(Tone.text)
                        if usage.isPreferred { StatePill(text: "New makers", tint: Tone.muted) }
                    }
                    Text(identity)
                        .font(Typeface.callout)
                        .foregroundStyle(isSignedIn ? Tone.muted : Palette.attention)
                }
                Spacer(minLength: Space.s)
                if !usage.isPreferred {
                    Button("Use for new makers", action: makePreferred).buttonStyle(.secondaryAction)
                }
                Button(isSignedIn ? "Sign in again" : "Sign in", action: signIn).buttonStyle(.secondaryAction)
                if let remove {
                    IconButton(symbol: "minus.circle", help: "Remove from Sandtrout. Its folder and sign-in stay on this Mac.", tint: Palette.failed, action: remove)
                }
            }
            if isSignedIn { AccountLimits(usage: usage) }
            if let ending = SignInCheck.warning(endsAt: usage.signInEnds) {
                Text(ending + ". Sign in again before makers on it stop.")
                    .font(Typeface.callout)
                    .foregroundStyle(Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if account.kind == .claude, AccountStore.shared.accounts(for: .claude).count > 1 { AccountTakes(account: account) }
            CloudSignInRow(account: account, signIns: .shared)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsRow()
    }
}

/// An account's limits as `AccountUsage` has them: used, left, when each resets, and how old the
/// reading is.
private struct AccountLimits: View {
    let usage: AccountUsage

    private static let nameWidth: CGFloat = 110
    private static let shortestBar: CGFloat = 60

    var body: some View {
        TimelineView(.everyMinute) { time in
            VStack(alignment: .leading, spacing: Space.xs) {
                ForEach(usage.windows) { row($0, now: time.date) }
                Text(status(now: max(time.date, usage.readAt ?? time.date)))
                    .foregroundStyle(usage.problem == nil ? Tone.faint : Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(Typeface.caption)
        }
    }

    private func row(_ window: AccountUsage.Window, now: Date) -> some View {
        HStack(spacing: Space.s) {
            Text(window.name).foregroundStyle(Tone.muted).lineLimit(1)
                .frame(width: Self.nameWidth, alignment: .leading)
            UsageBar(fraction: max(0, min(window.used ?? 0, 100)) / 100, high: (window.used ?? 0) > 80)
                .frame(minWidth: Self.shortestBar, maxWidth: .infinity)
            Text(words(window, now: now)).monospacedDigit().foregroundStyle(Tone.muted).lineLimit(1).layoutPriority(1)
        }
        .help("\(window.name): \(words(window, now: now))")
    }

    private func words(_ window: AccountUsage.Window, now: Date) -> String {
        switch window.use {
        case .unknown(let reason): return reason
        case .known(let used):
            let percent = Int(used)
            let reset = window.resetsAt.map { " · resets \(LimitStop.when($0, now: now))" } ?? ""
            return "\(percent)% used, \(max(0, 100 - percent))% left\(reset)"
        }
    }

    private func status(now: Date) -> String {
        if let unknown = usage.unknown { return "Usage unknown: \(unknown)" }
        let age = RateLimits(readAt: usage.readAt).age(now: now)
        if usage.refresh == .running { return "Refreshing · \(age)" }
        return usage.problem.map { "\($0) · \(age)" } ?? age
    }
}

/// The Accounts window, and the menu that moves the selected agent to another account.
@MainActor
final class AccountsController: NSObject, NSMenuDelegate {
    static let shared = AccountsController()
    private var window: NSWindow?

    func show(_ pane: SettingsView.Pane = .accounts) {
        guard let store = TerminalSessionFactory.store else { return }
        // A fresh view each time, so it opens on the pane that was asked for.
        let host = NSHostingController(rootView: SettingsWindow(pane: pane, signIn: { store.signIn($0) }, newCloudAgent: {
            NSApp.sendAction(#selector(AppDelegate.newCloudSession(_:)), to: nil, from: nil)
        }))
        host.sizingOptions = [.preferredContentSize]
        if let window {
            window.contentViewController = host
        } else {
            let window = NSWindow(contentViewController: host)
            window.title = "Settings"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            // The page says it in large; the title stays for the Window menu and VoiceOver.
            window.titleVisibility = .hidden
            window.backgroundColor = Ink.floor
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func showSettings(_ sender: Any?) { show(.general) }
    @objc func showCloud(_ sender: Any?) { show(.cloud) }

    /// "Move to Account" lists the selected agent's other accounts.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let store = TerminalSessionFactory.store, let session = store.selected, session.kind.isAgent else {
            menu.addItem(NSMenuItem(title: "Select a maker to move it", action: nil, keyEquivalent: ""))
            return
        }
        let current = session.spec.account ?? AgentAccount.defaultID
        for account in AccountStore.shared.accounts(for: session.kind) {
            let email = AccountStore.signedInEmail(account)
            let item = NSMenuItem(title: account.name + (email.map { " · \($0)" } ?? " · not signed in"),
                                  action: #selector(move(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = account.id
            item.state = account.id == current ? .on : .off
            item.isEnabled = account.id != current && email != nil
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if let git = session.git {
            // The current account, for every new agent in this repository; again to clear it.
            let name = AccountStore.shared.given(current, kind: session.kind).name
            let item = NSMenuItem(title: "Use \(name) for New \(session.kind.displayName) Makers in \(git.project)",
                                  action: #selector(useForProject(_:)), keyEquivalent: "")
            item.target = self
            item.state = ProjectAccounts.account(root: git.mainRoot, kind: session.kind) == current ? .on : .off
            menu.addItem(item)
        }
        let manage = NSMenuItem(title: "Accounts…", action: #selector(showAccounts(_:)), keyEquivalent: "")
        manage.target = self
        menu.addItem(manage)
    }

    @objc private func move(_ sender: NSMenuItem) {
        guard let store = TerminalSessionFactory.store, let session = store.selected,
              let id = sender.representedObject as? String,
              let account = AccountStore.shared.account(id, kind: session.kind) else { return }
        store.requestMove(session, to: account)
    }

    @objc private func useForProject(_ sender: NSMenuItem) {
        guard let session = TerminalSessionFactory.store?.selected, let root = session.git?.mainRoot else { return }
        ProjectAccounts.set(sender.state == .on ? nil : session.spec.account ?? AgentAccount.defaultID, root: root, kind: session.kind)
    }

    @objc func showAccounts(_ sender: Any?) { show() }
}
