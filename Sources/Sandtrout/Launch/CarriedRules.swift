import Foundation

/// What the user told Claude Code about the app's own tools ("don't ask again" for
/// `mcp__sandtrout__send_message`) is written down under the MCP server's name. After that name changes
/// Claude would ask about each again, and forget what was refused. The user's files are only read.
///
/// Only the user's own settings, and only handed to Claude, which decides: a refusal there comes before
/// any "allow". A project's files are left out, as an agent can write them; a tool allowed in just one
/// project is asked about once more.
enum CarriedRules {
    /// The rules of the user's own settings for the server's older names, under the one in use now, by
    /// list ("allow", "ask", "deny"). They go into the settings each agent starts with.
    static func fromUserSettings(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 server: String = OurNames.mcpServer) -> [String: [String]] {
        rules(in: home.appendingPathComponent(".claude/settings.json"))
            .mapValues { OutsideNames.carriedRules($0, server: server) }.filter { !$0.value.isEmpty }
    }

    /// What we allow, with the user's carried rules beside it. A tool the user refused under the server's
    /// older name isn't allowed by us under the new one; Claude puts a refusal before any "allow".
    static func permissions(allowing own: [String], carried: [String: [String]]) -> [String: [String]] {
        let refused = (carried["deny"] ?? []) + (carried["ask"] ?? [])
        let allow = own.filter { tool in !refused.contains { OutsideNames.ruleCovers($0, tool: tool) } }
        return carried.merging(["allow": allow]) { carried, ours in ours + carried.filter { !ours.contains($0) } }
    }

    private static func rules(in file: URL) -> [String: [String]] {
        guard let data = try? Data(contentsOf: file),
              let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let permissions = settings["permissions"] as? [String: Any] else { return [:] }
        return ["allow", "ask", "deny"].reduce(into: [:]) { $0[$1] = permissions[$1] as? [String] }
    }
}
