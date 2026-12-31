import CryptoKit
import XCTest
@testable import Sandtrout

// rebrand:keep-start: these play the state after the rename, from files as the old app left them.

/// What other programs hold under the app's older names, met by an app whose name is new. The new
/// name is given to each call, so they say the same before and after the rename itself.
final class OutsideNamesTests: XCTestCase {
    private let now = "sandtrout"
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    private func file(_ path: String, _ text: String) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func text(_ path: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8) }

    /// The script changes `OurNames` and leaves `OutsideNames`: a fault in it shows here. The module's name
    /// says whether it ran.
    func testTheRenameChangedTheNameInUseAndNoOther() throws {
        let module = try XCTUnwrap(String(reflecting: OurNames.self).split(separator: ".").first).lowercased()
        XCTAssertTrue(["tako", "sandtrout"].contains(module), module)
        XCTAssertEqual(OurNames.mcpServer, module)
        XCTAssertEqual(OurNames.toolPrefix, "mcp__\(module)__")
        XCTAssertEqual(OurNames.keychainPrefix, module + "-")
        XCTAssertEqual(OutsideNames.olderServers(), module == "tako" ? ["hyperterm"] : ["tako", "hyperterm"])
        XCTAssertEqual(OutsideNames.olderServices(OurNames.keychainPrefix + "x"), module == "tako" ? [] : ["tako-x"])
        XCTAssertEqual(OutsideNames.mcpServers, ["sandtrout", "tako", "hyperterm"])
        XCTAssertEqual(OutsideNames.mcpServerOnBox, "tako")
        XCTAssertEqual(OutsideNames.channelsRegisteredBefore, "channelsServerRenamedToTako")
        XCTAssertEqual(OutsideNames.projectFiles, [".sandtrout.json", ".tako.json", ".hyperterm.json"])
        XCTAssertEqual(OutsideNames.oldDataFolders, [".tako", ".hyperterm"])
        XCTAssertEqual(OutsideNames.commands, ["trout", "sandtrout", "tako", "ht"])
    }

    // MARK: - Tools and permissions

    func testToolsOfOlderNamesAreTheSameTools() {
        XCTAssertEqual(OutsideNames.currentTool("mcp__tako__send_message", server: now), "mcp__sandtrout__send_message")
        XCTAssertEqual(OutsideNames.currentTool("mcp__hyperterm__group", server: now), "mcp__sandtrout__group")
        XCTAssertEqual(OutsideNames.currentTool("mcp__tako_notes__add", server: now), "mcp__tako_notes__add")
        XCTAssertEqual(OutsideNames.olderServers(than: "tako"), ["hyperterm"], "before the rename nothing else is old")
    }

    /// A repository can bring a server called `tako`: once ours isn't, that name earns nothing on this Mac.
    func testOnlyABoxsAgentsHaveOurToolsUnderTheOldName() {
        XCTAssertEqual(OutsideNames.askedTool("mcp__tako__close_terminal", onBox: true, server: now), "mcp__sandtrout__close_terminal")
        XCTAssertEqual(OutsideNames.askedTool("mcp__tako__close_terminal", onBox: false, server: now), "mcp__tako__close_terminal")
        // There a server with our name of now came with the repository.
        XCTAssertEqual(OutsideNames.askedTool("mcp__sandtrout__close_terminal", onBox: true, server: now), "mcp__other-sandtrout__close_terminal")
        XCTAssertEqual(OutsideNames.askedTool("mcp__tako__close_terminal", onBox: true, server: "tako"), "mcp__tako__close_terminal", "before the rename")
        XCTAssertEqual(OutsideNames.askedTool("mcp__hyperterm__close_terminal", onBox: true, server: now), "mcp__hyperterm__close_terminal")
    }

    func testClaudesRulesAreCarried() {
        XCTAssertEqual(OutsideNames.carriedRules(["mcp__tako__send_message", "Bash(ls)", "mcp__tako", "mcp__hyperterm__*", "mcp__tako_notes"], server: now),
                       ["mcp__sandtrout__send_message", "mcp__sandtrout", "mcp__sandtrout__*"])
        XCTAssertTrue(OutsideNames.ruleCovers("mcp__sandtrout", tool: "mcp__sandtrout__group"))
        XCTAssertTrue(OutsideNames.ruleCovers("mcp__sandtrout__*", tool: "mcp__sandtrout__group"))
        XCTAssertFalse(OutsideNames.ruleCovers("mcp__sandtrout__group", tool: "mcp__sandtrout__group_all"))
    }

    func testTheUsersOwnRulesAreCarried() throws {
        try file(".claude/settings.json", #"{"permissions":{"allow":["mcp__tako__send_message","Read"],"ask":["mcp__hyperterm__group"],"deny":["mcp__tako__read_terminal"]}}"#)
        XCTAssertEqual(CarriedRules.fromUserSettings(home: folder, server: now),
                       ["allow": ["mcp__sandtrout__send_message"], "ask": ["mcp__sandtrout__group"], "deny": ["mcp__sandtrout__read_terminal"]])
    }

    /// All of our tools allowed and one refused: after the rename that one is still refused, the rest allowed.
    func testAllowingAllButOneStaysThat() throws {
        try file(".claude/settings.json", #"{"permissions":{"allow":["mcp__tako__*"],"deny":["mcp__tako__send_message"]}}"#)
        let own = ["mcp__sandtrout__set_status", "mcp__sandtrout__send_message", "mcp__browser__wait_for"]
        let rules = CarriedRules.permissions(allowing: own, carried: CarriedRules.fromUserSettings(home: folder, server: now))
        XCTAssertEqual(rules, ["allow": ["mcp__sandtrout__set_status", "mcp__browser__wait_for", "mcp__sandtrout__*"],
                               "deny": ["mcp__sandtrout__send_message"]])
        func has(_ list: String, _ tool: String) -> Bool { rules[list]!.contains { OutsideNames.ruleCovers($0, tool: tool) } }
        XCTAssertTrue(has("deny", "mcp__sandtrout__send_message"))
        for tool in ["mcp__sandtrout__start_agent", "mcp__sandtrout__set_status"] {
            XCTAssertTrue(has("allow", tool) && !has("deny", tool), tool)
        }
    }

    func testLearnedAnswersAreCarriedFromBothNames() {
        func record(_ approved: Int) -> ApprovalMemory.Record { .init(approved: approved, lastAt: Date(timeIntervalSince1970: 0)) }
        let kept = ApprovalMemory.renamingLegacyTools(["mcp__hyperterm__group": record(1), "mcp__tako__group": record(2), "Edit": record(3),
                                                       "mcp__tako__send_message": record(4), "mcp__sandtrout__send_message": record(5)], server: now)
        XCTAssertEqual(kept.mapValues(\.approved), ["mcp__sandtrout__group": 2, "Edit": 3, "mcp__sandtrout__send_message": 5])
    }

    // MARK: - Codex and agy

    /// A table with only our tools' settings has no command any more once we add ours elsewhere.
    func testCodexConfigOfTheOldServerCantStopCodex() {
        let toml = """
        [mcp_servers.tako.tools.send_message]
        approval_mode = "approve"
        [mcp_servers.sqlite]
        command = "sqlite-mcp"
        """
        let overrides = LazyMCP.codexOlderServer(LazyMCP.codexServers(toml), toml: toml, ht: "/b/ht", current: now)
        XCTAssertEqual(overrides.filter { $0 != "-c" }, [
            #"mcp_servers.tako.command="/b/ht""#, #"mcp_servers.tako.args=["mcp"]"#, "mcp_servers.tako.enabled=false",
            #"mcp_servers.sandtrout.tools.send_message.approval_mode="approve""#])
        XCTAssertEqual(LazyMCP.codexOlderServer([:], toml: "", ht: "/b/ht", current: now), [])
    }

    /// The overrides go over the file, so the newest name that says anything about a tool has the last word.
    func testAnOldYesInCodexNeverBeatsANewerNo() {
        func carried(_ toml: String) -> [String] {
            LazyMCP.codexOlderServer(LazyMCP.codexServers(toml), toml: toml, ht: "/b/ht", current: now).filter { $0.hasPrefix("mcp_servers.sandtrout.") }
        }
        let old = "[mcp_servers.tako.tools.group]\napproval_mode = \"approve\"\n"
        XCTAssertEqual(carried(old), [#"mcp_servers.sandtrout.tools.group.approval_mode="approve""#])
        for newer in ["[mcp_servers.sandtrout.tools.group]\napproval_mode = \"prompt\"\n",
                      "[mcp_servers.sandtrout]\ntools.group.approval_mode = \"prompt\"\n",
                      "[mcp_servers.sandtrout.tools]\ngroup = { approval_mode = \"prompt\" }\n",
                      "[mcp_servers.sandtrout]\ndefault_tools_approval_mode = \"prompt\"\n"] {
            XCTAssertEqual(carried(old + newer), [], newer)
        }
        XCTAssertEqual(carried("mcp_servers.sandtrout.tools.group.approval_mode = \"prompt\"\n" + old), [], "at the top of the file")
        XCTAssertEqual(carried("[mcp_servers.hyperterm.tools.group]\napproval_mode = \"approve\"\n" + old.replacingOccurrences(of: "approve\"", with: "prompt\"")),
                       [#"mcp_servers.sandtrout.tools.group.approval_mode="prompt""#])
        // What limits our tools comes along too.
        XCTAssertEqual(carried("[mcp_servers.tako]\ndisabled_tools = [\"group\"]\ndefault_tools_approval_mode = \"prompt\"\n"),
                       [#"mcp_servers.sandtrout.disabled_tools=["group"]"#, #"mcp_servers.sandtrout.default_tools_approval_mode="prompt""#])
    }

    func testAgyGetsTheNewServerInPlaceOfTheOld() throws {
        let old = try XCTUnwrap(AgyAdapter.mergedMCPConfig(existing: nil, ht: "/b/ht", browserPort: 1, name: "tako"))
        let new = try XCTUnwrap(AgyAdapter.mergedMCPConfig(existing: old, ht: "/b/ht", browserPort: 1, name: now))
        let servers = try XCTUnwrap((try JSONSerialization.jsonObject(with: new) as? [String: Any])?["mcpServers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["sandtrout", "browser"])
        let users = Data(#"{"mcpServers":{"tako":{"command":"theirs"}}}"#.utf8)
        let merged = try XCTUnwrap(AgyAdapter.mergedMCPConfig(existing: users, ht: "/b/ht", browserPort: 1, name: now))
        XCTAssertTrue(String(decoding: merged, as: UTF8.self).contains("theirs"), "a server of the user's stays")
    }

    func testAgyLoadsOnePlugin() throws {
        try file("agy/.agents/plugins/tako/plugin.json", "{}")
        try file("agy/.agents/plugins/sandtrout/plugin.json", "{}")
        AgyAdapter.removeOlderPlugins(root: folder, current: now)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("agy/.agents/plugins").path), ["sandtrout"])
    }

    // MARK: - Channels

    func testChannelsAreRegisteredAgainThoughTheyWereAsTako() throws {
        let name = "outside-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        ChannelsMigration.markDone(defaults, server: "tako")
        XCTAssertTrue(ChannelsMigration.isDone(defaults, server: "tako"))
        XCTAssertFalse(ChannelsMigration.isDone(defaults, server: now))
        ChannelsMigration.markDone(defaults, server: now)
        XCTAssertTrue(ChannelsMigration.isDone(defaults, server: now))
        XCTAssertFalse(defaults.bool(forKey: "channelsServerRenamedToTako"), "an old app opened again registers itself")
        // Which it does, in its own way: then ours is due once more.
        defaults.set(true, forKey: "channelsServerRenamedToTako")
        XCTAssertFalse(ChannelsMigration.isDone(defaults, server: now))
        XCTAssertEqual(ChannelsMigration.command(htPath: "/b/ht", server: now).components(separatedBy: "; "), [
            "claude mcp remove --scope user hyperterm >/dev/null 2>&1", "claude mcp remove --scope user tako >/dev/null 2>&1",
            "claude mcp remove --scope user sandtrout >/dev/null 2>&1", "claude mcp add --scope user sandtrout '/b/ht' mcp"])
    }

    // MARK: - Commands, files, variables

    func testEveryCommandLeadsToTheProgram() throws {
        let program = try file("App/ht", "#!/bin/sh\necho ran\n")
        // As the old app left them.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        AgentIntegration.link(folder.appendingPathComponent("bin/ht").path, to: "/Applications/Tako.app/ht")
        for _ in 0..<2 { AgentIntegration.linkCommands(in: folder.appendingPathComponent("bin"), to: program.path) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("bin").path).sorted(),
                       ["ht", "sandtrout", "tako", "trout"], "nothing half-made is left")
        for name in ["ht", "sandtrout", "tako", "trout"] {
            XCTAssertEqual(folder.appendingPathComponent("bin/" + name).resolvingSymlinksInPath().path, program.path)
        }
    }

    func testTheNewestProjectFileCounts() throws {
        try file("p/.hyperterm.json", #"{"dev":"oldest"}"#)
        XCTAssertEqual(ProjectConfig.load(for: folder.appendingPathComponent("p").path)?.dev, "oldest")
        try file("p/.tako.json", #"{"dev":"old"}"#)
        XCTAssertEqual(ProjectConfig.load(for: folder.appendingPathComponent("p").path)?.dev, "old")
        try file("p/.sandtrout.json", #"{"dev":"new"}"#)
        XCTAssertEqual(ProjectConfig.load(for: folder.appendingPathComponent("p").path)?.dev, "new")
    }

    func testVariablesAreGivenUnderBothNamesButNeverTheToken() {
        XCTAssertEqual(OutsideNames.withCopies(["HT_PORT": "4100", "HT_HOOK_TOKEN": "x", "PORT": "4100"]),
                       ["HT_PORT": "4100", "SANDTROUT_PORT": "4100", "HT_HOOK_TOKEN": "x", "PORT": "4100"])
    }

    // MARK: - Keychain

    func testSecretsAreFoundUnderTheOldNameAndKeptUnderTheNew() throws {
        let inner = MemorySecretStore(["tako-x": "secret"]), store = CarryingSecretStore(inner: inner)
        XCTAssertTrue(store.has("sandtrout-x"))
        XCTAssertEqual(store.read("sandtrout-x"), "secret")
        XCTAssertEqual(inner.read("sandtrout-x"), "secret")
        XCTAssertEqual(inner.read("tako-x"), "secret", "the old one stays")
        try store.save("newer", service: "sandtrout-x")
        XCTAssertEqual(store.read("sandtrout-x"), "newer")
        try store.remove("sandtrout-x")
        XCTAssertNil(store.read("sandtrout-x"), "what the user removed doesn't come back from the old name")
        XCTAssertFalse(store.has("sandtrout-x"))
    }

    func testASecretThatCantBeSavedAgainIsStillUsed() {
        let inner = MemorySecretStore(["tako-x": "secret"])
        inner.failNext(SecretStoreError("no"))
        XCTAssertEqual(CarryingSecretStore(inner: inner).read("sandtrout-x"), "secret")
        XCTAssertFalse(inner.has("sandtrout-x"))
    }

    private final class Hook: HookSecretStore {
        var state: HookSecretRead, adds = 0
        init(_ state: HookSecretRead) { self.state = state }
        func read() -> HookSecretRead { state }
        func add(_ data: Data) -> Bool { adds += 1; state = .found(data); return true }
    }

    func testTheHookSecretIsLookedForWhereItWas() throws {
        func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
        let secret = Data(repeating: 5, count: 32)
        let new = Hook(.missing), old = Hook(.missing), oldest = Hook(.found(secret))
        XCTAssertEqual(bytes(try HookSecret.load(store: new, older: [old, oldest]).get()), secret)
        XCTAssertEqual(new.state, .found(secret))
        // A no from an older place is no reason for a new secret.
        let empty = Hook(.missing), refused = Hook(.refused("locked"))
        XCTAssertThrowsError(try HookSecret.load(store: empty, older: [refused, oldest]).get())
        XCTAssertEqual(empty.adds, 0)
        // Nowhere: a new one, once.
        XCTAssertNoThrow(try HookSecret.load(store: empty, older: [Hook(.missing)]).get())
        XCTAssertEqual(empty.adds, 1)
    }

    func testTheHookSecretsAccountDoesntFollowTheFolder() {
        func places(_ service: String, _ support: String) -> [String] {
            OutsideNames.hookSecretPlaces(service: service, support: support, home: "/Users/u").map { $0.service + " " + $0.account }
        }
        XCTAssertEqual(places("sandtrout-hook-secret", "/Users/u/.sandtrout"),
                       ["sandtrout-hook-secret /Users/u/.tako", "sandtrout-hook-secret /Users/u/.hyperterm",
                        "tako-hook-secret /Users/u/.tako", "tako-hook-secret /Users/u/.hyperterm"])
        XCTAssertEqual(places("sandtrout-hook-secret", "/Users/u/.tako"), places("sandtrout-hook-secret", "/Users/u/.sandtrout"),
                       "the same while the data is still in the old folder")
        XCTAssertEqual(places("sandtrout-hook-secret", "/tmp/dev"), ["sandtrout-hook-secret /tmp/dev", "tako-hook-secret /tmp/dev"])
    }

    // MARK: - Trusted folders

    private let old = ["/Users/u/.tako", "/Users/u/.hyperterm"], new = "/Users/u/.sandtrout"

    func testClaudesTrustIsAddedAndNothingElseChanges() throws {
        let before = """
        {
          "cost": 0.1, "big": 12345678901234567890, "note": "a \\"projects\\": { \\u00e9",
          "projects": {
            "/Users/u/.tako/organizer": {"hasTrustDialogAccepted": true, "mcpServers": {"a": {"args": ["}", "]"]}}, "lastCost": 0.30000000000000004},
            "/Users/u/.tako/worktrees/x": {"hasTrustDialogAccepted": false},
            "/Users/u/.takoish": {"hasTrustDialogAccepted": true},
            "/Users/u/.hyperterm/worktrees/y": {
              "hasTrustDialogAccepted" : true
            }
          },
          "last": []
        }
        """
        let after = try XCTUnwrap(CarriedTrust.claude(Data(before.utf8), from: old, to: new))
        let text = String(decoding: after, as: UTF8.self)
        let projects = try XCTUnwrap((try JSONSerialization.jsonObject(with: after) as? [String: Any])?["projects"] as? [String: Any])
        XCTAssertEqual(projects.count, 6)
        XCTAssertTrue(FolderTrust.claudeTrusts("/Users/u/.sandtrout/organizer", config: ["projects": projects], home: "/Users/u"))
        XCTAssertTrue(FolderTrust.claudeTrusts("/Users/u/.sandtrout/worktrees/y", config: ["projects": projects], home: "/Users/u"))
        XCTAssertFalse(FolderTrust.claudeTrusts("/Users/u/.sandtrout/worktrees/x", config: ["projects": projects], home: "/Users/u"))
        // Without the two added pieces it is the same text, byte for byte.
        let first = ",\n    \"/Users/u/.sandtrout/organizer\": {\"hasTrustDialogAccepted\": true, \"mcpServers\": {\"a\": {\"args\": [\"}\", \"]\"]}}, \"lastCost\": 0.30000000000000004}"
        let second = ",\n    \"/Users/u/.sandtrout/worktrees/y\": {\n      \"hasTrustDialogAccepted\" : true\n    }"
        XCTAssertEqual(text.replacingOccurrences(of: first, with: "").replacingOccurrences(of: second, with: ""), before)
        XCTAssertEqual(CarriedTrust.claude(after, from: old, to: new), after, "nothing to add twice")
    }

    func testWhatCantBeReadIsntWritten() {
        for text in ["", "{", "[]", #"{"projects":[]}"#, #"{"projects":{"/Users/u/.tako/a":{"hasTrustDialogAccepted":true}}"#,
                     #"{"projects":{},"projects":{"/Users/u/.tako/a":{"hasTrustDialogAccepted":true}}}"#] {
            XCTAssertNil(CarriedTrust.claude(Data(text.utf8), from: old, to: new), text)
        }
        XCTAssertNil(CarriedTrust.codex(Data("a = \"\"\"\n[projects.\"/Users/u/.tako/a\"]\ntrust_level = \"trusted\"\n".utf8), from: old, to: new))
    }

    func testCodexAndAgyTrustTheNewPathsToo() throws {
        let config = "model = \"x\"\n[projects.\"/Users/u/.tako/organizer\"]\ntrust_level = \"trusted\"\n[projects.\"/Users/u/.tako/b\"]\ntrust_level = \"untrusted\""
        let codex = String(decoding: try XCTUnwrap(CarriedTrust.codex(Data(config.utf8), from: old, to: new)), as: UTF8.self)
        XCTAssertEqual(codex, config + "\n\n[projects.\"/Users/u/.sandtrout/organizer\"]\ntrust_level = \"trusted\"\n")
        XCTAssertEqual(CarriedTrust.codex(Data(codex.utf8), from: old, to: new), Data(codex.utf8))
        let settings = "{\"trustedWorkspaces\": [\n  \"/Users/u/p\",\n  \"/Users/u/.tako/organizer\"\n], \"x\": 1.10}"
        let agy = String(decoding: try XCTUnwrap(CarriedTrust.agy(Data(settings.utf8), from: old, to: new)), as: UTF8.self)
        XCTAssertEqual(agy, settings.replacingOccurrences(of: "organizer\"", with: "organizer\", \"/Users/u/.sandtrout/organizer\""))
        XCTAssertEqual(CarriedTrust.agy(Data(agy.utf8), from: old, to: new), Data(agy.utf8))
    }

    func testTheFilesOfAllAccountsAreDoneAndLinksAndModesStay() throws {
        let home = folder.path
        let trusted = "{\"projects\": {\"\(home)/.tako/organizer\": {\"hasTrustDialogAccepted\": true}}}"
        let main = try file("dotfiles/claude.json", trusted)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: main.path)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(".claude.json"), withDestinationURL: main)
        try file(".sandtrout/accounts/claude/work/.claude.json", trusted)
        try linkOldNames([".tako"])
        let defaults = try suite()
        CarriedTrust.run(support: folder.appendingPathComponent(".sandtrout"), home: folder, defaults: defaults)
        for path in ["dotfiles/claude.json", ".sandtrout/accounts/claude/work/.claude.json"] {
            XCTAssertTrue(try text(path).contains("\(home)/.sandtrout/organizer"), path)
        }
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent(".claude.json").path))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: main.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("dotfiles").path), ["claude.json"])
        // Taken back by the user: the next launch doesn't bring it back.
        try trusted.write(to: main, atomically: true, encoding: .utf8)
        CarriedTrust.run(support: folder.appendingPathComponent(".sandtrout"), home: folder, defaults: defaults)
        XCTAssertEqual(try text("dotfiles/claude.json"), trusted)
    }

    private func suite() throws -> UserDefaults {
        let name = "outside-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func linkOldNames(_ names: [String]) throws {
        for name in names {
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: folder.appendingPathComponent(".sandtrout"))
        }
    }

    /// A real ~/.hyperterm beside the moved folder has worktrees of its own.
    func testOnlyOldNamesOfTheSameFolderCount() throws {
        let trusted = "{\"projects\": {\"\(folder.path)/.hyperterm/worktrees/x\": {\"hasTrustDialogAccepted\": true}}}"
        try file(".claude.json", trusted)
        try file(".sandtrout/sessions.json", "[]")
        try file(".hyperterm/sessions.json", "[]")
        try linkOldNames([".tako"])
        CarriedTrust.run(support: folder.appendingPathComponent(".sandtrout"), home: folder, defaults: try suite())
        XCTAssertEqual(try text(".claude.json"), trusted)
    }

    func testTheNewestOldNameDecidesAlsoByANo() {
        let claude = Data(#"{"projects":{"/Users/u/.hyperterm/x":{"hasTrustDialogAccepted":true},"/Users/u/.tako/x":{"hasTrustDialogAccepted":false}}}"#.utf8)
        XCTAssertEqual(CarriedTrust.claude(claude, from: old, to: new), claude)
        let codex = Data("[projects.\"/Users/u/.hyperterm/x\"]\ntrust_level = \"trusted\"\n[projects.\"/Users/u/.tako/x\"]\ntrust_level = \"untrusted\"\n".utf8)
        XCTAssertEqual(CarriedTrust.codex(codex, from: old, to: new), codex)
        for no in ["[projects.'/Users/u/.tako/x']", "[ projects . \"/Users/u/.tako/x\" ]"] {
            let config = Data("[projects.\"/Users/u/.hyperterm/x\"]\ntrust_level = \"trusted\"\n\(no)\ntrust_level = \"untrusted\"\n".utf8)
            XCTAssertEqual(CarriedTrust.codex(config, from: old, to: new), config, no)
        }
    }

    func testAFileThatCantBeReadIsTriedAgain() throws {
        try file(".claude.json", "{")
        try file(".sandtrout/a", "")
        try linkOldNames([".tako"])
        let defaults = try suite()
        CarriedTrust.run(support: folder.appendingPathComponent(".sandtrout"), home: folder, defaults: defaults)
        XCTAssertNil(defaults.stringArray(forKey: CarriedTrust.doneKey))
        try file(".claude.json", "{\"projects\": {\"\(folder.path)/.tako/a\": {\"hasTrustDialogAccepted\": true}}}")
        CarriedTrust.run(support: folder.appendingPathComponent(".sandtrout"), home: folder, defaults: defaults)
        XCTAssertTrue(try text(".claude.json").contains("/.sandtrout/a"))
    }

    func testNothingHappensWhileTheFolderHasItsOldName() throws {
        let trusted = "{\"projects\": {\"\(folder.path)/.hyperterm/a\": {\"hasTrustDialogAccepted\": true}}}"
        try file(".claude.json", trusted)
        CarriedTrust.run(support: folder.appendingPathComponent(".tako"), home: folder, defaults: try suite())
        XCTAssertEqual(try text(".claude.json"), trusted)
    }

    func testAFileTheCLISavedMeanwhileIsLeftAlone() throws {
        let url = try file("a.json", "1")
        XCTAssertFalse(CarriedTrust.rewrite(url, beforeReplacing: { try? Data("2".utf8).write(to: url) }) { _ in Data("3".utf8) })
        XCTAssertEqual(try text("a.json"), "2")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["a.json"])
    }
}
// rebrand:keep-end
