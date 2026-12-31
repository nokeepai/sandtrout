import Foundation

/// Where an agent on a server is, and the way to its files. The one place that knows the two kinds
/// of server agents: those started over Sandtrout's own link (`CloudSessions`) and those the brain runs.
@MainActor
struct ServerPlace {
    let folders: ServerLink.Folders
    let files: ServerFiles
    /// How ssh gets there, for an editor.
    let endpoint: () throws -> BoxEndpoint
    /// Nil for the brain's agents, whose ports Sandtrout reaches over a connection of its own.
    let box: String?

    var folder: String { folders.folder }

    /// Nil for an agent on this Mac, and for one whose server Sandtrout hasn't reached yet.
    static func of(_ session: TerminalSession) -> ServerPlace? {
        guard session.spec.isCloud else { return nil }
        if session.isOnBrain { return onBrain(session) }
        if let sessions = CloudSessions.active, let known = sessions.boxPlace(of: session.id) { return linked(session, sessions, home: known.home) }
        return nil
    }

    private static func linked(_ session: TerminalSession, _ sessions: CloudSessions, home: String) -> ServerPlace? {
        guard let box = sessions.boxID(of: session.id), let folder = session.boxFolder else { return nil }
        let provider = sessions.provider, id = session.id
        return ServerPlace(folders: .init(home: home, folder: folder, onMac: session.spec.workPath),
                           files: ServerFiles { try await provider.run(box, command: $0, env: [:], stdin: $1, timeoutSeconds: $2) },
                           endpoint: { [weak sessions] in
                               guard let link = sessions?.openLink(of: id)?.0 else { throw BoxError.stopped }
                               return link.endpoint
                           }, box: box)
    }

    /// The brain's agents have a path of the server for their folder.
    private static func onBrain(_ session: TerminalSession) -> ServerPlace {
        ServerPlace(folders: .init(home: BoxStart.home, folder: session.spec.cwd, onMac: nil), files: service,
                    endpoint: { try dedicated(DedicatedProvider()) }, box: nil)
    }

    /// The files of the login the brain's agents run as, also before there is an agent.
    nonisolated static var service: ServerFiles {
        let provider = DedicatedProvider()
        return ServerFiles { try await provider.run(try provider.target().id, command: $0, env: [:], stdin: $1, timeoutSeconds: $2) }
    }

    private static func dedicated(_ provider: DedicatedProvider) throws -> BoxEndpoint {
        let host = try provider.target(), alias = "tako-\(host.id)"
        // Making the command writes the file with the host's key, which the editor's ssh checks too.
        _ = try provider.ssh(to: host, remote: "true")
        let keys = provider.directory.appendingPathComponent("ssh/\(host.id).pin").path
        return BoxEndpoint(boxID: host.id, user: "user", ipv6: nil, host4: host.host, port4: host.port, hostKeyAlias: alias, knownHostsPath: keys)
    }
}

/// What went wrong, for the owner.
enum ServerWords {
    static func why(_ error: Error) -> String {
        switch error {
        case ServerFiles.Failure.missing: "It isn't on the server (any more)."
        case ServerFiles.Failure.outside: "It leads out of your home folder on the server, so Sandtrout leaves it closed."
        case ServerFiles.Failure.unreadable: "The server doesn't let Sandtrout read it."
        case ServerFiles.Failure.changed: "It changed while it was being read. Try again."
        case ServerFiles.Failure.tooLarge(let most): "It is larger than \(size(most))."
        case ServerFiles.Failure.server(let words): words.isEmpty ? "The server gave no answer." : words
        case BoxError.transport(let words): "Your server can't be reached. " + words
        case BoxError.stopped: "Your server isn't connected now."
        case let error as BoxError: String(describing: error)
        default: error.localizedDescription
        }
    }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    @MainActor static func report(_ headline: String, _ detail: String) {
        TerminalSessionFactory.store?.report(UserFacingError(headline: headline, detail: detail))
    }
}
