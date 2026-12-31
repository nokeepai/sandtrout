import AppKit
import SwiftUI

/// Preferences that aren't a property of any one agent.
enum AppSettings {
    private static let defaults = UserDefaults.standard

    /// ⌃⌥Space opens Quick Ask from any app.
    static var quickAskEnabled: Bool {
        get { defaults.object(forKey: "quickAskEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "quickAskEnabled"); NotificationCenter.default.post(name: .quickAskSettingChanged, object: nil) }
    }

    /// Snapshots at every turn boundary, for per-turn diffs and reverting files.
    static var checkpointsEnabled: Bool {
        get { defaults.object(forKey: "checkpointsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "checkpointsEnabled") }
    }

    /// The steward quits idle agents' CLIs to free memory, resuming them on the next message.
    /// On for new installs; off for people upgrading, so agents they left idle aren't quit unasked.
    static var autoSleepEnabled: Bool {
        get { defaults.object(forKey: "autoSleepEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoSleepEnabled") }
    }

    /// While memory is short the steward puts the largest idle agents to sleep, whatever
    /// `autoSleepEnabled` says about doing it by the clock. On for everyone: it only acts when
    /// the Mac would otherwise swap.
    static var memorySleepEnabled: Bool {
        get { defaults.object(forKey: "memorySleepEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "memorySleepEnabled") }
    }

    /// Fixes the auto-sleep default once, before the first launch writes any session state.
    static func settleAutoSleepDefault(existingInstall: Bool) {
        guard defaults.object(forKey: "autoSleepEnabled") == nil else { return }
        defaults.set(!existingInstall, forKey: "autoSleepEnabled")
    }

    /// The permission mode new agents start with; nil leaves each CLI's own setting in charge.
    static var defaultMode: PermissionMode? {
        get { defaults.string(forKey: "defaultPermissionMode").flatMap(PermissionMode.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: "defaultPermissionMode") }
    }

    /// View › Theme. Read once at launch through `Theme.window`, which is what changes it.
    static var windowTheme: WindowTheme {
        get { .load(from: defaults) }
        set { newValue.save(to: defaults) }
    }
}

extension Notification.Name {
    static let quickAskSettingChanged = Notification.Name("KuronamiQuickAskSettingChanged")
}

struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", accounts = "Accounts", cloud = "Cloud", integrations = "Integrations", link = "Link"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .accounts: return "person.crop.circle"
            case .cloud: return "cloud"
            case .integrations: return "puzzlepiece.extension"
            case .link: return "antenna.radiowaves.left.and.right"
            }
        }
    }

    @State var pane: Pane
    let signIn: (AgentAccount) -> Void
    var newCloudAgent: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            SegmentedTabs(options: Pane.allCases.map { ($0, $0.rawValue) }, selection: $pane)
                .frame(width: 440)
                .padding(.top, Space.m)
            switch pane {
            case .general: GeneralSettings()
            case .accounts:
                if let store = TerminalSessionFactory.store {
                    AccountsView(accounts: AccountStore.shared, usages: store.accountUsages, signIn: signIn)
                }
            case .cloud:
                CloudSettingsView(setup: .shared, connectClaude: { TerminalSessionFactory.store?.openClaudeTokenPane() }, newCloudAgent: newCloudAgent)
            case .integrations: IntegrationSettings()
            case .link:
                if let link = TerminalSessionFactory.store?.link { LinkSettings(link: link) }
            }
        }
        .frame(width: 560)
        .foregroundStyle(Tone.text)
        .background(Tone.floor)
        .tint(Palette.accent)
    }
}

private struct GeneralSettings: View {
    @State private var quickAsk = AppSettings.quickAskEnabled
    @State private var checkpoints = AppSettings.checkpointsEnabled
    @State private var autoSleep = AppSettings.autoSleepEnabled
    @State private var memorySleep = AppSettings.memorySleepEnabled
    @State private var mode = AppSettings.defaultMode
    @State private var editor = Editors.preferred?.id ?? ""
    @AppStorage(SessionStore.naibKindKey, store: SessionStore.naibDefaults) private var naibRaw: String?
    @ObservedObject private var installed = InstalledAgents.shared

    /// Shared with Naib panel's header: a running naib restarts on the new CLI.
    private var naibKind: Binding<SessionKind?> {
        Binding(get: { TerminalSessionFactory.store?.naib?.kind ?? SessionStore.naibKind }, set: { kind in
            guard let kind else { return }
            if let store = TerminalSessionFactory.store, store.naib != nil {
                store.switchNaib(to: kind)
            } else {
                SessionStore.naibKind = kind
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            SettingsGroup("Makers") { choices }
            SettingsGroup("While you work") { switches }
            Text(BuildInfo.current.summary).font(Typeface.caption).foregroundStyle(Tone.faint).textSelection(.enabled)
        }
        .toggleStyle(.inkSwitch)
        .padding(Space.xl)
    }

    @ViewBuilder private var choices: some View {
        SettingsLine(title: "New makers start with", detail: mode?.detail ?? "Each maker uses its own permission settings.") {
            GlowChoice("New makers start with", selection: $mode,
                       options: [.init(nil, "Use each maker's own")] + PermissionMode.allCases.map { .init($0, $0.title) })
            .fixedSize()
            .onChange(of: mode) { AppSettings.defaultMode = mode }
        }
        .settingsRow()
        SettingsDivider()
        SettingsLine("app.editor") {
            GlowChoice("Open workspaces in", selection: $editor,
                       options: Editors.installed.isEmpty ? [.init("", "Finder")] : Editors.installed.map { .init($0.id, $0.name) })
            .fixedSize()
            .onChange(of: editor) { UserDefaults.standard.set(editor, forKey: "preferredEditor") }
        }
        .settingsRow()
        SettingsDivider()
        SettingsLine("sumi.cli") {
            GlowChoice("Run Naib with", selection: naibKind, options: naibOptions)
            .fixedSize()
            .onAppear { installed.refresh() }
        }
        .settingsRow()
    }

    private var naibOptions: [GlowChoice<SessionKind?>.Option] {
        let none: [GlowChoice<SessionKind?>.Option] = naibKind.wrappedValue == nil ? [.init(nil, "None")] : []
        return none + SessionStore.naibChoices.map { kind in
            let isThere = installed.isInstalled(kind)
            return .init(kind, isThere ? kind.displayName : kind.displayName + " (not installed)", isEnabled: isThere)
        }
    }

    @ViewBuilder private var switches: some View {
        SettingsLine("app.quick_ask") {
            Toggle("Quick Ask with ⌃⌥Space", isOn: $quickAsk).labelsHidden()
                .onChange(of: quickAsk) { AppSettings.quickAskEnabled = quickAsk }
        }
        .settingsRow()
        SettingsDivider()
        SettingsLine("mac.checkpoints") {
            Toggle("Checkpoint every turn", isOn: $checkpoints).labelsHidden()
                .onChange(of: checkpoints) { AppSettings.checkpointsEnabled = checkpoints }
        }
        .settingsRow()
        SettingsDivider()
        SettingsLine("mac.sleep_idle") {
            Toggle("Put idle makers to sleep", isOn: $autoSleep).labelsHidden()
                .onChange(of: autoSleep) { AppSettings.autoSleepEnabled = autoSleep }
        }
        .settingsRow()
        SettingsDivider()
        SettingsLine("mac.free_memory") {
            Toggle("Free memory when it runs short", isOn: $memorySleep).labelsHidden()
                .onChange(of: memorySleep) { AppSettings.memorySleepEnabled = memorySleep }
        }
        .settingsRow()
    }
}

private struct IntegrationSettings: View {
    @State private var outsideChrome = AgentBrowser.agentsMayUseOutsideChrome

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            SettingsGroup("Integrations") {
                SettingsLine("access.chrome") {
                    Toggle("Let makers use my Chrome", isOn: $outsideChrome)
                        .labelsHidden()
                        .toggleStyle(.inkSwitch)
                        .onChange(of: outsideChrome) {
                            AgentBrowser.agentsMayUseOutsideChrome = outsideChrome
                            AgentIntegration.install()
                        }
                }
                .settingsRow()
                SettingsDivider()
                SettingsLine("app.ht") {
                    Button("Set up…") { NSApp.sendAction(#selector(AppDelegate.installCLI(_:)), to: nil, from: nil) }
                }
                .settingsRow()
            }
            Text("Claude channels are in the Sandtrout menu.").font(Typeface.caption).foregroundStyle(Tone.faint)
        }
        .buttonStyle(.secondaryAction)
        .padding(Space.xl)
    }
}

// MARK: - Shared by the settings pages

/// A clear heading and one pane of glass with its settings.
struct SettingsGroup<Content: View>: View {
    let title: String
    /// Draws the agent's own mark before the heading.
    let kind: SessionKind?
    let content: Content

    init(_ title: String, kind: SessionKind? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.kind = kind
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                if let kind { KindMark(kind: kind).foregroundStyle(kind.tint).accessibilityHidden(true) }
                Text(title).font(Typeface.title).foregroundStyle(Tone.text).accessibilityAddTraits(.isHeader)
            }
            .padding(.leading, Space.xs)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Space.xs)
                .glass(Radius.pane)
        }
    }
}

/// A name, one line that says what it does, and its control on the right. The rest opens under "More".
struct SettingsLine<Control: View>: View {
    let title: String
    let detail: String
    let more: String
    let control: () -> Control
    @State private var isOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(title: String, detail: String, more: String = "", @ViewBuilder control: @escaping () -> Control) {
        (self.title, self.detail, self.more, self.control) = (title, detail, more, control)
    }

    var body: some View {
        HStack(spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(Typeface.headline).foregroundStyle(Tone.text)
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    note(detail)
                    if !more.isEmpty { moreButton }
                }
                if isOpen, !more.isEmpty { note(more).transition(.opacity) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
    }

    private var moreButton: some View {
        Button { withAnimation(Motion.animation(reduceMotion)) { isOpen.toggle() } } label: {
            Text(isOpen ? "Less" : "More").font(Typeface.caption).foregroundStyle(Tone.text).underline().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("\(isOpen ? "Less" : "More") about \(title)")
    }
}

extension SettingsLine {
    /// In the words of the settings window, so that no setting is described twice.
    init(_ key: String, @ViewBuilder control: @escaping () -> Control) {
        let setting = SettingsTable.all.first { $0.key == key }
        self.init(title: setting?.name ?? key, detail: setting?.about ?? "", more: setting?.more ?? "", control: control)
    }
}

/// Between two rows of a pane, as wide as their text.
struct SettingsDivider: View {
    var body: some View { Hairline().padding(.horizontal, Space.l) }
}

/// A text field in the sunken well, at the height of the buttons beside it. A plain field draws no
/// focus of its own, so the well shows where the keyboard is.
private struct SettingsField: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .focused($isFocused)
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.xs)
            .frame(minHeight: Size.button)
            .fieldWell(focused: isFocused)
            .contentShape(Rectangle())
            .onTapGesture { isFocused = true }
            .opacity(isEnabled ? 1 : 0.4)
    }
}

extension View {
    func settingsRow() -> some View { padding(.horizontal, Space.l).padding(.vertical, Space.m) }
    func settingsField() -> some View { modifier(SettingsField()) }
}
