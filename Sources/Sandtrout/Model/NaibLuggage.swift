import Foundation

/// What moves with Naib between this Mac and the server: memory, plan and its own notes, in the
/// shape both sides read. The owner's past answers to agents' requests stay on this Mac: on the
/// server nobody but the owner answers.
struct NaibLuggage: Codable, Equatable {
    /// The most the service takes.
    static let longestNotes = 64_000

    var format = "tako.organizer"
    var version = 1
    var memory: NaibMemory
    var plan: NaibPlan
    var notes: String?

    /// Packed without anything that looks like a key or password: that never leaves this Mac.
    static func packed(memory: NaibMemory, plan: NaibPlan, notes: String?) -> (luggage: NaibLuggage, leftOut: Int) {
        var leftOut = 0
        func isClean(_ text: String) -> Bool {
            if SecretScan.reason(text) == nil { return true }
            leftOut += 1
            return false
        }
        func entries(_ list: [NaibMemory.Entry]) -> [NaibMemory.Entry] { list.filter { isClean($0.text) } }
        var packedMemory = memory
        packedMemory.projects = memory.projects.mapValues(entries).filter { !$0.value.isEmpty }
        packedMemory.preferences = entries(memory.preferences)
        packedMemory.lessons = entries(memory.lessons)
        var packedPlan = plan
        if let goal = plan.goal, !isClean(goal) { packedPlan.goal = nil }
        packedPlan.tasks = plan.tasks.map { task in
            var task = task
            if !isClean(task.title) { task.title = "Task \(task.id)" }
            if let brief = task.brief, !isClean(brief) { task.brief = nil }
            if let note = task.note, !isClean(note) { task.note = nil }
            return task
        }
        let kept = withoutKeys(notes ?? "").filter(isClean).joined(separator: "\n")
        return (NaibLuggage(memory: packedMemory, plan: packedPlan, notes: kept.isEmpty ? nil : String(kept.prefix(longestNotes))), leftOut)
    }

    /// The lines of a private key look like nothing in particular one by one.
    private static func withoutKeys(_ text: String) -> [String] {
        var isInKey = false
        return text.components(separatedBy: "\n").filter { line in
            defer { if line.contains("-----END ") { isInKey = false } }
            if line.contains("-----BEGIN "), line.contains("PRIVATE KEY") {
                isInKey = true
                return true
            }
            return !isInKey
        }
    }

    var json: BrainJSON? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(self)).flatMap { try? JSONDecoder().decode(BrainJSON.self, from: $0) }
    }

    init(memory: NaibMemory, plan: NaibPlan, notes: String?) {
        (self.memory, self.plan, self.notes) = (memory, plan, notes)
    }

    /// What the server gave back. Nil when it makes no sense: then nothing is changed here.
    init?(_ json: BrainJSON) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? JSONEncoder().encode(json), let read = try? decoder.decode(NaibLuggage.self, from: data),
              read.format == "tako.organizer", read.version == 1 else { return nil }
        self = read
    }

    /// With this Mac's folders in place of the server's they became. Others stay as they are there.
    func unpacked(folders: [String: String]) -> NaibLuggage {
        let pairs = folders.sorted { ($0.value.count, $0.key) > ($1.value.count, $1.key) }
        func here(_ path: String) -> String {
            for (mac, server) in pairs where path == server || path.hasPrefix(server + "/") { return mac + path.dropFirst(server.count) }
            return path
        }
        var out = self
        out.memory.projects = Dictionary(memory.projects.map { (here($0.key), $0.value) }, uniquingKeysWith: +)
        for index in out.plan.tasks.indices { out.plan.tasks[index].folder = plan.tasks[index].folder.map(here) }
        return out
    }
}

extension NaibMemory {
    /// Adds what came back; what is known here already stays one fact, and of two test commands the newer one counts.
    mutating func take(_ other: NaibMemory) {
        func isOutdated(_ entry: Entry, in project: String) -> Bool {
            guard let topic = entry.topic, Self.singleTopics.contains(topic) else { return false }
            return projects[project]?.contains { $0.topic == topic && $0.at > entry.at } == true
        }
        func newestFirst(_ list: inout [Entry]) { list = list.sorted { $0.at > $1.at } }
        func oldestFirst(_ list: [Entry]) -> [Entry] { list.sorted { $0.at < $1.at } }
        for (project, entries) in other.projects {
            for entry in oldestFirst(entries) where !isOutdated(entry, in: project) {
                remember(entry.text, section: .project, project: project, topic: entry.topic, now: entry.at)
            }
            if var known = projects[project] {
                newestFirst(&known)
                projects[project] = known
            }
        }
        for entry in oldestFirst(other.preferences) { remember(entry.text, section: .preference, project: nil, topic: nil, now: entry.at) }
        for entry in oldestFirst(other.lessons) { remember(entry.text, section: .lesson, project: nil, topic: nil, now: entry.at) }
        newestFirst(&preferences)
        newestFirst(&lessons)
    }
}

private extension PlanTask {
    mutating func catchUp(with theirs: PlanTask) {
        guard status != .done, theirs.status != .todo else { return }
        // Without an agent there nothing moved on, and one that runs on this Mac arrives there as blocked.
        guard theirs.status == .done || theirs.owner != nil && (theirs.status != .blocked || status == .todo) else { return }
        (status, owner, ownerID, ownerWorked) = (theirs.status, theirs.owner ?? owner, theirs.ownerID, theirs.ownerWorked)
        (note, stoppedByError, begunAt) = (theirs.note ?? note, theirs.stoppedByError, theirs.begunAt)
    }
}

extension NaibPlan {
    /// Folders and briefs that stayed on this Mac when the plan moved: the server had no such folder,
    /// or the brief looked like it holds a key. Ids are short words that a later plan uses again, so only
    /// a task that also kept its title gets them: work nobody asked for is worse than a missing folder.
    func filled(from before: NaibPlan?) -> NaibPlan {
        var plan = self
        for index in plan.tasks.indices {
            let task = plan.tasks[index]
            guard let kept = before?.task(task.id),
                  kept.title == task.title || (task.title == "Task \(task.id)" && SecretScan.reason(kept.title) != nil) else { continue }
            plan.tasks[index].folder = task.folder ?? kept.folder
            if let brief = plan.tasks[index].brief, !Self.isInAFileThere(brief) { continue }
            plan.tasks[index].brief = kept.brief ?? plan.tasks[index].brief
        }
        return plan
    }

    /// A brief too long for a message there was put in a file on the server, which nobody here can read.
    private static func isInAFileThere(_ brief: String) -> Bool {
        brief.range(of: "\\ARead /[^\n]*/briefs/[^/\n]*\\.md and do what it says\\.\\z", options: .regularExpression) != nil
    }

    /// What became of the same plan on the server while this copy rested. A task that is done in
    /// either is done. Only how far it got is taken: a folder or brief may never have reached the
    /// server. `known`: ids from when they parted; one that is missing here was taken out.
    mutating func catchUp(with other: NaibPlan, known: Set<String>) {
        for theirs in other.tasks {
            if let index = tasks.firstIndex(where: { $0.id == theirs.id }) {
                tasks[index].catchUp(with: theirs)
            } else if !known.contains(theirs.id), tasks.count < Self.taskCap {
                tasks.append(theirs)
            }
        }
        // A task must not wait for one that was taken out here.
        let ids = Set(tasks.map(\.id))
        for index in tasks.indices { tasks[index].deps.removeAll { !ids.contains($0) } }
    }
}

/// What the service says a move would take over, for the owner to read first.
struct NaibMoveList: Equatable {
    struct Folder: Equatable, Identifiable {
        let path: String
        /// Where it is on the server, and the one there that has its name.
        let here: String?
        let guess: String?
        let facts: Int
        var id: String { path }
    }

    let facts: Int
    let tasks: Int
    let hasNotes: Bool
    /// What stays behind or needs a look, in the service's words.
    let remarks: [String]
    let folders: [Folder]
    /// Projects on the server a folder may be matched with.
    let checkouts: [String]

    init?(_ json: BrainJSON) {
        guard let facts = json["facts"]?.whole, let tasks = json["tasks"]?.whole else { return nil }
        (self.facts, self.tasks, hasNotes) = (facts, tasks, json["has_notes"]?.flag ?? false)
        remarks = (json["notes"]?.list ?? []).prefix(200).compactMap(\.text).map(BrainWords.clean)
        folders = (json["folders"]?.list ?? []).prefix(200).compactMap { item in
            item["path"]?.text.map { Folder(path: $0, here: item["here"]?.text, guess: item["guess"]?.text, facts: item["facts"]?.whole ?? 0) }
        }
        checkouts = (json["checkouts"]?.list ?? []).prefix(200).compactMap(\.text)
    }
}
