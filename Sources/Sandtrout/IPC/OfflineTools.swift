import Foundation

/// What `ht mcp` on a box answers by itself while the link to the Mac is down (RemoteAgentConfig).
/// A CLI asks a server for its tools once, when it starts: without an answer then, the agent has no
/// tools until it is started again, however soon the link is back.
///
/// Made by the code that answers over the bridge, so the two can't differ: `BridgeScope.tools`
/// decides here too.
enum OfflineTools {
    /// By server name: the results of `initialize` and `tools/list`.
    static func contents(offersBrowser: Bool) -> String {
        var servers: [String: Any] = [OutsideNames.mcpServerOnBox: ["initialize": answer("initialize"), "tools": answer("tools/list")["tools"] ?? []]]
        if offersBrowser { servers["browser"] = ["initialize": CloudBrowserServer.handshake(version: nil), "tools": CloudBrowserTools.list] }
        // Sorted: the box's files are told apart by their contents.
        let data = (try? JSONSerialization.data(withJSONObject: servers, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Neither request reaches a terminal, so the core answers both at once, for no one in particular.
    private static func answer(_ method: String) -> [String: Any] {
        let core = MCPServerCore(sessionID: nil, selfLabel: nil, cwd: "", heavyCommand: nil, send: { _, done in done(.success(.failure("offline"))) })
        var result: [String: Any] = [:]
        core.handle(["jsonrpc": "2.0", "id": 1, "method": method], isNaib: false, me: { $0(nil) }) { reply in
            result = reply.map { AskChrome.offered(BridgeRouter.forBox($0)) }?["result"] as? [String: Any] ?? [:]
        }
        return result
    }
}
