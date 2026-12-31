import Foundation

/// Whose name an agent's commits on a box carry. git refuses a first commit without one, and a new
/// server has none. The setup writes it into the clone's own config, and only what git there
/// doesn't know yet: a name the user set on the server stays.
///
/// It goes as variables of the setup alone, never in a script or a log.
enum GitAuthor {
    static let maxLength = 200

    /// As git on this Mac would sign a commit in `folder`: global config, includes and the
    /// repository's own, the last one set winning.
    static func environment(folder: String) -> [String: String] {
        let asked = gitResult(["-C", expandTilde(folder), "config", "-z", "--get-regexp", #"^user\.(name|email)$"#], timeout: 5)
        return asked.succeeded ? environment(config: asked.output) : [:]
    }

    /// `config`: git's records, each "<key>\n<value>" and ended by NUL.
    static func environment(config: String) -> [String: String] {
        let variables = ["user.name": "TAKO_GIT_NAME", "user.email": "TAKO_GIT_EMAIL"]
        var env: [String: String] = [:]
        for record in config.split(separator: "\0") {
            let parts = record.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let variable = variables[String(parts[0])] else { continue }
            env[variable] = plain(String(parts[1]))
        }
        return env
    }

    /// One line, as a commit's header is. Nil when nothing is left, or when git could take it for an option.
    private static func plain(_ value: String) -> String? {
        let words = value.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }
        let line = String(words.joined(separator: " ").prefix(maxLength))
        return line.isEmpty || line.hasPrefix("-") ? nil : line
    }
}
