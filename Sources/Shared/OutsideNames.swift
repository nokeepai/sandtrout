import Foundation

// rebrand:keep-start: how programs outside the app know it, now and before. scripts/rebrand.py skips this whole file.

/// The names by which other programs know the app: agent CLIs, their config files, the shell, the
/// Keychain. The app before was Tako, and Hyperterm before that; what they wrote down still holds.
/// The name in use now is `OurNames`, which the rename changes; until then it is the old one, and
/// nothing here finds anything to carry over.
enum OutsideNames {
    // MARK: - The MCP server

    /// Every name the app's MCP server has had, newest first.
    static let mcpServers = ["sandtrout", "tako", "hyperterm"]
    /// Its name on boxes and servers, where agents hold it from their start: it doesn't change there.
    static let mcpServerOnBox = "tako"

    static func olderServers(than current: String = OurNames.mcpServer) -> [String] {
        Array(mcpServers.drop { $0 != current }.dropFirst())
    }

    /// `mcp__tako__send_message` under the name in use now. Any other tool as it is.
    static func currentTool(_ tool: String, server: String = OurNames.mcpServer) -> String {
        for old in olderServers(than: server) where tool.hasPrefix("mcp__\(old)__") {
            return "mcp__\(server)__" + tool.dropFirst("mcp__\(old)__".count)
        }
        return tool
    }

    /// The tool an agent asks about, for the checks that trust the app's own. An agent on a box really
    /// has them under the old name. On this Mac nothing of ours has it any more, so a server called that
    /// is somebody else's (a project's .mcp.json can name one) and stays one. On a box it is the other way
    /// round: one that has our name of now is somebody else's there, and gets a name that is never ours.
    static func askedTool(_ tool: String, onBox: Bool, server: String = OurNames.mcpServer) -> String {
        guard onBox else { return tool }
        if tool.hasPrefix("mcp__\(mcpServerOnBox)__") { return currentTool(tool, server: server) }
        return tool.hasPrefix("mcp__\(server)__") ? "mcp__other-" + tool.dropFirst("mcp__".count) : tool
    }

    /// Whether a tool goes by a name the app's server had before.
    static func isOlderTool(_ tool: String, server: String = OurNames.mcpServer) -> Bool {
        currentTool(tool, server: server) != tool
    }

    /// Permission rules about the app's tools, written for an older name of its server, under the one in
    /// use now: `mcp__tako__send_message`, `mcp__tako__*`, or `mcp__tako` for all of them.
    static func carriedRules(_ rules: [String], server: String = OurNames.mcpServer) -> [String] {
        rules.compactMap { rule in
            for old in olderServers(than: server) {
                if rule == "mcp__\(old)" { return "mcp__\(server)" }
                if rule.hasPrefix("mcp__\(old)__") { return currentTool(rule, server: server) }
            }
            return nil
        }
    }

    static func ruleCovers(_ rule: String, tool: String) -> Bool {
        if rule == tool { return true }
        if rule.hasSuffix("*") { return tool.hasPrefix(rule.dropLast()) }
        return rule.components(separatedBy: "__").count == 2 && tool.hasPrefix(rule + "__")
    }

    /// Set once `tako` was registered for channels. True on every Mac that used them, so it can't say
    /// whether a later name was; an old app opened again sets it again.
    static let channelsRegisteredBefore = "channelsServerRenamedToTako"
    static let serverBefore = "tako"

    // MARK: - Commands and files

    /// What people type, first the one in use. Each leads to the same program; `ht` is what hooks,
    /// wrappers, running agents and other people's tools call, and stays for good.
    static let command = "trout"
    static let otherCommands = ["sandtrout", "tako"]
    static let programCommand = "ht"
    static let commands: Set<String> = [command, "sandtrout", "tako", programCommand]

    /// In the order they're read.
    static let projectFiles = [".sandtrout.json", ".tako.json", ".hyperterm.json"]

    /// Folder names the app's data had in the home folder, newest first.
    static let oldDataFolders = [".tako", ".hyperterm"]

    // MARK: - Variables

    /// The variables a terminal starts with, and beside each `HT_` one a copy named after the app, for
    /// people's own scripts and hooks. The app and `ht` read only `HT_`: were the copies read too, taking
    /// `HT_SOCKET` away would no longer keep a test copy off the real app. The token has no copy.
    static func withCopies(_ environment: [String: String]) -> [String: String] {
        var all = environment
        for (name, value) in environment where name.hasPrefix("HT_") && name != "HT_HOOK_TOKEN" {
            let copy = copyPrefix + name.dropFirst("HT_".count)
            if all[copy] == nil { all[copy] = value }
        }
        return all
    }

    static let copyPrefix = "SANDTROUT_"

    // MARK: - Keychain

    private static let keychainPrefixes = ["sandtrout-", "tako-"]

    /// What a Keychain item was called before.
    static func olderServices(_ service: String) -> [String] {
        guard let index = keychainPrefixes.firstIndex(where: service.hasPrefix) else { return [] }
        return keychainPrefixes[(index + 1)...].map { $0 + service.dropFirst(keychainPrefixes[index].count) }
    }

    /// Where the hook secret is kept, then where it was. Its account is a folder's path as text: for the
    /// standard folder always the old one, since a new path would read as "no secret yet", and a new
    /// secret shuts out every agent that runs on a server. A test copy's own folder keeps its own.
    static func hookSecretPlaces(service: String, support: String, home: String) -> [(service: String, account: String)] {
        let old = oldDataFolders.map { home + "/" + $0 }
        let accounts = support == home + "/.sandtrout" || old.contains(support) ? old : [support]
        return ([service] + olderServices(service)).flatMap { name in accounts.map { (name, $0) } }
    }
}
// rebrand:keep-end
