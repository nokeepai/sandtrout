import Foundation

/// An agent of the service that ended or was taken off the list. The service keeps it for a while,
/// with its conversation.
struct ClosedAgent: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let kind: SessionKind
    /// Its project's name, without the way there.
    let project: String?
    /// Nil: the service no longer knows it.
    let firstTask: String?
    let closedAt: Date?
    let reason: String?

    init?(_ json: BrainJSON) {
        guard let agent = BrainAgent(json), let kind = SessionKind(rawValue: agent.kind), kind.isAgent else { return nil }
        (id, label, self.kind) = (agent.id, BrainWords.clean(agent.label), kind)
        project = agent.project.map { BrainWords.clean(($0 as NSString).lastPathComponent) }
        firstTask = json.short("first_task").map(BrainWords.clean).flatMap { $0.isEmpty ? nil : $0 }
        closedAt = json["closed_at"]?.date
        reason = json.short("closed_because", 300).map(BrainWords.clean)
    }

    /// "Closed 2 h ago", "Ended 2 h ago: no quota".
    func ending(now: Date) -> String {
        let when = BrainWords.ago(closedAt, now: now).map { " " + $0 } ?? ""
        switch reason {
        case "closed", nil: return "Closed" + when
        case "ended": return "Ended" + when
        case let why?: return "Ended" + when + ": " + why
        }
    }
}

/// The service's closed agents, as last heard, and what a search among them found.
@MainActor
final class ClosedAgentsModel: ObservableObject {
    /// When to ask again: other words, the connection is back, or an agent came or went.
    struct Listing: Equatable {
        let words: String
        let isLive: Bool
        let listed: Set<String>
    }

    static let shownAtFirst = 15

    @Published var query = ""
    @Published var showsAll = false
    /// Nil until the server answered once.
    @Published private(set) var readAt: Date?
    /// Why there is no news.
    @Published private(set) var problem: String?
    @Published private(set) var isLoading = false
    @Published private(set) var opening: Set<String> = []
    @Published private var recent: [ClosedAgent] = []
    @Published private var recentHasMore = false
    /// Its words go with it, so that a late answer never shows under other words.
    @Published private var search: (words: String, found: [ClosedAgent], hasMore: Bool)?
    /// Goes up with every question, so that one that was overtaken says nothing.
    private var asked = 0

    var words: String { Self.words(query) }
    /// Nil: not known yet.
    var found: [ClosedAgent]? {
        guard !words.isEmpty else { return readAt == nil ? nil : recent }
        return search?.words == words ? search?.found : nil
    }
    var hasMore: Bool { words.isEmpty ? recentHasMore : search?.words == words && search?.hasMore == true }

    static func words(_ query: String) -> String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// `pause` lets the owner finish the word: a search reads whole conversations there.
    func load(_ words: String, pause: Duration = .milliseconds(350), read: (BrainRead) async -> BrainReading, unreachable: () -> String) async {
        if !words.isEmpty {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
        }
        asked += 1
        let mine = asked
        isLoading = true
        let answer = await read(.closedAgents(query: words.isEmpty ? nil : words, project: nil))
        guard mine == asked else { return }
        isLoading = false
        switch answer {
        case .gave(let json): keep(json, for: words)
        case .refused(let why): problem = BrainWords.clean(why)
        case .unreachable: problem = unreachable()
        }
    }

    private func keep(_ json: BrainJSON, for words: String) {
        guard let list = json["agents"]?.list else { return problem = "Your server's answer made no sense. Update its service in Settings › Your server." }
        let agents = list.prefix(200).compactMap(ClosedAgent.init), hasMore = (json["more"]?.whole ?? 0) > 0
        problem = nil
        if words.isEmpty { (recent, recentHasMore, readAt) = (agents, hasMore, Date()) } else { search = (words, agents, hasMore) }
    }

    func open(_ agent: ClosedAgent, in store: SessionStore) async {
        guard opening.insert(agent.id).inserted else { return }
        await store.reopenOnBrain(agent)
        opening.remove(agent.id)
    }

    /// The Mac's own, by the words its row shows.
    nonisolated static func matches(_ spec: LaunchSpec, _ words: String) -> Bool {
        let about = [spec.label, spec.summary, spec.memory?.task, spec.cwd, spec.kind.rawValue].compactMap { $0 }.joined(separator: " ").lowercased()
        return words.lowercased().split(separator: " ").allSatisfy { about.contains($0) }
    }
}

extension SessionStore {
    /// Does it on the server. Nil: it was done; else why not.
    func whyNotOnBrain(_ kind: BrainCommand.Kind) async -> String? {
        guard let brain else { return BrainWords.unreachable(.noServer) }
        switch await brain.ask(kind) {
        case nil: return BrainWords.unreachable(brain.status)
        case .refused(let why)?: return BrainWords.clean(why)
        case .unknown?: return "Your server didn't say whether it was done. Look at the maker before you try again."
        default: return nil
        }
    }

    /// Starts it on its old conversation and shows it. One that is still on the list is only shown.
    func reopenOnBrain(_ agent: ClosedAgent) async {
        if let listed = brainSession(agent.id) { return select(listed) }
        let headline = "@\(agent.label) wasn't reopened."
        if let why = await whyNotOnBrain(.reopen(agent: agent.id)) { return report(UserFacingError(headline: headline, detail: why)) }
        guard let session = await arrival(of: agent.id) else {
            return report(UserFacingError(headline: "@\(agent.label) isn't showing yet.", detail: "Your server reopened it, but this Mac no longer hears from it."))
        }
        select(session)
    }
}
