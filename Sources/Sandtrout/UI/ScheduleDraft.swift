import Foundation

/// The New Task form's fields, and what is still wrong with them.
struct ScheduleDraft: Equatable {
    struct Problem: Error, Equatable { let message: String }

    var name = ""
    var cwd = ""
    var program = ""
    var argumentLines = ""
    var stdin = ""
    var everyMinutes = "1440"
    var timeoutMinutes = "15"
    var mode = "command"
    var brief = ""
    var attempts = "3"
    var prepared: ScheduleClient.MobileCheck? = nil
    var measureMobile = false
    /// Chosen by its name in Sandtrout. `cwd` stays empty until the VM has a copy of it.
    var project: SandtroutProject? = nil

    /// What the form calls the choice. A path shows only under Advanced.
    var projectName: String? {
        if let project { return project.name }
        let name = (cwd as NSString).lastPathComponent
        return cwd.isEmpty ? nil : name == "." ? "Home folder" : name
    }

    mutating func choose(_ project: SandtroutProject, path: String?, check: ScheduleClient.MobileCheck?) {
        choose(path ?? "", check: check)
        self.project = project
    }

    /// Typed under Advanced, so it no longer stands for the project picked before.
    mutating func typeFolder(_ folder: String) {
        cwd = folder
        project = nil
    }

    var availableCheck: ScheduleClient.MobileCheck? {
        guard let prepared, prepared.isValid, prepared.folder == cwd else { return nil }
        return prepared
    }

    mutating func choose(_ folder: String, check: ScheduleClient.MobileCheck?) {
        cwd = folder
        project = nil
        prepared = check
        measureMobile = false
    }

    private static let maxBytes = 65_536
    static let goalAttempts = 1...5

    /// One planner and one final reviewer, with an editor and reviewer per attempt.
    /// A model turn can use multiple requests. It is not a billing unit.
    static func maxGoalTurns(_ attempts: String) -> Int? {
        guard let n = Int(attempts), goalAttempts.contains(n) else { return nil }
        return 2 * n + 2
    }

    /// A goal plans, tries, compares and rechecks in one run, so it starts with a longer limit.
    static func suggestedTimeout(for mode: String) -> String { mode == "goal" ? "60" : "15" }

    /// Moves to the new kind's suggested limit unless someone typed their own.
    mutating func suggestTimeout(replacing old: String) {
        guard timeoutMinutes == Self.suggestedTimeout(for: old) else { return }
        timeoutMinutes = Self.suggestedTimeout(for: mode)
    }

    func definition(existing: [String] = []) throws -> ScheduleDefinition {
        guard ScheduleCommand.isValidName(name) else { throw Problem(message: ScheduleError.badName.description) }
        // Saving under a used name would replace that task and its command.
        guard !existing.contains(name) else { throw Problem(message: "There is already a task named \(name).") }
        let folder = cwd.trimmingCharacters(in: .whitespaces)
        guard !folder.isEmpty else {
            throw Problem(message: project.map { "\($0.name) isn’t on the VM yet. Copy it there first." } ?? "Choose a project first.")
        }
        guard !folder.hasPrefix("/"), !folder.hasPrefix("~"),
              !folder.split(separator: "/").contains("..") else {
            throw Problem(message: "Give the folder relative to your home on the host, like work/repo.")
        }
        let definition = ScheduleDefinition(
            name: name, everyMinutes: try Self.minutes(everyMinutes, upTo: 525_600, field: "Repeat"),
            cwd: folder, argv: mode == "command" ? try arguments() : [],
            timeoutSeconds: try Self.minutes(timeoutMinutes, upTo: 1_440, field: "The time limit") * 60,
            stdin: mode == "command" ? stdin : "", automation: try automation())
        guard try JSONEncoder().encode(definition).count <= Self.maxBytes else {
            throw Problem(message: "The command and input are too long. Together they can be up to 64 KB.")
        }
        return definition
    }

    private func automation() throws -> ScheduleDefinition.Automation? {
        guard mode != "command" else { return nil }
        guard !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, brief.utf8.count <= 8192 else {
            throw Problem(message: "Enter a \(mode == "goal" ? "goal" : "brief") of up to 8 KB.")
        }
        if mode == "agent" { return .init(brief: brief) }
        if mode == "goal" {
            guard let number = Int(attempts), Self.goalAttempts.contains(number) else {
                throw Problem(message: "Choose 1–5 attempts.")
            }
            if measureMobile && availableCheck == nil {
                throw Problem(message: "Choose the prepared mobile project from the folder list again.")
            }
            return .init(brief: brief, goal: .init(attempts: number, mobile: measureMobile ? availableCheck?.token : nil))
        }
        throw Problem(message: "Choose a task type.")
    }

    private func arguments() throws -> [String] {
        let path = program.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { throw Problem(message: "Enter the program to run.") }
        guard !path.contains(where: \.isNewline), path.contains("/") || !path.contains(where: \.isWhitespace) else {
            throw Problem(message: "Enter just the program name here. Put each argument on its own line below.")
        }
        var lines = argumentLines.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw Problem(message: "Remove blank lines between arguments.")
        }
        guard !path.contains("\0"), !argumentLines.contains("\0") else {
            throw Problem(message: "The command contains a character that can’t be sent.")
        }
        return [path] + lines
    }

    static func minutes(_ text: String, upTo most: Int, field: String) throws -> Int {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), (1...most).contains(value) else {
            throw Problem(message: "\(field) must be a whole number of minutes from 1 to \(most).")
        }
        return value
    }
}

/// Preserve sub-minute limits set through the CLI instead of silently rounding them.
struct ScheduleTiming: Equatable {
    var everyMinutes: String
    var timeout: String
    var attempts: String?
    let usesSeconds: Bool

    init(_ task: ScheduledTask) {
        usesSeconds = task.timeoutSeconds % 60 != 0
        everyMinutes = String(task.everyMinutes)
        timeout = String(usesSeconds ? task.timeoutSeconds : task.timeoutSeconds / 60)
        attempts = task.attempts.map(String.init)
    }

    func update(for task: ScheduledTask) throws -> ScheduleUpdate {
        guard let key = task.controlId, !task.isBusy else {
            throw ScheduleDraft.Problem(message: "Refresh and wait for this task to finish before editing.")
        }
        var change = ScheduleUpdate(action: .schedule, controlId: key)
        change.everyMinutes = try ScheduleDraft.minutes(everyMinutes, upTo: 525_600, field: "Repeat")
        if let when = task.when { change.when = .some(change.everyMinutes == task.everyMinutes ? when : nil) }
        if usesSeconds {
            guard let seconds = Int(timeout), (1...86_400).contains(seconds) else {
                throw ScheduleDraft.Problem(message: "Enter a time limit from 1 to 86,400 seconds.")
            }
            change.timeoutSeconds = seconds
        } else {
            change.timeoutSeconds = try ScheduleDraft.minutes(timeout, upTo: 1_440, field: "The time limit") * 60
        }
        if task.mode == "goal" {
            guard let attempts, let n = Int(attempts), ScheduleDraft.goalAttempts.contains(n) else {
                throw ScheduleDraft.Problem(message: "Choose 1–5 attempts.")
            }
            change.attempts = n
        }
        return change
    }
}

/// What a row of the task list says.
extension ScheduledTask {
    var needsAttention: Bool { hasAttentionResult && seen != true }
    /// An agent's run is stopped in its conversation, where its instructions are.
    var canStop: Bool { !isAutomation && lastRun?.state == .running && controlId?.isEmpty == false }
    var canMarkSeen: Bool { hasAttentionResult && seen != nil && controlId?.isEmpty == false }

    private var hasAttentionResult: Bool {
        if lastRun?.goalPhase == "review" || lastRun?.goalPhase == "blocked" { return true }
        switch lastRun?.state {
        case .failed, .timedOut, .interrupted: return true
        default: return false
        }
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || name.localizedCaseInsensitiveContains(term) || cwd.localizedCaseInsensitiveContains(term)
    }

    var intervalText: String { (when.map(ScheduleWhen.clock) ?? .every(minutes: everyMinutes)).text() }

    func nextText(now: Date) -> String {
        if queued { return "Queued" }
        guard let nextAt else { return "Off" }
        return nextAt <= now ? "Due now" : "In \(elapsed(since: now, now: nextAt))"
    }
}

extension ScheduledTask.Run {
    var stateText: String {
        if let goal {
            switch goalPhase {
            case "planning": return "Planning"
            case "measuring": return "Measuring pages"
            case "editing": return "Trying \(goal.attempt) of \(goal.limit)"
            case "comparing": return "Checking \(goal.attempt) of \(goal.limit)"
            case "confirming": return "Final check"
            case "blocked": return "Needs evidence"
            case "unchanged": return "No clear gain"
            case "review": return "Patch ready"
            default: break
            }
        }
        switch state {
        case .running: return "Running"
        case .succeeded: return "Succeeded"
        case .failed: return exitCode.map { "Failed (exit \($0))" } ?? "Failed"
        case .timedOut: return "Timed out"
        case .interrupted: return "Interrupted"
        }
    }

    func ageText(now: Date) -> String {
        finishedAt.map { "\(elapsed(since: $0, now: now)) ago" } ?? "for \(elapsed(since: startedAt, now: now))"
    }
}
