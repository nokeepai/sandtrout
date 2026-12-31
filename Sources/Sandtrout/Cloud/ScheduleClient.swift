import Foundation

/// One scheduled task, as `tako-schedule` on the automation host reports it.
struct ScheduledTask: Decodable, Equatable, Identifiable {
    struct Run: Decodable, Equatable {
        struct Goal: Decodable, Equatable {
            let phase: String
            let attempt: Int
            let limit: Int
        }

        enum State: String, Decodable {
            case running, succeeded, failed, interrupted
            case timedOut = "timed_out"
        }

        let id: Int
        let startedAt: Date
        let finishedAt: Date?
        let state: State
        let exitCode: Int?
        var goal: Goal? = nil

        /// A late status update can never override an interruption or a failed run.
        var goalPhase: String? {
            guard let goal, (1...5).contains(goal.limit), (0...goal.limit).contains(goal.attempt) else { return nil }
            switch (state, goal.phase) {
            case (.running, "planning"), (.succeeded, "blocked"): return goal.phase
            case (.running, "measuring"): return goal.attempt == 0 ? goal.phase : nil
            case (.running, "editing"), (.running, "comparing"), (.running, "confirming"),
                 (.succeeded, "review"), (.succeeded, "unchanged"):
                return goal.attempt > 0 ? goal.phase : nil
            default: return nil
            }
        }
    }

    let name: String
    let cwd: String
    let everyMinutes: Int
    let timeoutSeconds: Int
    let enabled: Bool
    let queued: Bool
    let nextAt: Date?
    let lastRun: Run?
    let mode: String?
    var controlId: String? = nil
    var attempts: Int? = nil
    var questionRun: Int? = nil
    /// Absent on workers without per-run acknowledgements.
    var seen: Bool? = nil
    var mobile: Bool? = nil
    /// A time of day. `everyMinutes` stands beside it for clients that know nothing else.
    var when: ScheduleClock? = nil
    /// Runs in a row that failed; after some the scheduler pauses the task itself.
    var failures: Int? = nil
    var pausedByFailures: Bool? = nil

    var isAutomation: Bool { modeName != "Command" }
    var modeName: String {
        switch mode {
        case "goal": return "Goal"
        case "agent": return "Maker"
        case "climb": return "Climb"
        default: return "Command"
        }
    }

    var id: String { name }
    /// The host refuses a second start until this one is over.
    var isBusy: Bool { queued || lastRun?.state == .running || questionRun != nil }
}

/// The newest run's output. `run` is nil when the task never ran.
struct ScheduleLog: Decodable, Equatable {
    let name: String
    let run: ScheduledTask.Run?
    let log: String
}

/// What `tako-schedule put` reads on standard input. New tasks are always saved off, so nothing
/// runs on a timer before someone has tried it.
struct ScheduleDefinition: Encodable, Equatable {
    struct Automation: Encodable, Equatable {
        struct Goal: Encodable, Equatable {
            let attempts: Int
            var mobile: String? = nil
        }
        let brief: String
        var goal: Goal? = nil
    }

    let name: String
    let everyMinutes: Int
    let cwd: String
    let argv: [String]
    let timeoutSeconds: Int
    let stdin: String
    let enabled = false
    var automation: Automation? = nil

    private enum CodingKeys: String, CodingKey {
        case name, cwd, argv, stdin, enabled, automation
        case everyMinutes = "every_minutes"
        case timeoutSeconds = "timeout_seconds"
    }
}

/// Only timing and the attempt count can be adjusted here. Instructions have their own
/// revision in the conversation. No command or arguments come back to the Mac.
struct ScheduleUpdate: Encodable, Equatable {
    enum Action: String, Encodable { case schedule, enable, disable, run, stop, cancel, seen, unseen }
    let action: Action
    let controlId: String
    var everyMinutes: Int?
    var timeoutSeconds: Int?
    var attempts: Int?
    /// Only for a task that has a time of day: that time again, or null to take it away.
    var when: ScheduleClock??

    private enum CodingKeys: String, CodingKey {
        case action, attempts, when
        case controlId = "control_id"
        case everyMinutes = "every_minutes"
        case timeoutSeconds = "timeout_seconds"
    }
}

enum ScheduleCommand: Equatable {
    case list, put, projects, setup, copy
    case run(String), enable(String), disable(String), logs(String)
    case thread(String, Int?), direct(String), manage(String)

    /// ssh hands this line to the account's login shell on the host, so the only thing that
    /// varies in it is a name checked to hold nothing a shell reads. Everything a person types
    /// freely travels as JSON on standard input.
    func remoteLine() throws -> String {
        let program = "/usr/local/bin/tako-schedule"
        switch self {
        case .list: return "\(program) list"
        case .projects: return "\(program) projects"
        case .setup: return "\(program) setup"
        case .copy: return "\(program) copy"
        case .put: return "\(program) create"
        case .run(let name): return "\(program) run \(try Self.checked(name))"
        case .enable(let name): return "\(program) enable \(try Self.checked(name))"
        case .disable(let name): return "\(program) disable \(try Self.checked(name))"
        case .logs(let name): return "\(program) logs \(try Self.checked(name))"
        case .thread(let name, let run):
            return "\(program) thread \(try Self.checked(name))" + (run.map { " \($0)" } ?? "")
        case .direct(let name): return "\(program) direct \(try Self.checked(name))"
        case .manage(let name): return "\(program) manage \(try Self.checked(name))"
        }
    }

    var changesHost: Bool {
        switch self {
        case .list, .logs, .thread, .projects, .setup: return false
        case .put, .copy, .run, .enable, .disable, .direct, .manage: return true
        }
    }

    /// Longer than the host's own limit for a clone, so its answer still arrives.
    var timeout: TimeInterval { self == .copy ? 600 : 30 }

    /// The host's own rule: a lowercase letter, then up to 47 of a-z, 0-9, _ and -. Compared as
    /// bytes, so no look-alike letter or line break passes.
    static func isValidName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        let letters = UInt8(ascii: "a")...UInt8(ascii: "z"), digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        guard let first = bytes.first, letters.contains(first), bytes.count <= 48 else { return false }
        return bytes.allSatisfy {
            letters.contains($0) || digits.contains($0) || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
        }
    }

    private static func checked(_ name: String) throws -> String {
        guard isValidName(name) else { throw ScheduleError.badName }
        return name
    }
}

enum ScheduleError: Error, Equatable, CustomStringConvertible {
    case badName
    case unreachable(String)
    case timedOut(mayHaveChanged: Bool)
    case refused(String)
    case unexpectedReply
    /// The scheduler on the server is older than this app. Says what updating it would allow.
    case outdated(String)

    var description: String {
        switch self {
        case .badName:
            return "Use a lowercase name that starts with a letter: a-z, 0-9, - and _, up to 48 characters."
        case .unreachable(let detail):
            return "Couldn’t connect to \(ScheduleClient.host). Check the dedicated VM profile or SSH alias, the saved host key and your SSH key."
                + (detail.isEmpty ? "" : " \(detail)")
        case .timedOut(let mayHaveChanged):
            return "\(ScheduleClient.host) didn’t answer in time."
                + (mayHaveChanged ? " The change may still have gone through. Refresh before trying again." : "")
        case .refused(let reason): return reason
        case .outdated(let purpose): return "Update the scheduler on your server to \(purpose)."
        case .unexpectedReply:
            return "\(ScheduleClient.host) sent a reply Sandtrout can’t read. Its tako-schedule may be a different version."
        }
    }
}

/// Talks to `tako-schedule` on the automation host, one short SSH command at a time.
struct ScheduleClient: Sendable {
    /// Sends a command, with its standard input, and returns what the host printed.
    var send: @Sendable (ScheduleCommand, Data?) async throws -> Data

    /// The private relay profile and the manual SSH setup use the same alias.
    static let host = "tako-automation"
    static let live = ScheduleClient { command, input in
        try await withCheckedThrowingContinuation { continuation in
            // The call blocks until ssh ends, so it stays off Swift's few shared threads.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Swift.Result { try runSSH(command, input: input) })
            }
        }
    }

    struct Overview: Decodable {
        let jobs: [ScheduledTask]
        let workerOnline: Bool?
        var problem: String? {
            workerOnline == false ? "The scheduler is offline. Check the automation VM service and refresh." : nil
        }
    }

    func overview() async throws -> Overview {
        try Self.decode(Overview.self, from: await send(.list, nil))
    }

    struct MobileCheck: Decodable, Equatable {
        let folder: String
        let base: String
        let paths: [String]
        let token: String

        var isValid: Bool {
            [40, 64].contains(base.utf8.count) && base.allSatisfy(\.isHexDigit) &&
                token.utf8.count == 64 && token.allSatisfy(\.isHexDigit) && (1...12).contains(paths.count)
        }
    }

    struct Projects: Decodable {
        let folders: [String]
        let truncated: Bool
        var mobile: MobileCheck? = nil
        var mobileProblem: String? = nil
    }

    func projects() async throws -> Projects {
        try Self.decode(Projects.self, from: await send(.projects, nil))
    }

    /// Projects with their GitHub names, the sign-ins and, for one folder, what it is.
    func setup(folder: String? = nil) async throws -> ScheduleSetup {
        let input = try JSONEncoder().encode(folder.map { ["cwd": $0] } ?? [:])
        return try Self.decode(ScheduleSetup.self, from: await send(.setup, input))
    }

    /// Clones a GitHub project into a new folder and returns its path. The host never writes into
    /// a folder that is already there.
    func copy(_ source: SandtroutProject.Source) async throws -> String {
        struct Reply: Decodable { let path: String }
        return try Self.decode(Reply.self, from: await send(.copy, try JSONEncoder().encode(source))).path
    }

    func list() async throws -> [ScheduledTask] {
        let reply = try await overview()
        if let problem = reply.problem { throw ScheduleError.refused(problem) }
        return reply.jobs
    }

    func manage(_ name: String, _ update: ScheduleUpdate) async throws -> ScheduledTask {
        let input = try JSONEncoder().encode(update)
        return try Self.decode(ScheduledTask.self, from: await send(.manage(name), input))
    }

    /// Run, enable or disable. Returns the task as it is afterwards.
    func change(_ command: ScheduleCommand) async throws -> ScheduledTask {
        try Self.decode(ScheduledTask.self, from: await send(command, nil))
    }

    func create(_ definition: ScheduleDefinition) async throws -> ScheduledTask {
        try Self.decode(ScheduledTask.self, from: await send(.put, try JSONEncoder().encode(definition)))
    }

    func log(of name: String) async throws -> ScheduleLog {
        try Self.decode(ScheduleLog.self, from: await send(.logs(name), nil))
    }

    static func decode<Reply: Decodable>(_ type: Reply.Type, from data: Data) throws -> Reply {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        do { return try decoder.decode(type, from: data) } catch { throw ScheduleError.unexpectedReply }
    }

    /// Options on the command line win over ~/.ssh/config. Nothing is asked, an unknown or changed
    /// host key is refused, and the host gets no way back into this Mac.
    static func arguments(for command: ScheduleCommand,
                          workspace: String? = DedicatedHost.configured()?.host) throws -> [String] {
        let options = [
            "BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no",
            "ClearAllForwardings=yes", "ForwardAgent=no", "ForwardX11=no", "Tunnel=no",
            "ControlMaster=no", "ControlPath=none", "PermitLocalCommand=no", "RemoteCommand=none",
            "ConnectTimeout=10", "ServerAliveInterval=5", "ServerAliveCountMax=3",
        ]
        // Never fall back to an unrelated alias if a paired profile disappears.
        let config = workspace == DedicatedHost.workspace ? ["-F", DedicatedHost.profile] : []
        return config + ["-T"] + options.flatMap { ["-o", $0] } + [host, try command.remoteLine()]
    }

    /// The start of a line for the user's own terminal. It reaches the VM by the same profile.
    static func terminalSSH(workspace: String? = DedicatedHost.configured()?.host) -> String {
        workspace == DedicatedHost.workspace ? "ssh -F ~/.ssh/tako-vm/config" : "ssh"
    }

    /// What the host printed, or why there is nothing to use.
    static func output(of result: ChildProcess.Result, for command: ScheduleCommand) throws -> Data {
        if result.timedOut { throw ScheduleError.timedOut(mayHaveChanged: command.changesHost) }
        if result.succeeded { return result.output }
        let lines = String(decoding: result.errors, as: UTF8.self)
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        struct Reply: Decodable { let error: String }
        // ssh may print a warning or a banner above the host's own error.
        for line in lines.reversed() {
            if let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.utf8)) { throw ScheduleError.refused(reply.error) }
        }
        // How Python's argparse turns away a command this scheduler doesn't have yet.
        if result.exitCode == 2, lines.contains(where: { $0.contains("invalid choice:") }) {
            throw ScheduleError.outdated(command == .copy ? "copy projects from Sandtrout" : "use this from Sandtrout")
        }
        let detail = lines.last { !$0.isEmpty } ?? ""
        // 255 is ssh's own failure; any other code comes from the host.
        if result.exitCode == 255 { throw ScheduleError.unreachable(detail) }
        throw detail.isEmpty ? ScheduleError.unexpectedReply : ScheduleError.refused(detail)
    }

    private static func runSSH(_ command: ScheduleCommand, input: Data?) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try arguments(for: command)
        // A thread includes the selected report, brief and recent messages, JSON escaped.
        let result = try ChildProcess.run(process, input: input, capturesErrors: true, timeout: command.timeout, limit: 2_097_152)
        return try output(of: result, for: command)
    }
}
