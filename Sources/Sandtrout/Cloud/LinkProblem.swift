import Foundation

/// Why the link to the server is down, in words the owner can act on. ssh's own last line says it
/// best, but it can hold the server's address, which goes in no log and on no card.
enum LinkProblem {
    static let noListener = "Sandtrout's own listener isn't up on this Mac. Restart Sandtrout"

    static func words(_ said: String) -> String {
        let text = said.lowercased()
        let known: [(String, String)] = [
            ("too long for unix domain socket", "ssh can't make its socket: the temporary folder's path is too long"),
            ("remote port forwarding failed", "port \(ControlLink.boxPort) on the server is taken, by an old connection or another Mac"),
            ("host key verification failed", "the server's host key isn't the one Sandtrout knows"),
            ("permission denied", "the server refused this Mac's SSH key"),
            ("connection refused", "the server refuses SSH connections, or the tunnel to it isn't running"),
            ("could not resolve hostname", "the server's name can't be found. Check the network"),
            ("timed out", "the server doesn't answer. Check the network"),
            ("no route to host", "the server can't be reached. Check the network"),
            ("network is unreachable", "this Mac has no network"),
            ("connection reset", "the connection was cut"),
            ("connection closed", "the server closed the connection"),
            ("broken pipe", "the connection was cut"),
        ]
        if let match = known.first(where: { text.contains($0.0) }) { return match.1 }
        let last = said.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let line = withoutAddresses(BoxText.printable(last)).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? "the connection ended without a word" : "ssh said: " + String(line.prefix(160))
    }

    static func withoutAddresses(_ text: String) -> String {
        [#"[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+"#, #"\b\d{1,3}(\.\d{1,3}){3}\b"#, #"(?<![0-9A-Za-z:])(?:(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?|::[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*|(?:[0-9A-Fa-f]{1,4}:){3,}[0-9A-Fa-f]{1,4})(?![0-9A-Za-z])"#,
         #"\b(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}\b"#]
            .reduce(text) { $0.replacingOccurrences(of: $1, with: "<server>", options: .regularExpression) }
    }
}
