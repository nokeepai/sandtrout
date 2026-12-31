import CryptoKit
import Foundation

/// The user's own stdio MCP servers, rewritten so each agent starts its own copy through
/// `ht mcp-lazy` on first use instead of at launch. The user's config files are only read.
enum LazyMCP {
    /// Names Sandtrout's own MCP servers use, and those the main one had before: Claude channels
    /// registered it under them in the user's config, so a server called that is left as it is.
    static let reservedNames = Set(OutsideNames.mcpServers + ["browser"])

    static var cacheDirectory: URL {
        ControlPaths.supportDirectory.appendingPathComponent("mcp-cache", isDirectory: true)
    }

    /// One cache per server: its command, arguments and the values of its configured env.
    static func cacheKey(command: String, arguments: [String], environment: [String: String]) -> String {
        let parts = [command] + arguments + environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let data = (try? JSONSerialization.data(withJSONObject: parts)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func proxyArguments(name: String, command: String, arguments: [String], envKeys: [String]) -> [String] {
        var args = ["mcp-lazy", "--name", name]
        if !envKeys.isEmpty { args += ["--env-keys", envKeys.sorted().joined(separator: ",")] }
        return args + ["--", command] + arguments
    }

    // MARK: - Claude

    /// Claude's user-scope servers with the local scope for `projectPath` on top (both from
    /// ~/.claude.json), each stdio one rewritten to run through `ht`. Passed with --mcp-config they
    /// replace the same-named originals; http/sse, disabled and eager servers are left out, so
    /// Claude's own config still decides them.
    static func claudeServers(config: [String: Any], projectPath: String, ht: String, eager: Set<String>) -> [String: Any] {
        let project = (config["projects"] as? [String: Any])?[projectPath] as? [String: Any]
        var servers = config["mcpServers"] as? [String: Any] ?? [:]
        servers.merge(project?["mcpServers"] as? [String: Any] ?? [:]) { _, local in local }
        let skipped = Set(project?["disabledMcpServers"] as? [String] ?? []).union(eager).union(reservedNames)
        var wrapped: [String: Any] = [:]
        for (name, value) in servers where !skipped.contains(name) {
            guard var server = value as? [String: Any], (server["type"] as? String ?? "stdio") == "stdio",
                  let command = server["command"] as? String else { continue }
            let env = server["env"] as? [String: String] ?? [:]
            server["command"] = ht
            server["args"] = proxyArguments(name: name, command: command, arguments: server["args"] as? [String] ?? [],
                                            envKeys: Array(env.keys))
            wrapped[name] = server
        }
        return wrapped
    }

    /// The folder among `places` Claude keeps a project entry for, else the last.
    static func claudeProject(_ config: [String: Any], among places: [String]) -> String {
        let projects = config["projects"] as? [String: Any] ?? [:]
        return places.first { projects[$0] != nil } ?? places.last ?? ""
    }

    /// The default account's stdio servers that `own`, another account's config, has nothing of the
    /// same name for. One that account turned off stays off. Servers reached by URL are left out:
    /// their sign-in belongs to the account it was made on.
    static func sharedClaudeServers(from shared: [String: Any], to own: [String: Any], places: [String], ht: String) -> [String: Any] {
        let project = (own["projects"] as? [String: Any])?[claudeProject(own, among: places)] as? [String: Any]
        let known = Set((own["mcpServers"] as? [String: Any] ?? [:]).keys)
            .union((project?["mcpServers"] as? [String: Any] ?? [:]).keys)
            .union(project?["disabledMcpServers"] as? [String] ?? [])
        return claudeServers(config: shared, projectPath: claudeProject(shared, among: places), ht: ht, eager: [])
            .filter { !known.contains($0.key) }
    }

    // MARK: - Codex

    /// `-c` overrides that run each stdio server in Codex's config.toml through `ht`; its env, cwd
    /// and timeouts stay as configured. Servers with a url, disabled ones, and names Codex can't
    /// take as a dotted key are left alone.
    static func codexOverrides(configTOML: String, ht: String, eager: Set<String>) -> [String] {
        let servers = codexServers(configTOML)
        var overrides: [String] = []
        for name in servers.keys.sorted() where !eager.contains(name) && !reservedNames.contains(name) {
            let server = servers[name]!
            guard let command = server["command"] as? String, server["url"] == nil, server["enabled"] as? Bool != false,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { continue }
            let env = server["env"] as? [String: Any] ?? [:]
            let args = proxyArguments(name: name, command: command, arguments: server["args"] as? [String] ?? [],
                                      envKeys: Array(env.keys))
            overrides += ["-c", "mcp_servers.\(name).command=\(tomlString(ht))",
                          "-c", "mcp_servers.\(name).args=[\(args.map(tomlString).joined(separator: ","))]"]
        }
        return overrides + codexOlderServer(servers, toml: configTOML, ht: ht)
    }

    /// What config.toml says about our server under an older name. Codex refuses to start over a server
    /// it can't run, and a table that only sets up our tools is one now that we no longer add the command
    /// to it: it gets the command and is turned off. What it says about using our tools goes to the name in
    /// use, setting by setting, and for each the newest name that says anything decides: these overrides go
    /// over the file, so an old "approve" must never beat what the user chose since.
    static func codexOlderServer(_ servers: [String: [String: Any]], toml: String, ht: String,
                                 current: String = OurNames.mcpServer) -> [String] {
        var overrides: [String] = []
        var decided = Set(codexServerSettings(toml, server: current).map(\.path))
        for old in OutsideNames.olderServers(than: current) {
            let settings = codexServerSettings(toml, server: old)
            if servers[old] == nil, settings.isEmpty { continue }
            if servers[old]?["command"] == nil, servers[old]?["url"] == nil {
                overrides += ["-c", "mcp_servers.\(old).command=\(tomlString(ht))", "-c", "mcp_servers.\(old).args=[\"mcp\"]",
                              "-c", "mcp_servers.\(old).enabled=false"]
            }
            let newer = decided
            for (path, value) in settings {
                decided.insert(path)
                // A newer rule for all tools stands before an older one for a single tool.
                guard !newer.contains(path), !(path.last == "approval_mode" && newer.contains([allToolsMode])),
                      let text = carriedValue(path, value) else { continue }
                overrides += ["-c", "mcp_servers.\(current).\(path.joined(separator: "."))=\(text)"]
            }
        }
        return overrides
    }

    private static let allToolsMode = "default_tools_approval_mode"

    /// A setting about which of our tools may be used, and how, in TOML. Nil for any other.
    private static func carriedValue(_ path: [String], _ value: Any) -> String? {
        guard path.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } }) else { return nil }
        if path == ["enabled_tools"] || path == ["disabled_tools"] {
            return (value as? [String]).map { "[" + $0.map(tomlString).joined(separator: ",") + "]" }
        }
        if path == [allToolsMode] || (path.count == 3 && path[0] == "tools" && path[2] == "approval_mode") { return (value as? String).map(tomlString) }
        if path.count == 3, path[0] == "tools", let flag = value as? Bool { return flag ? "true" : "false" }
        return nil
    }

    /// Every setting of one server, however the file writes it: tables, dotted keys or inline tables.
    private static func codexServerSettings(_ toml: String, server: String) -> [(path: [String], value: Any)] {
        var found: [(path: [String], value: Any)] = []
        func add(_ path: [String], _ value: Any) {
            if let table = value as? [String: Any] { return table.sorted { $0.key < $1.key }.forEach { add(path + [$0.key], $0.value) } }
            if path.count > 2, path[0] == "mcp_servers", path[1] == server { found.append((Array(path.dropFirst(2)), value)) }
        }
        eachTOMLValue(toml) { table, key, value in add(table + key, value) }
        return found
    }

    /// `[mcp_servers.<name>]` tables (and their `.env` subtables) from a TOML document.
    static func codexServers(_ toml: String) -> [String: [String: Any]] {
        var servers: [String: [String: Any]] = [:]
        eachTOMLValue(toml) { table, key, value in
            guard table.first == "mcp_servers", key.count == 1 else { return }
            if table.count == 2 {
                servers[table[1], default: [:]][key[0]] = value
            } else if table.count == 3, table[2] == "env" {
                var env = servers[table[1], default: [:]]["env"] as? [String: Any] ?? [:]
                env[key[0]] = value
                servers[table[1], default: [:]]["env"] = env
            }
        }
        return servers
    }

    /// Every value, with the path of the `[table]` it stands in (none at the top) and its key.
    private static func eachTOMLValue(_ toml: String, _ body: ([String], [String], Any) -> Void) {
        var scanner = TOMLScanner(Array(toml))
        var table: [String]? = []
        while scanner.skipBlank() {
            if scanner.peek == "[" {
                scanner.advance()
                let arrayTable = scanner.peek == "["
                if arrayTable { scanner.advance() }
                let path = scanner.key()
                table = arrayTable ? nil : path
                scanner.skipLine()
                continue
            }
            let key = scanner.key()
            guard scanner.peek == "=" else { scanner.skipLine(); continue }
            scanner.advance()
            let value = scanner.value()
            scanner.skipLine()
            if let table, let value { body(table, key, value) }
        }
    }

    static func tomlString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7f { out += String(format: "\\u%04X", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}

/// Enough TOML for MCP server tables: strings, arrays, inline tables, booleans; anything else
/// is kept as its raw text.
private struct TOMLScanner {
    let chars: [Character]
    var index = 0

    init(_ chars: [Character]) { self.chars = chars }

    var peek: Character? { index < chars.count ? chars[index] : nil }
    mutating func advance() { index += 1 }

    mutating func skipSpaces() {
        while let c = peek, c == " " || c == "\t" { advance() }
    }

    /// Skips whitespace, newlines and comments; false at the end.
    mutating func skipBlank() -> Bool {
        while let c = peek {
            if c == "#" { skipLine() } else if c.isWhitespace { advance() } else { return true }
        }
        return false
    }

    mutating func skipLine() {
        while let c = peek, c != "\n" { advance() }
    }

    /// A dotted key: bare or quoted segments.
    mutating func key() -> [String] {
        var parts: [String] = []
        while true {
            skipSpaces()
            if peek == "\"" || peek == "'" {
                parts.append(string() ?? "")
            } else {
                var bare = ""
                while let c = peek, c.isLetter || c.isNumber || c == "_" || c == "-" { bare.append(c); advance() }
                parts.append(bare)
            }
            skipSpaces()
            guard peek == "." else { return parts }
            advance()
        }
    }

    mutating func value() -> Any? {
        skipSpaces()
        switch peek {
        case nil: return nil
        case "\"", "'": return string()
        case "[":
            advance()
            var items: [Any] = []
            while skipBlank(), peek != "]" {
                if peek == "," { advance(); continue }
                let before = index
                guard let item = value() else { return items }
                // A stray `}` (or similar) parses to nothing and consumes nothing: skip it so the loop ends.
                if index == before { advance(); continue }
                items.append(item)
            }
            advance()
            return items
        case "{":
            advance()
            var table: [String: Any] = [:]
            while true {
                skipSpaces()
                guard let c = peek, c != "}", c != "\n" else { advance(); return table }
                if c == "," { advance(); continue }
                let key = self.key()
                guard peek == "=" else { return table }
                advance()
                if let value = value(), let last = key.last { table[last] = value }
            }
        default:
            var raw = ""
            while let c = peek, !",]}#\n".contains(c) { raw.append(c); advance() }
            raw = raw.trimmingCharacters(in: .whitespaces)
            if raw == "true" || raw == "false" { return raw == "true" }
            return raw
        }
    }

    /// A basic ("…", with escapes) or literal ('…') string, single- or multi-line.
    mutating func string() -> String? {
        guard let quote = peek else { return nil }
        let multi = index + 2 < chars.count && chars[index + 1] == quote && chars[index + 2] == quote
        index += multi ? 3 : 1
        if multi && peek == "\n" { advance() }
        var out = ""
        while let c = peek {
            if c == quote, !multi || (index + 2 < chars.count && chars[index + 1] == quote && chars[index + 2] == quote) {
                index += multi ? 3 : 1
                return out
            }
            advance()
            guard quote == "\"", c == "\\", let e = peek else { out.append(c); continue }
            advance()
            switch e {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "r": out.append("\r")
            case "u", "U":
                let length = e == "u" ? 4 : 8
                let hex = String(chars[index..<min(index + length, chars.count)])
                index += length
                if let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) { out.unicodeScalars.append(scalar) }
            default: out.append(e)
            }
        }
        return out
    }
}
