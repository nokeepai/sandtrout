import AppKit
import SwiftUI

/// Opens what the owner clicked in a terminal or a chat.
@MainActor
enum ServerLinkOpener {
    static func open(_ text: String, from session: TerminalSession?) {
        // A terminal whose agent is gone may have been a server's.
        guard let session else { return refuse(.notALink) }
        guard session.spec.isCloud else {
            if let target = URL(string: text) { NSWorkspace.shared.open(target) }
            return
        }
        let place = ServerPlace.of(session)
        // Without a place nothing of the server's opens, and still nothing of this Mac's.
        let folders = place?.folders ?? .init(home: BoxStart.home, folder: BoxStart.home, onMac: session.spec.workPath)
        switch ServerLink(text, in: folders) {
        case .page(let url): NSWorkspace.shared.open(url)
        case .port(let port, let page): Task { await openPort(port, page: page, from: session, place) }
        case .file(let path):
            guard let place else { return ServerWords.report("This file can't be opened now.", "\(session.label)'s server isn't connected.") }
            ServerFileWindow.show(path, place: place, session: session)
        case .refused(let reason): refuse(reason)
        }
    }

    private static func openPort(_ port: UInt16, page: URL, from session: TerminalSession, _ place: ServerPlace?) async {
        guard let place else { return ServerWords.report("Port \(port) can't be opened now.", "\(session.label)'s server isn't connected.") }
        switch await ServerPorts.open(port, for: session, place) {
        case .success(let server): server.openOutside(address(page, on: server.port))
        case .failure(let problem): ServerWords.report("Port \(port) didn't open.", problem.words(port))
        }
    }

    /// The same page by the port of this Mac that leads there.
    static func address(_ page: URL, on port: Int) -> URL? {
        var parts = URLComponents(url: page, resolvingAgainstBaseURL: false)
        parts?.host = "localhost"
        parts?.port = port
        return parts?.url
    }

    private static func refuse(_ reason: ServerLink.Reason) {
        switch reason {
        case .notALink: ServerWords.report("Sandtrout didn't open this link.", "From a maker on your server only web pages and files on the server open.")
        case .outside: ServerWords.report("Sandtrout didn't open this path.", "Only files in your home folder on the server open.")
        case .systemPort: ServerWords.report("Sandtrout didn't open this port.", "Ports below 1024 and Sandtrout's own aren't opened on this Mac.")
        }
    }
}

extension View {
    /// Links in this text are the agent's: they open like those in its terminal.
    func opensLinks(from session: TerminalSession?) -> some View {
        environment(\.openURL, OpenURLAction { url in
            ServerLinkOpener.open(url.absoluteString, from: session)
            return .handled
        })
    }
}
