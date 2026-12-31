import AppKit
import Combine
import SwiftUI

struct NewSessionDraft {
    var kind: SessionKind = .claude
    var label = ""
    var cwd = NSHomeDirectory()
    var command = ""
    var worktree = false
    /// nil: the account picked for new agents of this kind.
    var account: String?
    /// Agents: permission mode, model and effort.
    var options = AgentOptions(mode: AppSettings.defaultMode)
    /// Agents: run this one in the cloud (true) or on this Mac (false). nil: as the project is set.
    var cloud: Bool?

    /// What the choice shows: the user's own, else the project's setting.
    func runsInCloud(project: Bool) -> Bool { cloud ?? project }

    /// The session to launch. The project's own setting is never changed by this choice.
    var spec: LaunchSpec {
        var spec = LaunchSpec(label: label, kind: kind, cwd: cwd, command: command)
        guard kind.isAgent else { return spec }
        if let account { spec.account = account }
        if !options.isEmpty { spec.options = options }
        spec.cloud = cloud
        return spec
    }
}

/// A sheet for starting anything: an agent, a shell, a server, a browser.
struct NewSessionView: View {
    @State var draft: NewSessionDraft
    let recentDirectories: [String]
    /// What an unnamed agent or shell will be called (alpha, bravo…).
    let defaultName: String
    let onCreate: (NewSessionDraft) -> Void
    let onCancel: () -> Void
    /// Opens a terminal that signs the account in.
    var onSignIn: (AgentAccount) -> Void = { _ in }
    /// Opens Settings › Your server; the draft is what to come back to.
    var onSetUpCloud: (NewSessionDraft) -> Void = { _ in }
    /// Which agents are installed, for previews; nil asks the PATH.
    var installedKinds: Set<SessionKind>? = nil
    @ObservedObject private var installed = InstalledAgents.shared
    @ObservedObject private var cloud = CloudAvailability.shared
    /// Where the folder's agents run when nobody says: its project's setting, else the default.
    @State private var place = AgentPlace(isCloud: false, why: .standard)
    private var projectInCloud: Bool { place.isCloud }
    @ObservedObject private var service = BrainService.shared
    /// Agents may run on this Mac: only then there is a place to choose.
    @AppStorage(MacAgents.key) private var macIsSwitchedOn = false
    private var macIsAllowed: Bool { MacAgents.allowed(by: macIsSwitchedOn) }
    /// The service on the server starts it, with the programs and sign-ins there.
    private var isOnBrain: Bool { draft.kind.isAgent && service.isOn && (!macIsAllowed || draft.runsInCloud(project: projectInCloud)) }
    private var brainProblem: String? {
        guard isOnBrain, !service.session.isLive else { return nil }
        return BrainWords.unreachable(service.status) + " " + MacAgents.offer
    }
    /// The accounts set for the folder's project.
    @State private var projectAccounts: [SessionKind: String] = [:]
    /// Why this Mac has no room for one more agent right now; nil when it has.
    @State private var shortOfRoom: String?
    @StateObject private var models = ModelPicker()
    @StateObject private var signIns = SignInEmails()
    @FocusState private var focus: Field?

    private enum Field { case label, command }

    private var canCreate: Bool {
        launchBlock?.preventsLaunch != true && !needsCloudSetup && brainProblem == nil && !(draft.kind == .server && draft.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// The project or the user says Cloud, and it isn't set up. The agent isn't started on this
    /// Mac instead.
    private var needsCloudSetup: Bool {
        draft.kind.isAgent && !isOnBrain && (!macIsAllowed || draft.runsInCloud(project: projectInCloud)) && cloud.isKnown && !cloud.isReady
    }

    /// The cloud is only offered, and only once it is set up.
    private var offersCloud: Bool {
        draft.kind.isAgent && macIsAllowed && !draft.runsInCloud(project: projectInCloud) && cloud.isReady
    }

    /// The account the agent will start on: the one picked, else the one new agents use.
    private var account: AgentAccount? {
        AccountStore.shared.account(accountID, kind: draft.kind)
    }

    private var accountID: String {
        AccountStore.shared.startingID(chosen: draft.account, project: projectAccounts[draft.kind], kind: draft.kind)
    }

    private var launchBlock: LaunchBlock? {
        if isOnBrain { return nil }
        let account = self.account
        // The default account never warns about its sign-in, so nothing is read for it.
        let signedIn = account.map { $0.isDefault || signIns.email(of: $0) != nil } ?? true
        return LaunchBlock.check(kind: draft.kind,
                                 installed: installedKinds.map { $0.contains(draft.kind) } ?? installed.isInstalled(draft.kind),
                                 accountName: account?.name ?? "Default", isDefaultAccount: account?.isDefault ?? true,
                                 signedIn: signedIn)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            PlaceHeader(title: "New terminal") { EmptyView() }
            HStack(spacing: Space.xxs) {
                ForEach(Array(SessionKind.allCases.enumerated()), id: \.element) { index, kind in
                    KindButton(kind: kind, selected: draft.kind == kind) {
                        draft.kind = kind
                        draft.account = nil
                        focus = kind == .server || kind == .browser ? .command : .label
                    }
                    // Without the pointer: ⌘N, ⌘2, Return starts a Codex.
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .help("\(kind.displayName) (⌘\(index + 1))")
                }
            }
            .padding(Space.xs)
            .well(Radius.pane)

            VStack(alignment: .leading, spacing: Space.l) {
                HStack(alignment: .top, spacing: Space.m) {
                    FormField(title: "Name") {
                        // A name, not code: the proportional face, like the sidebar shows it.
                        TextField("", text: $draft.label, prompt: Text(labelPlaceholder))
                            .font(Typeface.body)
                            .focused($focus, equals: .label)
                            .accessibilityLabel("Name")
                            .formWell(focused: focus == .label)
                    }
                    FormField(title: "Folder") {
                        // The end of a path says which folder it is.
                        GlowMenuField(name: "Working folder", value: abbreviateHome(draft.cwd), truncation: .head, menu: folderMenu)
                            .help(draft.cwd)
                    }
                }
                if draft.kind.isAgent {
                    agentFields
                }
                FormField(title: commandTitle) {
                    TextField("", text: $draft.command, prompt: Text(commandPlaceholder))
                        .font(Typeface.code)
                        .focused($focus, equals: .command)
                        .accessibilityLabel(commandTitle)
                        .formWell(focused: focus == .command)
                }
            }

            if let brainProblem {
                CloudRow(text: brainProblem, button: "Server settings…") { onSetUpCloud(draft) }
            } else if needsCloudSetup {
                CloudRow(text: "This maker can't start yet: it would run on your server, which isn't set up. " + MacAgents.offer, button: "Set up cloud…") { onSetUpCloud(draft) }
            } else if let launchBlock {
                LaunchBlockRow(block: launchBlock) { launchBlock.perform(signIn: onSignIn, account: account) }
            } else if let shortOfRoom, offersCloud {
                // Only where it runs changes: Create still makes it here, once there is room or the user insists.
                CloudRow(text: "This Mac has little room for another maker: \(shortOfRoom). Your cloud server has its own memory.",
                         button: "Run in the cloud instead") { draft.cloud = true }
            } else {
                Text(hint)
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Space.s) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.secondaryAction)
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.primaryAction)
                    .disabled(!canCreate)
            }
        }
        .padding(Space.xl)
        .frame(width: 520)
        .foregroundStyle(Tone.text)
        .background(Tone.deep)
        .tint(Palette.accent)
        .onAppear {
            focus = draft.kind == .server || draft.kind == .browser ? .command : .label
            if installedKinds == nil { installed.refresh() }
        }
        .task { await cloud.refresh() }
        .task {
            // Snapshots say what is installed, and must not depend on this Mac's memory.
            while installedKinds == nil, !Task.isCancelled {
                shortOfRoom = Steward.shared.launchBlocker()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .task {
            // Someone may sign in, in a terminal or a browser, while this is open.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await signIns.refresh()
            }
        }
        .task(id: modelPlace) { await models.load(modelPlace) }
        .task(id: draft.cwd) {
            let folder = draft.cwd
            let set = await Task.detached { CloudSettings.place(folder: folder) }.value
            let accounts = await Task.detached { ProjectAccounts.accounts(folder: folder) }.value
            if !Task.isCancelled { place = set; projectAccounts = accounts }
        }
    }

    private var modelPlace: ModelPicker.Place {
        ModelPicker.Place(folder: draft.cwd, kinds: [draft.kind], accounts: draft.account.map { [draft.kind: $0] } ?? [:], cloud: draft.cloud)
    }

    /// Each CLI keeps its own choice, so a model picked for one never reaches another.
    private func create() {
        var draft = draft
        if draft.kind.isAgent {
            let choice = models.choice(draft.kind)
            (draft.options.model, draft.options.effort) = (choice.model, choice.effort)
            models.used(for: [draft.kind], in: draft.cwd)
        }
        onCreate(draft)
    }

    @ViewBuilder private var agentFields: some View {
        let picksAccount = !isOnBrain && AccountStore.shared.accounts(for: draft.kind).count > 1
        if picksAccount || macIsAllowed {
            HStack(alignment: .top, spacing: Space.m) {
                if picksAccount { accountField }
                if macIsAllowed { placeField }
            }
        }
        HStack(alignment: .top, spacing: Space.m) {
            FormField(title: "Permissions") {
                GlowMenuField(name: "Permissions", value: draft.options.mode?.title ?? Self.ownPermissions, menu: permissionsMenu)
                    .help(draft.options.mode?.detail ?? "Use the maker's own permission settings")
            }
            FormField(title: "Model") {
                ModelField(picker: models, kind: draft.kind)
            }
        }
        Toggle("Work in its own worktree, on its own branch", isOn: $draft.worktree)
            .toggleStyle(.inkCheck)
            .font(Typeface.body)
    }

    private var accountField: some View {
        FormField(title: "Account") {
            GlowMenuField(name: "Account", value: account.map(accountTitle) ?? accountID, menu: accountMenu)
                .help(draft.account == nil && projectAccounts[draft.kind] == accountID ? "This project's account" : "The account this maker runs on")
        }
    }

    private var placeField: some View {
        FormField(title: "Runs on") {
            GlowMenuField(name: "Runs on", value: draft.runsInCloud(project: projectInCloud) ? "Cloud" : "This Mac", menu: placeMenu)
                .help("Where this maker runs. The project's own setting is in the Run menu, the default in Settings › Your server.")
            Text(PlaceLabel.explanation(place, picked: draft.cloud))
                .font(Typeface.caption)
                .foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - The fields' menus

    private static let ownPermissions = "Use the maker's own"

    private func accountTitle(_ account: AgentAccount) -> String {
        account.name + (signIns.email(of: account).map { " · \($0)" } ?? " · not signed in")
    }

    /// Read again while open: someone may be signing in just now.
    private func accountMenu() -> NSMenu {
        GlowLiveMenu("Account", changes: signIns.objectWillChange.map { _ in () }.eraseToAnyPublisher()) {
            AccountStore.shared.accounts(for: draft.kind).map { account in
                GlowMenuItem(accountTitle(account), chosen: account.id == accountID) { draft.account = account.id }
            }
        }
    }

    private func permissionsMenu() -> NSMenu {
        GlowLiveMenu("Permissions") {
            let modes: [NSMenuItem] = PermissionMode.allCases.map { mode in
                GlowMenuItem(mode.title, symbol: mode.symbol, detail: mode.detail, chosen: draft.options.mode == mode) { draft.options.mode = mode }
            }
            return [GlowMenuItem(Self.ownPermissions, chosen: draft.options.mode == nil) { draft.options.mode = nil }, .separator()] + modes
        }
    }

    private func placeMenu() -> NSMenu {
        GlowLiveMenu("Runs on", changes: cloud.objectWillChange.map { _ in () }.eraseToAnyPublisher()) {
            let inCloud = draft.runsInCloud(project: projectInCloud)
            var items: [NSMenuItem] = [GlowMenuItem("This Mac", chosen: !inCloud) { draft.cloud = false }]
            // Without setup it can only be there because the project is set to it.
            if cloud.isReady || inCloud { items.append(GlowMenuItem("Cloud", chosen: inCloud) { draft.cloud = true }) }
            if cloud.isKnown, !cloud.isReady {
                items += [.separator(), GlowMenuItem("Set up cloud…") { onSetUpCloud(draft) }]
            }
            return items
        }
    }

    private func folderMenu() -> NSMenu {
        GlowLiveMenu("Folder") {
            let folders: [NSMenuItem] = folderOptions.map { dir in
                GlowMenuItem(abbreviateHome(dir), chosen: dir == draft.cwd) { draft.cwd = dir }
            }
            return folders + [.separator(), GlowMenuItem("Choose folder…", run: chooseFolder)]
        }
    }

    /// The recent folders, with the current one first if it isn't among them.
    private var folderOptions: [String] {
        recentDirectories.contains(draft.cwd) ? recentDirectories : [draft.cwd] + recentDirectories
    }

    private var labelPlaceholder: String {
        let folder = URL(fileURLWithPath: expandTilde(draft.cwd)).lastPathComponent.lowercased()
        switch draft.kind {
        case .server: return "\(folder)-server"
        default: return defaultName
        }
    }

    private var commandTitle: String {
        switch draft.kind {
        case .claude, .codex, .agy: return "Arguments"
        case .server: return "Command"
        case .shell: return "Run"
        case .browser: return "Address"
        }
    }

    private var commandPlaceholder: String {
        switch draft.kind {
        case .claude, .codex, .agy, .shell: return "Optional"
        case .server: return "pnpm dev"
        case .browser: return "localhost:3000"
        }
    }

    private var hint: String {
        let label = draft.label.isEmpty ? labelPlaceholder : normalizeLabel(draft.label)
        switch draft.kind {
        case .claude: return "Runs Claude Code as \(label). Other makers can message it by that name."
        case .codex: return "Runs Codex as \(label). Makers reach it through Sandtrout's tools."
        case .agy: return "Runs Antigravity (agy) as \(label). Makers reach it through Sandtrout's tools."
        case .server: return "Runs the command as \(label). Its ports show in the sidebar. Makers can read its logs and restart it."
        case .shell: return "Opens a login shell named \(label)."
        case .browser: return "Opens a Chromium browser named \(label) that makers can use. It shares its sign-ins with your other Sandtrout browsers."
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a working folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: expandTilde(draft.cwd))
        if panel.runModal() == .OK, let url = panel.url { draft.cwd = url.path }
    }
}

/// What stands between this agent and the place it would run, with the button that changes that.
private struct CloudRow: View {
    let text: String
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(Typeface.caption)
                .foregroundStyle(Palette.attention)
                .accessibilityHidden(true)
            Text(text)
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
                // It may name a command to run on the server.
                .textSelection(.enabled)
            Spacer(minLength: Space.xs)
            Button(button, action: action).buttonStyle(.secondaryAction)
        }
        .padding(Space.s)
        .background(Palette.attention.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }
}

private struct KindButton: View {
    let kind: SessionKind
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: Space.xs) {
                KindMark(kind: kind, font: Typeface.headline)
                    .foregroundStyle(selected ? kind.tint : Tone.muted)
                    .frame(height: Space.l + Space.xs)
                Text(kind.displayName)
                    .font(Typeface.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Tone.text : Tone.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Space.s)
            .background(selected ? Tone.raised : hovering ? Tone.surface : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(GlowPressStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(kind.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A field under its name.
private struct FormField<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
            Text(title)
                .font(Typeface.callout.weight(.medium))
                .foregroundStyle(Tone.muted)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension View {
    /// A text field as tall as the pop-ups beside it.
    func formWell(focused: Bool) -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, Space.m)
            .frame(height: Space.xxl)
            .fieldWell(focused: focused)
    }
}
