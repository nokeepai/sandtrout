import AppKit
import SwiftUI

/// Settings › Your server: from nothing to a cloud agent on one screen. Each line says whether what it
/// names is there, and has the one button that fixes it.
struct CloudSettingsView: View {
    @ObservedObject var setup: CloudSetup
    /// Opens the pane where `claude setup-token` runs.
    let connectClaude: () -> Void
    let newCloudAgent: () -> Void
    var service = BrainService.shared
    /// Scrolled to when the page opens: the setting it was opened from may be far down.
    var start: Part?

    enum Part: Hashable {
        case signIns, github, service

        /// Nil for what is at the top anyway.
        init?(setting key: String) {
            switch key {
            case "server.signins": self = .signIns
            case "server.github": self = .github
            case "server.service", "sumi.server": self = .service
            default: return nil
            }
        }
    }

    @State private var hostLine = ""
    @State private var copiedKey: String?
    @State private var claudeToken = ""
    @State private var github = CloudSettings.sharesGitHub

    private var isReady: Bool { setup.facts?.isReady == true }

    /// Settings grows with its content; on a small screen this pane scrolls instead of leaving it.
    private var tallest: CGFloat { (NSScreen.main?.visibleFrame.height ?? .infinity) - Size.titlebar * 4 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { content }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear { if let start { proxy.scrollTo(start, anchor: .top) } }
        }
        .frame(maxHeight: tallest)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            VStack(alignment: .leading, spacing: Space.s) {
                PlaceHeader(title: "Your server", detail: summary) {
                    Button("New cloud maker…", action: newCloudAgent)
                        .buttonStyle(.primaryAction)
                        .disabled(!isReady)
                }
                Text("Makers run on a Linux server of your own. All projects on this Mac share one account there, so connect only to a server you trust.")
                    .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let store = TerminalSessionFactory.store {
                SettingsTroubles(store: store, usages: store.accountUsages, scope: .server, signIn: { _ in }, openServer: {})
            }
            SettingsGroup("New makers") {
                // Its own padding is a step smaller than the other rows'.
                NewAgentsPlace(isReady: setup.facts?.hasHost == true).padding(Space.xs)
            }
            SettingsGroup("Connect over SSH") {
                keyRow
                SettingsDivider()
                row(.host) {
                    if setup.facts?.hasHost == true {
                        Button("Test SSH") { Task { await setup.testConnection() } }
                            .disabled(!isReady || setup.isBusy(.host))
                    }
                } field: {
                    if setup.facts?.hasHost == false, setup.facts?.invalidHostFile == nil { hostField }
                }
            }
            signInRows.id(Part.signIns)
            BrainSettingsSection(service: service).id(Part.service)
        }
        .buttonStyle(.secondaryAction)
        .padding(Space.xl)
        .task { await look() }
        // The Run menu and other windows change the same things.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in Task { await look() } }
    }

    /// Before the first look nothing is known to be missing.
    private var summary: String {
        if setup.facts == nil { return "Checking your setup…" }
        return isReady ? "It is set up. Makers can run there." : "Not set up yet. Start with the SSH key below."
    }

    private func look() async {
        github = CloudSettings.sharesGitHub
        await setup.refresh()
    }

    private var signInRows: some View {
        SettingsGroup("Maker sign-ins") {
            row(.claude) {
                if setup.facts?.hasClaudeToken == true, setup.facts?.usesClaudeToken == true { removeButton(.claude) }
                else if setup.connectingClaude { Button("Cancel") { claudeToken = ""; setup.cancelClaude() } }
                else if setup.facts?.usesClaudeToken == true { Button("Connect Claude") { setup.connectClaude(openPane: connectClaude) } }
            } field: {
                if setup.connectingClaude, setup.facts?.hasClaudeToken != true {
                    Text("Sign in in the pane that just opened in Sandtrout's window: it runs claude setup-token. Then copy the token it prints and paste it here.")
                        .font(Typeface.caption).foregroundStyle(Tone.text).fixedSize(horizontal: false, vertical: true)
                    secretField("Claude token", text: $claudeToken, prompt: "sk-ant-oat…", action: "Save token", busy: setup.isBusy(.claude)) {
                        if await setup.saveClaudeToken(claudeToken) { claudeToken = "" }
                    }
                }
            }
            SettingsDivider()
            row(.codex) {}
            SettingsDivider()
            row(.agy) {}
            SettingsDivider()
            githubRow.id(Part.github)
        }
    }

    private var keyRow: some View {
        row(.sshKey) {
            if let key = setup.facts?.publicKey {
                Button(copiedKey == key ? "Copied" : "Copy public key") {
                    NSPasteboard.general.clearContents()
                    copiedKey = NSPasteboard.general.setString(key, forType: .string) ? key : nil
                }
            } else if let state = setup.facts?.sshKey, state == .missing || state == .noPublicKey {
                Button("Make key") { Task { await setup.makeSSHKey() } }.disabled(setup.isBusy(.sshKey))
            }
        } field: {
            if let key = setup.facts?.publicKey {
                Text(key).font(Typeface.codeSmall).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Space.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .well()
                    .padding(.top, Space.xs)
            }
        }
    }

    private var hostField: some View {
        let busy = setup.isBusy(.host)
        let ready = setup.facts?.publicKey != nil && !busy
        return HStack(spacing: Space.s) {
            TextField("Host address and public key", text: $hostLine, prompt: Text("host[:port] ssh-ed25519 BASE64"))
                .labelsHidden()
                .font(Typeface.code)
                .settingsField()
                .disabled(!ready)
                .onSubmit(connect)
                .accessibilityLabel("Host address and public key")
            Button("Check and save", action: connect)
                .disabled(!ready || hostLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.top, Space.xs)
    }

    private func connect() {
        Task {
            if await setup.registerHost(hostLine) { hostLine = "" }
        }
    }

    private var githubNeed: String? { github ? nil : GitHubAccess.settingsNote(setup.privateProjects) }

    private var githubRow: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Text(CloudSettings.githubTitle).font(Typeface.headline)
                if let need = githubNeed { StatePill(text: CloudSetupRow.State.missing.word, tint: tint(.missing)).help(need) }
                Spacer(minLength: Space.m)
                Toggle(CloudSettings.githubTitle, isOn: $github)
                    .labelsHidden().toggleStyle(.inkSwitch)
                    .onChange(of: github) { CloudSettings.sharesGitHub = github }
            }
            detail(CloudSettings.githubWarning + ".")
            if let need = githubNeed { detail(need, tint: Palette.attention) }
            if setup.facts?.hasGitHubCLI == false {
                detail("There is no GitHub sign-in to send: GitHub's gh isn't installed on this Mac. Install it and sign in first.", tint: github ? Palette.attention : Tone.muted)
            }
        }
        .settingsRow()
    }

    // MARK: - Parts

    private func row<Action: View, Field: View>(_ item: CloudSetupRow.Item, @ViewBuilder action: () -> Action,
                                               @ViewBuilder field: () -> Field = { EmptyView() }) -> some View {
        let row = setup.row(item)
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Text(row.title).font(Typeface.headline)
                // Before the first look nothing is known to be missing.
                if setup.facts != nil { StatePill(text: row.state.word, tint: tint(row.state)) }
                Spacer(minLength: Space.m)
                action()
            }
            detail(row.detail)
            field()
            if let notice = setup.notices[item] { detail(notice.text, tint: tint(notice)).textSelection(.enabled) }
        }
        .settingsRow()
    }

    private func detail(_ text: String, tint: Color = Tone.muted) -> some View {
        Text(text).font(Typeface.caption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }

    private func tint(_ state: CloudSetupRow.State) -> Color {
        switch state {
        case .done: return Palette.running
        case .missing: return Palette.attention
        case .optional, .onHost: return Tone.muted
        }
    }

    private func tint(_ notice: CloudSetup.Notice) -> Color {
        switch notice {
        case .working: return Tone.muted
        case .good: return Palette.running
        case .failed: return Palette.failed
        }
    }

    private func secretField(_ title: String, text: Binding<String>, prompt: String, action: String, busy: Bool,
                             save: @escaping @MainActor () async -> Void) -> some View {
        HStack(spacing: Space.s) {
            SecureField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .font(Typeface.code)
                .settingsField()
                .disabled(busy)
                .onSubmit { Task { await save() } }
                .accessibilityLabel(title)
            Button(action) { Task { await save() } }
                .disabled(busy || text.wrappedValue.isEmpty)
        }
        .padding(.top, Space.xs)
    }

    private func removeButton(_ item: CloudSetupRow.Item) -> some View {
        Button("Remove…") { askToRemove(item) }
            .buttonStyle(.destructiveAction)
            .disabled(setup.isBusy(item))
            .accessibilityLabel("Remove \(setup.row(item).title)")
    }

    private func askToRemove(_ item: CloudSetupRow.Item) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove the Claude token from your Keychain?"
        alert.informativeText = "New makers may need to sign in on your server. Running makers keep the token until they exit. To make the token itself useless, revoke it at claude.ai."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        presentAlert(alert, in: nil) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await setup.remove(item) }
        }
    }
}

extension SessionStore {
    /// A shell on this Mac: agents can't read it, and neither does Sandtrout. The user copies the token.
    func openClaudeTokenPane(for account: AgentAccount? = nil) {
        var spec = LaunchSpec(label: "claude-token", kind: .shell, cwd: NSHomeDirectory(), command: "claude setup-token")
        spec.labelSource = .auto
        if let account, !account.isDefault { (spec.account, spec.accountKind) = (account.id, account.kind) }
        create(spec)
    }
}
