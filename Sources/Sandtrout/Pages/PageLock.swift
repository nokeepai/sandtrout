import Foundation

/// What a page may do, in one place and without WebKit, so that it can be checked by itself. A page
/// is an agent's work and is treated like a stranger's: it draws, asks for its own data, and nothing else.
enum PageLock {
    static let scheme = "tako-page"

    static func address(_ id: String) -> URL? { URL(string: "\(scheme)://\(id)/") }

    enum Request: Equatable {
        case page
        case data(String)
        case nothing
    }

    /// Exactly the page, or one of its data: no query, which could carry something, and no other page.
    static func request(_ url: URL?, method: String?, of id: String) -> Request {
        guard let url, (method ?? "GET") == "GET", let address = address(id)?.absoluteString else { return .nothing }
        let text = url.absoluteString
        if text == address { return .page }
        guard text.hasPrefix(address + "data/"), text.hasSuffix(".json") else { return .nothing }
        let name = String(text.dropFirst((address + "data/").count).dropLast(5))
        return DataRead.isName(name) ? .data(name) : .nothing
    }

    /// Only the page's own first address may be opened, and only as the whole page.
    static func mayOpen(_ url: URL?, isWholePage: Bool, id: String) -> Bool { isWholePage && url != nil && url == address(id) }

    /// Starts at nothing. Inline style and script, pictures written into the page, and its own data.
    static func policy(_ id: String) -> String {
        ["default-src 'none'", "script-src 'unsafe-inline'", "style-src 'unsafe-inline'", "img-src data:", "font-src data:",
         "connect-src \(scheme)://\(id)/data/", "form-action 'none'", "base-uri 'none'", "frame-src 'none'", "child-src 'none'",
         "worker-src 'none'", "object-src 'none'", "media-src 'none'", "manifest-src 'none'"].joined(separator: "; ")
    }

    static func headers(_ id: String, type: String, length: Int) -> [String: String] {
        ["Content-Type": type + "; charset=utf-8", "Content-Length": String(length), "Content-Security-Policy": policy(id),
         "X-Content-Type-Options": "nosniff", "X-DNS-Prefetch-Control": "off", "Referrer-Policy": "no-referrer", "Cache-Control": "no-store"]
    }

    /// The policy stands in the page too, before anything of the agent's, should the header not count.
    static func document(_ html: String, id: String) -> Data {
        let policy = policy(id).replacingOccurrences(of: "\"", with: "&quot;")
        return Data(("<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
            + "<meta name=\"referrer\" content=\"no-referrer\"><meta http-equiv=\"x-dns-prefetch-control\" content=\"off\">" + html).utf8)
    }

    /// The second lock, compiled by WebKit before anything is shown. Everything that isn't the page's
    /// own address is refused, whatever kind of request it is.
    static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^\(scheme)://"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}]
    """

    /// Runs first in every frame. The real switch for calls is in the web view's settings; this only
    /// takes the names away. New frames, windows and workers would each be a fresh start.
    static let script = """
    (() => {
      const gone = ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "RTCRtpTransceiver", "WebTransport", "WebSocket", "EventSource",
                    "Worker", "SharedWorker", "Notification", "open", "showOpenFilePicker"];
      for (const name of gone) { try { Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false }) } catch (error) {} }
      try { Object.defineProperty(navigator, "sendBeacon", { value: () => false, writable: false, configurable: false }) } catch (error) {}
    })();
    """
}
