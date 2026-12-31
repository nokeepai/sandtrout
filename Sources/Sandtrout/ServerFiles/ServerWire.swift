import AppKit

/// Sandtrout's connection for the ports of the brain's agents: one ssh that carries the tunnels and
/// says every two seconds what listens on the server. It is up only while a tunnel is open or wanted,
/// dials again by itself, and takes its tunnels with it when Sandtrout ends, however Sandtrout ends: the far
/// side stops as soon as nobody reads it.
@MainActor
final class ServerWire {
    /// Called with what listens, at every word from the server.
    var heard: ([BoxListener]) -> Void = { _ in }
    var dropped: () -> Void = {}
    /// Why it isn't up, for the owner; nil while it is.
    private(set) var problem: String?

    private let socket: String
    private let makeSSH: () throws -> Process
    private var process: Process?
    private var errors = ErrorTail()
    private var isWanted = false
    private var isDialing = false
    private var attempt = 0
    private var lastHeard = Date.distantPast
    private var watch: Timer?
    private var observers: [NSObjectProtocol] = []

    /// How long the server may be silent, a dial included, before the connection counts as dead.
    private static let patience: TimeInterval = 15

    init(socket: String = ServerWire.socketPath, makeSSH: @escaping () throws -> Process = ServerWire.ssh) {
        self.socket = socket
        self.makeSSH = makeSSH
    }

    /// Of its own: `ControlLink` ends what it finds under its name when it first dials.
    nonisolated static var socketPath: String { ControlLink.socketPath(boxID: "tunnels", home: LegacyNames.identityPath() + "#tunnels") }

    /// Fixed text, as anyone on this Mac can read it. A word is the listening addresses and a dot.
    nonisolated static let remote = "exec /bin/sh -c " + shellQuote("command -v ss >/dev/null || exit 3; "
        + "while l=$(ss -ltnH) && printf '%s\\n' \"$l\" | awk 'NF { print $4 }' && echo .; do sleep 2; done")

    nonisolated static func ssh() throws -> Process {
        let provider = DedicatedProvider()
        return try provider.ssh(to: provider.target(), remote: remote)
    }

    func start() {
        guard !isWanted else { return }
        isWanted = true
        attempt = 0
        observe()
        dial()
    }

    func stop() {
        isWanted = false
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0); NotificationCenter.default.removeObserver($0) }
        observers = []
        watch?.invalidate()
        watch = nil
        problem = nil
        end()
    }

    /// Asks the ssh that holds the connection, as `ControlLink` does.
    func forward(_ action: PortForward.Action, _ forward: PortForward) async -> Bool {
        guard process != nil else { return false }
        let args = ControlLink.forwardArguments(configPath: "/dev/null", socketPath: socket, alias: "tako", action, forward)
        return await Task.detached { ControlLink.output(of: ControlLink.sshPath, args, within: 5) }.value != nil
    }

    private func observe() {
        let woke = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.redial() }
        }
        let quits = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        observers = [woke, quits]
        watch = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.process != nil, Date().timeIntervalSince(self.lastHeard) > Self.patience else { return }
                self.redial()
            }
        }
    }

    /// The old connection is taken for dead: after a sleep ssh would need a minute to notice.
    private func redial() {
        guard isWanted else { return }
        attempt = 0
        end()
        dial()
    }

    private func end() {
        guard let old = process else { return }
        process = nil
        old.terminate()
        dropped()
    }

    private func dial() {
        guard isWanted, process == nil, !isDialing else { return }
        isDialing = true
        let socket = socket
        Task { [weak self] in
            // One left by a Sandtrout that crashed would keep its name, and ssh then shares nothing.
            await Task.detached { ControlLink.endMaster(at: socket) }.value
            guard let self else { return }
            self.isDialing = false
            guard self.isWanted, self.process == nil else { return }
            do { try self.run() } catch { self.failed(ServerWords.why(error)) }
        }
    }

    private func run() throws {
        let ssh = try makeSSH(), output = Pipe(), errors = ErrorTail(), words = ServerWireWords()
        ssh.arguments = ["-oControlMaster=yes", "-oControlPath=\(socket)", "-oControlPersist=no"] + (ssh.arguments ?? [])
        ssh.standardInput = FileHandle.nullDevice
        ssh.standardOutput = output
        ssh.standardError = errors.pipe
        output.fileHandleForReading.readabilityHandler = { [weak self, weak ssh] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            guard let word = words.take(data) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.hear(word, from: ssh) } }
        }
        ssh.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(ended) } }
        }
        try ssh.run()
        self.errors = errors
        process = ssh
        lastHeard = Date()
    }

    private func hear(_ listeners: [BoxListener], from ssh: Process?) {
        guard let ssh, process === ssh else { return }
        lastHeard = Date()
        problem = nil
        attempt = 0
        heard(listeners)
    }

    private func ended(_ ssh: Process) {
        guard process === ssh else { return }
        process = nil
        dropped()
        failed(ssh.terminationStatus == 3 ? "Your server has no “ss” command (package iproute2)." : LinkProblem.words(errors.text))
    }

    private func failed(_ words: String) {
        problem = words
        attempt += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(min(30, 1 << min(attempt - 1, 5)))) { [weak self] in
            MainActor.assumeIsolated { self?.dial() }
        }
    }
}

/// Puts the server's words together from the pieces ssh hands over. The newest whole one counts.
final class ServerWireWords: @unchecked Sendable {
    private let lock = NSLock()
    private var rest = ""
    private static let longest = 256 * 1024

    func take(_ data: Data) -> [BoxListener]? {
        lock.withLock {
            rest += String(decoding: data, as: UTF8.self)
            // A server that never ends a word gets no memory of this Mac for it.
            if rest.utf8.count > Self.longest { rest = "" }
            var lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
            rest = String(lines.removeLast())
            guard let end = lines.lastIndex(of: ".") else {
                rest = (lines + [Substring(rest)]).joined(separator: "\n")
                return nil
            }
            let begin = lines[..<end].lastIndex(of: ".").map { $0 + 1 } ?? 0
            rest = (lines[(end + 1)...] + [Substring(rest)]).joined(separator: "\n")
            return lines[begin..<end].compactMap { BoxListener(owner: "", address: String($0)) }
        }
    }
}
