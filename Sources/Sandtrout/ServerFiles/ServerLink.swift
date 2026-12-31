import Foundation

/// What a link or path printed by an agent on a server stands for. The text is the server's, so it
/// is not trusted: web pages, the server's own ports and paths in the login's home are all there is.
/// A path always means one on the server, never one of this Mac, and no app of this Mac is started.
enum ServerLink: Equatable {
    /// A page that isn't the server's own: the owner's browser opens it as it is.
    case page(URL)
    /// `localhost` as the agent means it: this port of its server.
    case port(UInt16, page: URL)
    /// A file or folder, absolute and in the login's home as far as its text tells. The server looks
    /// again at where it really leads.
    case file(String)
    case refused(Reason)

    enum Reason: Equatable { case notALink, outside, systemPort }

    /// Where the agent works, for paths that aren't whole.
    struct Folders: Equatable {
        var home: String
        var folder: String
        /// The same folder as this Mac names it: the terminal completes a relative path with it.
        var onMac: String?
    }

    private static let longest = 4096

    init(_ text: String, in folders: Folders) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= Self.longest, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            self = .refused(.notALink)
            return
        }
        if Self.matches(text, "^https?://") { self = Self.web(text) }
        else if Self.matches(text, #"^(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):[0-9]+(/|$)"#) { self = Self.web("http://" + text) }
        else if Self.matches(text, "^file:") { self = Self.fileURL(text, in: folders) }
        // "Makefile:12" is a line of a file; "mailto:x" and "vscode://x" would start an app.
        else if Self.matches(text, #"^[a-z][a-z0-9+-]*:(?![0-9]+(:[0-9]+)?:?$)"#) || text.contains("://") { self = .refused(.notALink) }
        else { self = Self.path(text, in: folders) }
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func web(_ text: String) -> ServerLink {
        guard let url = URL(string: text), let host = url.host(percentEncoded: false), !host.isEmpty else { return .refused(.notALink) }
        guard isLoopback(host) else { return .page(url) }
        let number = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        guard let port = BoxListener.port(Substring(String(number))) else { return .refused(.systemPort) }
        return .port(port, page: url)
    }

    static func isLoopback(_ host: String) -> Bool {
        // As a browser reads it: full-width letters and dots are plain ones.
        let plain = host.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: "\u{3002}", with: ".").lowercased()
        let name = plain.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        // "127.1", "0x7f.1" and "2130706433" are this machine too, and so is "::ffff:127.0.0.1".
        var v4 = in_addr(), v6 = in6_addr()
        if inet_aton(name, &v4) != 0 { return isLoopback(withUnsafeBytes(of: v4) { Array($0) }) }
        guard inet_pton(AF_INET6, name, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes.dropLast().allSatisfy({ $0 == 0 }) { return bytes[15] <= 1 }
        return bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10...11].allSatisfy { $0 == 0xFF } && isLoopback(Array(bytes.suffix(4)))
    }

    private static func isLoopback(_ v4: [UInt8]) -> Bool { v4[0] == 127 || v4 == [0, 0, 0, 0] }

    /// `ls --hyperlink` puts the server's name in: whatever is there, the path is on the server.
    private static func fileURL(_ text: String, in folders: Folders) -> ServerLink {
        guard let parts = URLComponents(string: text), parts.path.hasPrefix("/"), !parts.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return .refused(.notALink)
        }
        return path(parts.path, in: folders)
    }

    private static func path(_ text: String, in folders: Folders) -> ServerLink {
        let whole: String
        if text == "~" || text.hasPrefix("~/") { whole = folders.home + text.dropFirst() }
        else if text.hasPrefix("~") { return .refused(.outside) }
        else if let onMac = folders.onMac, text == onMac || text.hasPrefix(onMac + "/") { whole = folders.folder + text.dropFirst(onMac.count) }
        else if text.hasPrefix("/") { whole = text }
        else { whole = folders.folder + "/" + text }
        guard let path = resolved(whole), path == folders.home || path.hasPrefix(folders.home + "/") else { return .refused(.outside) }
        return .file(path)
    }

    /// Without "." and "..", by the text alone: this Mac's folders say nothing about the server's.
    private static func resolved(_ path: String) -> String? {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            guard part == ".." else { parts.append(part); continue }
            guard parts.popLast() != nil else { return nil }
        }
        return "/" + parts.joined(separator: "/")
    }
}
