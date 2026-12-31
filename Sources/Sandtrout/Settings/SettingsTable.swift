import AppKit
import Foundation

/// The groups of the Settings window, in its order.
enum SettingGroup: String, CaseIterable, Identifiable {
    case newAgents = "New makers"
    case server = "Your server"
    case naib = "Naib"
    case app = "The app"
    case access = "What makers may use"
    case mac = "Makers on this Mac"
    case people = "Accounts and people"

    var id: String { rawValue }
}

/// One setting: what the window shows, what search looks through and, for those an agent may ask to
/// change, what the service on the server is told.
@MainActor
struct Setting: Identifiable {
    struct Value: Equatable, Sendable {
        /// As agents name it and the report carries it.
        let name: String
        /// As the window shows it.
        let title: String
    }

    enum Control {
        /// "on" or "off".
        case toggle(get: () -> Bool, set: (Bool) -> Void)
        case choice(values: () -> [Value], get: () -> String, set: (String) -> Void)
        /// Has a page of its own.
        case page(SettingsView.Pane)
        case button(String, () -> Void)
    }

    nonisolated let key: String
    let group: SettingGroup
    let name: String
    /// What it does, in about ten words. A warning belongs here, never behind "More".
    let about: String
    /// The rest, shown on request.
    var more = ""
    /// What else someone may type to find it.
    let words: String
    /// Whether an agent may ask for a change, which the owner then answers. Off unless said, and never
    /// on for what gives agents more freedom, removes a safety net, or touches a sign-in or a limit.
    var canBeAskedFor = false
    let control: Control

    nonisolated var id: String { key }

    /// Nil for a page or a button.
    var value: String? {
        switch control {
        case .toggle(let get, _): return get() ? "on" : "off"
        case .choice(_, let get, _): return get()
        case .page, .button: return nil
        }
    }

    var values: [Value] {
        switch control {
        case .toggle: return [Value(name: "on", title: "On"), Value(name: "off", title: "Off")]
        case .choice(let values, _, _): return values()
        case .page, .button: return []
        }
    }

    /// Only a value it allows is taken.
    func set(_ value: String) {
        guard values.contains(where: { $0.name == value }) else { return }
        switch control {
        case .toggle(_, let set): set(value == "on")
        case .choice(_, _, let set): set(value)
        case .page, .button: break
        }
    }

    /// Every word is somewhere in it, in any order.
    func matches(_ query: String) -> Bool {
        let text = [key, name, about, more, words, group.rawValue].joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// Every setting of Sandtrout, once. The window, its search and the service's list all come from here.
@MainActor
enum SettingsTable {
    static var all: [Setting] { newAgents + server + naib + app + access + mac + people }

    static func matching(_ query: String) -> [Setting] { all.filter { $0.matches(query) } }

    // MARK: - For agents

    /// The `settings` of `settings.report`. What isn't in it can't be asked for.
    static var report: [BrainJSON] {
        all.filter(\.canBeAskedFor).compactMap { setting in
            guard let value = setting.value else { return nil }
            return .object(["key": .string(setting.key), "name": .string(setting.name), "about": .string([setting.about, setting.more].filter { !$0.isEmpty }.joined(separator: " ")), "words": .string(setting.words),
                            "value": .string(value), "allowed": .array(setting.values.map { .string($0.name) })])
        }
    }

    /// Carries out a change the owner said yes to, for `mac.finish`. Looks again itself whether it may
    /// be asked for, whatever the server sent.
    static func change(_ key: String, to value: String, in settings: [Setting]? = nil) -> (worked: Bool, text: String) {
        guard let setting = (settings ?? all).first(where: { $0.key == key }), setting.canBeAskedFor else {
            return (false, "No such setting can be asked for.")
        }
        guard setting.values.contains(where: { $0.name == value }) else {
            return (false, "\(setting.name) can be \(setting.values.map(\.name).joined(separator: ", ")).")
        }
        let old = setting.value ?? ""
        setting.set(value)
        guard setting.value == value else { return (false, "\(setting.name) is still \(setting.value ?? old).") }
        return (true, "\(setting.name) was \(old) and is now \(value).")
    }

    // MARK: - The settings

    private static var newAgents: [Setting] {
        [
            Setting(key: "agents.on_mac", group: .newAgents, name: "Run makers on this Mac",
                    about: "Off: new makers start on your server.",
                    more: "Without a server they always start on this Mac. Turn it on when the server can't be used. Sandtrout never switches by itself.",
                    words: "start on local cloud fallback place", control: .toggle(get: { MacAgents.areOn }, set: { MacAgents.isSwitchedOn = $0 })),
            Setting(key: "agents.place", group: .newAgents, name: "Where new makers run",
                    about: "The default, and each project's own place.",
                    words: "start on cloud local default project location", control: .page(.cloud)),
            Setting(key: "agents.mode", group: .newAgents, name: "New makers start with",
                    about: AppSettings.defaultMode?.detail ?? "Each maker uses its own permission settings.",
                    words: "permission mode ask first accept edits plan full access approvals",
                    control: .choice(values: { [Setting.Value(name: "own", title: "Use each maker's own")] + PermissionMode.allCases.map { Setting.Value(name: $0.rawValue, title: $0.title) } },
                                     get: { AppSettings.defaultMode?.rawValue ?? "own" }, set: { AppSettings.defaultMode = PermissionMode(rawValue: $0) })),
            Setting(key: "agents.setup", group: .newAgents, name: "Send my maker setup to my server",
                    about: "Your instructions, skills and commands. Never settings, hooks or sign-ins.",
                    more: "That is your own CLAUDE.md and AGENTS.md, and your skills, agents and commands.",
                    words: "instructions copy cloud vm carry", control: .toggle(get: { CloudSettings.sendsSetup }, set: { CloudSettings.sendsSetup = $0 })),
        ]
    }

    private static var server: [Setting] {
        [
            Setting(key: "server.connection", group: .server, name: "Connection to my server", about: "The server's address, this Mac's SSH key, and a test.",
                    words: "host cloud vm ssh public key address connect", control: .page(.cloud)),
            Setting(key: "server.signins", group: .server, name: "Maker sign-ins on the server", about: "Whether Claude, Codex and Antigravity are signed in there.",
                    words: "login account cloud claude codex agy antigravity token", control: .page(.cloud)),
            Setting(key: "server.github", group: .server, name: "GitHub on the server", about: "Whether makers there may use this Mac's GitHub sign-in.",
                    words: "gh login private repository push clone cloud", control: .page(.cloud)),
            Setting(key: "server.service", group: .server, name: "The service on my server", about: "Keeps makers going while this Mac sleeps.",
                    words: "brain cloud background status", control: .page(.cloud)),
        ]
    }

    private static var naib: [Setting] {
        [
            Setting(key: "sumi.chat", group: .naib, name: "Naib chat", about: "Off hides only the chat: Naib keeps working.",
                    words: "organizer talk message conversation hide show", control: shows(.naib, SidebarPlace.naibKey)),
            Setting(key: "sumi.cli", group: .naib, name: "Run Naib with",
                    about: "Switching ends what it is doing. Phone Mode needs Claude.",
                    more: "It starts a new conversation, and its notes carry over. Phone Mode turns off for anything but Claude.",
                    // Not for agents: their card couldn't say all that.
                    words: "organizer claude codex agy antigravity cli",
                    control: .choice(values: { naibChoices }, get: { naibKind.rawValue }, set: { SessionKind(rawValue: $0).map(runNaib) })),
            Setting(key: "sumi.model", group: .naib, name: "Naib's model", about: "Chosen at the top of Naib's panel.",
                    words: "organizer opus sonnet smaller default", control: .button("Show Naib") { TerminalSessionFactory.store?.onShowNaib?() }),
            Setting(key: "sumi.phone", group: .naib, name: "Phone Mode", about: "Talk to Naib from your phone. Starts in Naib's panel.",
                    words: "mobile remote control away", control: .button("Show Naib") { TerminalSessionFactory.store?.onShowNaib?() }),
            Setting(key: "sumi.server", group: .naib, name: "Naib on the server", about: "Whether Naib runs there instead of on this Mac.",
                    words: "organizer move cloud", control: .page(.cloud)),
        ]
    }

    private static var app: [Setting] {
        [
            Setting(key: "app.theme", group: .app, name: "Theme", about: "Glow, by night or by day, or the plain Original.",
                    more: "Glow is glass on slow water. Night lets the desktop show through.",
                    words: "appearance look dark colour color window transparent", canBeAskedFor: true,
                    control: .choice(values: { WindowTheme.allCases.map { Setting.Value(name: $0.rawValue, title: $0.title) } },
                                     get: { Theme.window.rawValue }, set: { WindowTheme(rawValue: $0).map(Theme.setWindow) })),
            Setting(key: "app.editor", group: .app, name: "Open workspaces in", about: "For Open in Editor (⌥⌘O), the toolbar and file menus.",
                    words: "editor ide cursor vs code zed xcode finder folder", canBeAskedFor: true,
                    control: .choice(values: { editors }, get: { Editors.preferred?.name ?? "Finder" }, set: { name in
                        if let editor = Editors.installed.first(where: { $0.name == name }) { UserDefaults.standard.set(editor.id, forKey: "preferredEditor") }
                    })),
            Setting(key: "app.pages", group: .app, name: "Pages", about: "Pages makers make for you. Off hides them; none is deleted.",
                    words: "custom report dashboard hide show", control: shows(.pages, SidebarPlace.pagesKey)),
            Setting(key: "app.quick_ask", group: .app, name: "Quick Ask with ⌃⌥Space", about: "Start a maker from any app.",
                    words: "shortcut hotkey keyboard control option", canBeAskedFor: true,
                    control: .toggle(get: { AppSettings.quickAskEnabled }, set: { AppSettings.quickAskEnabled = $0 })),
            Setting(key: "app.ht", group: .app, name: "ht in your shell", about: "Script Sandtrout from any terminal: trout ls, trout send, trout new.",
                    words: "command line cli path zsh terminal", control: .button("Set up…") {
                        NSApp.sendAction(#selector(AppDelegate.installCLI(_:)), to: nil, from: nil)
                    }),
        ]
    }

    private static var access: [Setting] {
        [
            Setting(key: "access.chrome", group: .access, name: "Let makers use my Chrome",
                    about: "On: Claude makers may also use your own Chrome.",
                    more: "They do so through Claude in Chrome. Off: makers browse only in Sandtrout's browsers.",
                    words: "browser web outside logins", control: .toggle(get: { AgentBrowser.agentsMayUseOutsideChrome }, set: {
                        AgentBrowser.agentsMayUseOutsideChrome = $0
                        AgentIntegration.install()
                    })),
        ]
    }

    private static var mac: [Setting] {
        [
            Setting(key: "mac.checkpoints", group: .mac, name: "Checkpoint every turn",
                    about: "See and undo each turn. Untracked files over 5 MB aren't saved.",
                    more: "Sandtrout keeps hidden Git snapshots and never touches your index, branches or stash. A closed maker's snapshots go after 7 days.",
                    words: "undo revert backup history", control: .toggle(get: { AppSettings.checkpointsEnabled }, set: { AppSettings.checkpointsEnabled = $0 })),
            Setting(key: "mac.sleep_idle", group: .mac, name: "Put idle makers to sleep",
                    about: "After 10 quiet minutes, until the next message.",
                    more: "The maker's CLI quits to free memory and wakes in the same conversation. Makers with background tasks stay awake.",
                    words: "auto pause memory ram", canBeAskedFor: true, control: .toggle(get: { AppSettings.autoSleepEnabled }, set: { AppSettings.autoSleepEnabled = $0 })),
            Setting(key: "mac.free_memory", group: .mac, name: "Free memory when it runs short",
                    about: "The largest idle makers sleep, even with the setting above off.",
                    more: "One at a time, until there is room on this Mac. The next message wakes them.",
                    words: "ram pressure sleep swap slow", control: .toggle(get: { AppSettings.memorySleepEnabled }, set: { AppSettings.memorySleepEnabled = $0 })),
            Setting(key: "mac.channels", group: .mac, name: "Deliver messages via Claude channels",
                    about: "Messages from other makers arrive as events, not typed text.",
                    words: "mcp register events", control: .button(SessionStore.channelsEnabled ? "Turn off…" : "Turn on…") {
                        // The menu's own item, which asks first. It marks what it is given.
                        NSApp.sendAction(#selector(AppDelegate.toggleChannels(_:)), to: nil, from: NSMenuItem())
                    }),
        ]
    }

    private static var people: [Setting] {
        [
            Setting(key: "accounts", group: .people, name: "Accounts", about: "Sign-ins, what is left of the limits, and preferred accounts.",
                    words: "login sign in usage limit claude codex antigravity preferred project memory mcp servers add remove", control: .page(.accounts)),
            Setting(key: "link", group: .people, name: "Sandtrout Link", about: "Pair with friends nearby, so your Naibs can message each other.",
                    words: "nearby wifi pairing friends name share", control: .page(.link)),
        ]
    }

    // MARK: - Their values

    /// A place's row in the sidebar. Hiding it also closes it, or it would stay open with no row to leave by.
    private static func shows(_ place: SidebarPlace, _ key: String) -> Setting.Control {
        .toggle(get: { UserDefaults.standard.object(forKey: key) as? Bool ?? true }, set: { isOn in
            UserDefaults.standard.set(isOn, forKey: key)
            if !isOn, let store = TerminalSessionFactory.store, store.place == place { store.place = nil }
        })
    }

    private static var naibKind: SessionKind { TerminalSessionFactory.store?.naib?.kind ?? SessionStore.naibKind }

    /// The one in use is always among them, so the menu never shows an empty choice.
    private static var naibChoices: [Setting.Value] {
        SessionStore.naibChoices.filter { $0 == naibKind || InstalledAgents.shared.isInstalled($0) }.map { Setting.Value(name: $0.rawValue, title: $0.displayName) }
    }

    private static func runNaib(with kind: SessionKind) {
        guard kind != naibKind else { return }
        if let store = TerminalSessionFactory.store, store.naib != nil { store.switchNaib(to: kind) } else { SessionStore.naibKind = kind }
    }

    private static var editors: [Setting.Value] {
        let names = Editors.installed.map(\.name)
        return (names.isEmpty ? ["Finder"] : names).map { Setting.Value(name: $0, title: $0) }
    }
}
