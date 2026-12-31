import Foundation

/// What an agent changed in its folder on the server (`agent.changes`).
struct BrainChanges: Equatable, Sendable {
    struct File: Equatable, Identifiable, Sendable {
        /// From the repository's top folder, as git has it: it goes back to the service unchanged.
        let path: String
        /// Nil for a new file, whose lines git doesn't count.
        let added: Int?
        let removed: Int?
        let isNew: Bool
        var id: String { path }

        init?(_ json: BrainJSON) {
            guard let path = json["path"]?.text, !path.isEmpty, path.utf8.count <= 4_000 else { return nil }
            (self.path, added, removed) = (path, json["added"]?.whole, json["removed"]?.whole)
            isNew = json["is_new"]?.flag ?? false
        }
    }

    let folder: String
    let branch: String?
    let head: String
    let commits: [String]
    let hasMoreCommits: Bool
    /// The first 100; `fileCount` counts all.
    let files: [File]
    let fileCount: Int
    let added: Int
    let removed: Int
    let uncommitted: Int?
    let unpushed: Int?
    let patch: String?

    init?(_ json: BrainJSON?) {
        guard let json, let folder = json["folder"]?.text, let files = json["files"]?.list else { return nil }
        self.folder = folder
        branch = json.short("branch", 300)
        head = json.short("head", 60) ?? ""
        commits = (json["commits"]?.list ?? []).prefix(100).compactMap(\.text)
        hasMoreCommits = json["more_commits"]?.flag ?? false
        self.files = files.compactMap(File.init)
        fileCount = json["file_count"]?.whole ?? self.files.count
        (added, removed) = (json["added"]?.whole ?? 0, json["removed"]?.whole ?? 0)
        (uncommitted, unpushed) = (json["uncommitted"]?.whole, json["unpushed"]?.whole)
        patch = json["patch"]?.text
    }
}

/// Whose files are read next. An agent is read once when it is first seen, when its turn ends, and
/// when the numbers of all, which cost one question, say that something changed. Until a reading
/// succeeds it stays unread, and equal numbers don't make an old one current. No I/O.
struct BrainWorkPlan: Equatable {
    struct Due: Equatable {
        let agent: String
        let turnEnded: Bool
    }

    /// How often git may fail on one agent before its next change is waited for.
    static let mostRefusals = 3

    private var atWork: [String: Bool] = [:]
    private var numbers: [String: BrainJSON] = [:]
    private var unread: Set<String> = []
    private var ended: Set<String> = []
    private var refusals: [String: Int] = [:]
    private(set) var due: [String] = []

    /// Worth asking for the numbers: somebody works, or a reading is still owed.
    var wantsNumbers: Bool { atWork.values.contains(true) || unread.contains(where: mayTry) }

    mutating func follow(_ agents: [BrainAgent]) {
        let known = Set(agents.map(\.id))
        for gone in atWork.keys where !known.contains(gone) { forget(gone) }
        for agent in agents {
            let before = atWork[agent.id]
            // Nobody knows whether that turn is over: it is asked about once somebody does.
            let works = agent.state == .unknown ? before ?? false : agent.isInTurn
            atWork[agent.id] = works
            if before == nil, agent.isOpen { owe(agent.id) }
            if before == true, !works {
                ended.insert(agent.id)
                owe(agent.id)
            }
        }
    }

    /// Takes the numbers of all, and gives back whose last reading is still current.
    mutating func compare(_ work: [String: BrainJSON]) -> [String] {
        for (agent, now) in work where atWork[agent] != nil && now != .null {  // null: git gave no answer, which says nothing
            // The first ones have nothing to be compared with: the files may have changed since they were read.
            if numbers.updateValue(now, forKey: agent) != now { owe(agent) }
        }
        unread.filter(mayTry).forEach { ask($0) }
        return work.keys.filter { atWork[$0] != nil && work[$0] != .null && !unread.contains($0) }.sorted()
    }

    mutating func next() -> Due? {
        guard !due.isEmpty else { return nil }
        let agent = due.removeFirst()
        return Due(agent: agent, turnEnded: ended.remove(agent) != nil)
    }

    mutating func wasRead(_ agent: String) {
        refusals[agent] = nil
        // Asked for again meanwhile: that reading is still to come.
        if !due.contains(agent) { unread.remove(agent) }
    }

    /// The connection ended before the answer.
    mutating func again(_ missed: Due) {
        guard keep(missed) else { return }
        ask(missed.agent)
    }

    /// Git took too long. It is tried again with the next numbers, a few times.
    mutating func wasRefused(_ missed: Due) {
        guard keep(missed) else { return }
        refusals[missed.agent, default: 0] += 1
    }

    private mutating func keep(_ missed: Due) -> Bool {
        guard atWork[missed.agent] != nil else { return false }
        if missed.turnEnded { ended.insert(missed.agent) }
        unread.insert(missed.agent)
        return true
    }

    private func mayTry(_ agent: String) -> Bool { refusals[agent, default: 0] < Self.mostRefusals }

    /// Something new happened, so what is known of its files is old.
    private mutating func owe(_ agent: String) {
        unread.insert(agent)
        refusals[agent] = nil
        ask(agent)
    }

    private mutating func ask(_ agent: String) { if !due.contains(agent) { due.append(agent) } }

    private mutating func forget(_ agent: String) {
        (atWork[agent], numbers[agent], refusals[agent]) = (nil, nil, nil)
        unread.remove(agent)
        ended.remove(agent)
        due.removeAll { $0 == agent }
    }
}
