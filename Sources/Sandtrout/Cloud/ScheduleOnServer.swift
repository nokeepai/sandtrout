import Foundation

/// A task on the owner's server, as `schedule.list` gives it: the scheduler's part, and what the
/// service keeps beside it.
struct ServerSchedule: Equatable, Identifiable {
    let task: ScheduledTask
    /// Nil, as `brief` and `project`: not made through the service, so it can only be looked at.
    let kind: SessionKind?
    let brief: String?
    let project: String?
    /// A change says which version it is about, so none is made to something newer.
    let version: String
    /// Whether its agent is signed in on the server. Nil: an older service doesn't say.
    let isSignedIn: Bool?

    var id: String { task.name }
    var when: ScheduleWhen { task.when.map(ScheduleWhen.clock) ?? .every(minutes: task.everyMinutes) }
    var stopAfter: Int { max(1, task.timeoutSeconds / 60) }
    var isOurs: Bool { kind != nil }

    init?(_ json: BrainJSON) {
        guard let data = try? JSONEncoder().encode(json), let task = try? ScheduleClient.decode(ScheduledTask.self, from: data),
              ScheduleCommand.isValidName(task.name), let version = json["version"]?.text else { return nil }
        self.task = task
        self.version = version
        kind = json["kind"]?.text.flatMap(SessionKind.init(rawValue:))
        brief = json["brief"]?.text
        project = json["project"]?.text
        isSignedIn = json["signed_in"]?.flag
    }

    /// Nil: the answer isn't one of these lists.
    static func list(_ json: BrainJSON) -> (tasks: [ServerSchedule], workerIsOnline: Bool)? {
        guard let all = json["schedules"]?.list else { return nil }
        return (all.prefix(500).compactMap(ServerSchedule.init), json["worker_online"]?.flag ?? true)
    }
}

/// What a row says.
extension ServerSchedule {
    enum Tone { case good, busy, bad, needsYou, quiet }

    /// "Check checkout" for check-checkout.
    var title: String {
        let words = task.name.split(whereSeparator: { "-_".contains($0) }).joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    var needsSignIn: Bool { isSignedIn == false && (task.enabled || task.isBusy) }

    var tone: Tone {
        if task.isBusy { return .busy }
        if needsSignIn || task.pausedByFailures == true { return .needsYou }
        guard task.enabled, let run = task.lastRun else { return .quiet }
        return run.state == .succeeded ? .good : run.state == .interrupted ? .needsYou : .bad
    }

    /// "Last run worked · next tomorrow 09:00"
    func statusText(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if task.queued { return "Starts in a moment" }
        if let run = task.lastRun, run.state == .running { return "Running for \(elapsed(since: run.startedAt, now: now))" }
        if needsSignIn, let kind { return "Needs you: \(kind.displayName) isn’t signed in on your server" }
        let last = lastText.map { task.enabled ? $0 : $0.prefix(1).lowercased() + $0.dropFirst() }
        guard task.enabled else {
            if task.pausedByFailures == true { return "Needs you: paused after \(task.failures ?? 3) runs in a row went wrong" }
            return "Paused" + (last.map { " · " + $0 } ?? "")
        }
        return (last ?? "Hasn’t run yet") + (task.nextAt.map { " · next " + Self.day($0, now: now, calendar: calendar, locale: locale) } ?? "")
    }

    private var lastText: String? {
        switch task.lastRun?.state {
        case .succeeded: return "Last run worked"
        case .failed: return "Last run failed"
        case .timedOut: return "Last run took longer than \(stopAfter) min and was stopped"
        case .interrupted: return "Last run was cut off"
        case .running, nil: return nil
        }
    }

    /// "today 17:00", "tomorrow 09:00", "Friday 09:00", "14 Jan 09:00".
    static func day(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard date > now else { return "in a moment" }
        let format = DateFormatter()
        (format.locale, format.timeZone, format.dateStyle, format.timeStyle) = (locale, calendar.timeZone, .none, .short)
        let time = format.string(from: date)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if days < 2 { return (days == 0 ? "today " : "tomorrow ") + time }
        format.setLocalizedDateFormatFromTemplate(days < 7 ? "EEEE" : "d MMM")
        return format.string(from: date) + " " + time
    }
}

/// A project to run in, by its name. Its folder on the server is found when the task is made.
struct ScheduleProject: Equatable, Hashable, Identifiable, Sendable {
    let name: String
    /// On the server, or on this Mac: `BrainFolder` finds the same project on the server.
    let folder: String

    var id: String { folder }
    /// For a task that needs no project, such as looking at a website.
    static let home = ScheduleProject(name: "No project", folder: "~")

    /// One for each name. A folder already on the server comes before the same project on this Mac,
    /// which would have to be looked up there first.
    static func each(server: [String], mac: [SandtroutProject]) -> [ScheduleProject] {
        var seen = Set<String>()
        let all = server.map { ScheduleProject(name: ($0 as NSString).lastPathComponent, folder: $0) }
            // One without GitHub has no way to the server.
            + mac.filter { $0.github != nil }.map { ScheduleProject(name: $0.name, folder: $0.root) }
        return all.filter { !$0.name.isEmpty && $0.name != "/" && seen.insert($0.name.lowercased()).inserted }
    }
}

/// A new task: what the owner wrote, and what they chose besides.
struct ScheduleRequest: Equatable {
    static let usualLimit = 10

    var words = ""
    /// Choices made by hand win over the words. Nil: nothing chosen.
    var project: ScheduleProject?
    var kind: SessionKind?
    var stopAfter: Int?

    /// What will be made, or the first thing that is missing.
    struct Plan: Equatable {
        let brief: String
        let when: ScheduleWhen
        let kind: SessionKind
        let stopAfter: Int
        let project: ScheduleProject
    }

    struct Reading: Equatable {
        var words: ScheduleWords
        var project: ScheduleProject?
        var kind: SessionKind
        var stopAfter: Int
        /// Nil when a plan can be made.
        var missing: String?

        var plan: Plan? {
            guard missing == nil, let when = words.when, let project else { return nil }
            return Plan(brief: words.brief, when: when, kind: kind, stopAfter: stopAfter, project: project)
        }
    }

    static let mostBrief = 8_000

    /// `here`: the project of the agent the owner looks at.
    func read(projects: [ScheduleProject], here: String? = nil, zone: String = ScheduleClock.zoneHere) -> Reading {
        let read = ScheduleWords(words, projects: projects.map(\.name), zone: zone)
        let named = projects.filter { read.projects.contains($0.name) }
        // Two names in the words: only the owner knows which one the agent works in.
        let guess = named.isEmpty ? projects.first { $0.name == here } ?? (projects.isEmpty ? ScheduleProject.home : projects.count == 1 ? projects.first : nil) : named.count == 1 ? named.first : nil
        var reading = Reading(words: read, project: project ?? guess, kind: kind ?? read.kind ?? .claude, stopAfter: stopAfter ?? read.stopAfter ?? Self.usualLimit)
        reading.missing = Self.missing(in: reading, isTwice: named.count > 1)
        return reading
    }

    private static func missing(in reading: Reading, isTwice: Bool) -> String? {
        if let problem = reading.words.problem { return problem }
        if reading.words.when == nil { return "How often? Add something like “every morning at 9” or “every 2 hours”." }
        if reading.words.brief.filter(\.isLetter).count < 3 { return "What should the maker do? Say it in the same sentence." }
        if reading.words.brief.count > mostBrief { return "That is too long: at most \(mostBrief) characters." }
        if reading.project == nil {
            return isTwice ? "Which of these projects should it work in? Choose one below." : "Which project? Choose one below."
        }
        return nil
    }
}
