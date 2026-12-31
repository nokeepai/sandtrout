import Foundation

/// The service as it is installed on the server, and the fixed commands Sandtrout runs there for it.
enum BrainInstall {
    /// This Mac's name among the service's windows.
    static let window = "mac"
    static let missingCode = 44
    static let connect = command("connect")
    /// Prints the token, once. Never shown, logged or put in an error.
    static let addWindow = command("client add " + window)
    static let removeWindow = command("client remove " + window)

    private static func command(_ arguments: String) -> String {
        "p=\"$HOME/.local/bin/tako-brain\"; [ -x \"$p\" ] || exit \(missingCode); exec \"$p\" \(arguments)"
    }

    /// The Keychain item for one server's token.
    static func keychainService(host: String) -> String { OurNames.keychainPrefix + "brain-token-" + host }

    /// The token in what `addWindow` printed: its last line.
    static func token(in output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2, let last = lines.last, (20...200).contains(last.utf8.count),
              last.range(of: "\\A[A-Za-z0-9_-]+\\z", options: .regularExpression) != nil else { return nil }
        return last
    }

    /// The server's end of the connection's own tunnel, in what ssh says while it connects.
    static func tunnelPort(in errors: String) -> Int? {
        let line = errors.split(whereSeparator: \.isNewline).first { $0.hasPrefix(tunnelWords) }
        return line.flatMap { $0.dropFirst(tunnelWords.count).split(separator: " ").first }.flatMap { Int($0) }.flatMap { (1...65_535).contains($0) ? $0 : nil }
    }

    /// Without what ssh says about the tunnel: that is no reason why a connection ended.
    static func withoutTunnel(_ errors: String) -> String {
        errors.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix(tunnelWords) && !$0.hasPrefix("Warning: remote port forwarding failed") }.joined(separator: "\n")
    }

    private static let tunnelWords = "Allocated port "

    enum Trouble: Equatable { case missing, notRunning, nameTaken, other }

    static func trouble(code: Int?, errors: String) -> Trouble {
        if code == missingCode { return .missing }
        if errors.contains("tako-brain: the service isn't running") { return .notRunning }
        return errors.contains("(name_taken)") ? .nameTaken : .other
    }
}

enum BrainLinkEvent: Sendable {
    case lines([BrainLine])
    /// A line was too long, or no JSON. Nothing after it can be used.
    case unreadable(String)
    /// The tunnel to this Mac's bridge is open, on this port of the server's own address.
    case tunnel(Int)
    case ended(code: Int?, errors: String)
}

/// One open connection to the service.
@MainActor
protocol BrainConnection: AnyObject {
    func write(_ line: Data)
    /// Ends it at once. No event comes after this.
    func close()
}

/// `trout-server connect` on the server, over an ssh of its own: the agents' link comes and goes with
/// them, and sshd allows few sessions on one connection. The token goes through standard input.
@MainActor
final class BrainPipe: BrainConnection {
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private let errors: ErrorTail
    /// Writing blocks while the pipe is full, so it happens off the main thread, in order.
    private let writing = DispatchQueue(label: "dev.tako.brain.write")
    private let onEvent: @MainActor (BrainLinkEvent) -> Void
    private var isOver = false
    private var hasExited = false
    private var hasClosedOutput = false
    private var hasTunnel = false

    init(_ process: Process, onEvent: @escaping @MainActor (BrainLinkEvent) -> Void) throws {
        self.process = process
        self.onEvent = onEvent
        let news = News()
        errors = ErrorTail { news.told() }
        news.told = { [weak self] in Self.onMain { self?.readErrors() } }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors.pipe
        #if canImport(Darwin)
        // An ssh that is gone must not take Sandtrout down with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        process.terminationHandler = { [weak self] _ in
            Self.onMain { self?.exited() }
        }
        read()
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw error
        }
    }

    private func readErrors() {
        guard !hasTunnel, let port = BrainInstall.tunnelPort(in: errors.text) else { return }
        hasTunnel = true
        tell(.tunnel(port))
    }

    /// Set once the pipe itself is there.
    private final class News: @unchecked Sendable { var told: @Sendable () -> Void = {} }

    private func read() {
        // Lines are cut and read here, not on the main thread: a snapshot can be megabytes.
        let reader = Reader()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            let events = data.isEmpty ? [] : reader.events(adding: data)
            Self.onMain {
                events.forEach { self?.tell($0) }
                if data.isEmpty { self?.closedOutput() }
            }
        }
    }

    /// The main queue keeps the order in which the blocks come.
    nonisolated private static func onMain(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
    }

    private func tell(_ event: BrainLinkEvent) {
        if !isOver { onEvent(event) }
    }

    func write(_ line: Data) {
        guard !isOver else { return }
        let handle = input.fileHandleForWriting
        // A failure shows as the end of ssh.
        writing.async { try? handle.write(contentsOf: line) }
    }

    func close() {
        guard !isOver else { return }
        isOver = true
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        let handle = input.fileHandleForWriting
        writing.async { try? handle.close() }
    }

    /// Its last words may still be in the pipe: the end counts once both are over.
    private func exited() {
        hasExited = true
        if hasClosedOutput { return end() }
        // Something ssh left behind can hold the pipe open.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    private func closedOutput() {
        hasClosedOutput = true
        if hasExited { end() }
    }

    private func end() {
        guard !isOver else { return }
        let code = process.terminationReason == .exit ? Int(process.terminationStatus) : nil
        tell(.ended(code: code, errors: BrainInstall.withoutTunnel(errors.text)))
        close()
    }

    /// Used by one reading handler at a time.
    private final class Reader: @unchecked Sendable {
        private var lines = BrainLineReader()
        private var isBroken = false

        func events(adding data: Data) -> [BrainLinkEvent] {
            guard !isBroken else { return [] }
            var read: [BrainLine] = []
            for line in lines.lines(adding: data) {
                guard let message = BrainLine(line) else {
                    isBroken = true
                    return [.lines(read), .unreadable("the service sent something Sandtrout can't read")]
                }
                read.append(message)
            }
            guard lines.isOverLong else { return read.isEmpty ? [] : [.lines(read)] }
            isBroken = true
            return [.lines(read), .unreadable("the service sent more in one line than Sandtrout takes")]
        }
    }
}
