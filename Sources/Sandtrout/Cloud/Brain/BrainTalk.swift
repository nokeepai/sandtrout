import Foundation

/// One thing said in a group of the service: a post to all of it, or what one of its agents wrote to
/// another. The service keeps one message for each reader; here they are one, with a copy for each.
struct BrainPost: Equatable, Identifiable, Sendable {
    enum Writer: Equatable, Sendable { case owner, agent(String), other(String) }

    struct Copy: Equatable, Sendable {
        let message: String
        let label: String
        let state: BrainMessage.State
    }

    let id: String
    let date: Date
    let writer: Writer
    let text: String
    let isToGroup: Bool
    var copies: [Copy]

    // MARK: - From the service

    /// What `group.history` gave. Nil when it makes no sense.
    static func history(_ json: BrainJSON) -> [BrainPost]? { json["history"]?.list.map { $0.compactMap(BrainPost.init(history:)) } }

    init?(history json: BrainJSON) {
        guard let id = json.recordID else { return nil }
        let label = json["sender"]?.short("label", 100) ?? "unknown"
        switch json["sender"]?["kind"]?.text {
        case "client": writer = .owner
        case "agent": writer = .agent(label)
        default: writer = .other(label)
        }
        self.id = id
        date = json["at"]?.date ?? .distantPast
        text = json.short("text", MessageLimit.characters) ?? ""
        isToGroup = json["to_group"]?.flag ?? false
        copies = (json["targets"]?.list ?? []).prefix(200).compactMap { target in
            guard let message = target["message"]?.text else { return nil }
            return Copy(message: message, label: target.short("label", 100) ?? "unknown", state: target["state"]?.text.flatMap(BrainMessage.State.init(rawValue:)) ?? .unknown)
        }
    }

    /// The same from the messages this window holds, by the service's own rule (history.of_group).
    static func live(in group: BrainGroup, _ state: BrainState) -> [BrainPost] {
        let members = Set(group.members)
        let messages = state.messages.values.filter { message in
            message.group == group.id || (message.senderID.map(members.contains) == true && message.targetID.map(members.contains) == true)
        }
        return Dictionary(grouping: messages) { $0.post ?? $0.id }.compactMap { id, copies in
            let copies = copies.sorted { $0.id < $1.id }
            return copies.first.map { BrainPost($0, id: id, copies: copies) }
        }
    }

    private init(_ first: BrainMessage, id: String, copies: [BrainMessage]) {
        self.id = id
        date = first.createdAt
        // An agent of the old way has no id there.
        writer = first.isFromOwner ? .owner : first.isFromAgent ? .agent(first.sender) : .other(first.sender)
        text = first.words
        isToGroup = first.post != nil
        self.copies = copies.map { Copy(message: $0.id, label: $0.target, state: $0.state) }
    }

    // MARK: - Together

    /// Each once, oldest first. What is held live is newer, but may lack some of a post's copies.
    static func merged(_ history: [BrainPost], _ live: [BrainPost]) -> [BrainPost] {
        var posts = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for var post in live {
            let known = Set(post.copies.map(\.message))
            post.copies += (posts[post.id]?.copies ?? []).filter { !known.contains($0.message) }
            posts[post.id] = post
        }
        return posts.values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    // MARK: - In words

    var writerName: String {
        switch writer {
        case .owner: return "You"
        case .agent(let label): return "@" + BrainWords.clean(label)
        case .other(let label): return BrainWords.clean(label)
        }
    }

    /// To whom, when it wasn't to all.
    var readers: String? { isToGroup ? nil : copies.map { "@" + BrainWords.clean($0.label) }.sorted().joined(separator: ", ") }

    /// What became of it: "2 read · 1 waiting".
    var outcome: String {
        let order: [BrainMessage.State] = [.refused, .uncertain, .unknown, .cancelled, .queued, .sending, .delivered, .read]
        return order.compactMap { state in
            let count = copies.filter { $0.state == state }.count
            guard count > 0 else { return nil }
            return copies.count == 1 ? Self.word(state) : "\(count) \(Self.word(state))"
        }.joined(separator: " · ")
    }

    var didNotArrive: Bool { copies.contains { $0.state == .refused || $0.state == .uncertain } }

    /// The same by name, for whoever wants to know.
    var outcomeByName: String { copies.map { "@\(BrainWords.clean($0.label)): \(Self.word($0.state))" }.sorted().joined(separator: "\n") }

    private static func word(_ state: BrainMessage.State) -> String {
        switch state {
        case .queued: return "waiting"
        case .sending: return "being typed"
        case .delivered: return "delivered"
        case .read: return "read"
        case .cancelled: return "taken back"
        case .refused: return "not sent"
        case .uncertain: return "may not have arrived"
        case .unknown: return "unknown"
        }
    }
}

/// A board as it is shown: all of it once read, and what changed since.
struct BrainBoardContent: Equatable, Sendable {
    /// Newest first.
    var notes: [BrainBoardNote] = []
    var claims: [BrainClaim] = []
    /// Of a reading: the records this window held itself when it came.
    private var heldThen: Set<String> = []

    enum Scope: Equatable, Sendable {
        /// Its own notes, and the files its agents reserved.
        case group(String)
        /// A folder on the server: the notes of its agents in no group, and every reserved file.
        case project(String)

        var board: BrainBoard {
            switch self {
            case .group(let id): return .group(id)
            case .project(let folder): return .project(folder)
            }
        }

        var question: BrainRead {
            switch self {
            case .group(let id): return .groupBoard(id)
            case .project(let folder): return .projectBoard(folder)
            }
        }
    }

    init() {}

    /// What `board.read` gave. Nil when it makes no sense.
    init?(_ json: BrainJSON, while state: BrainState) {
        guard let notes = json["notes"]?.list, let claims = json["claims"]?.list else { return nil }
        self.notes = notes.compactMap(BrainBoardNote.init)
        self.claims = claims.compactMap(BrainClaim.init)
        heldThen = Set(state.notes.keys).union(state.claims.keys)
    }

    /// `whole`: the last reading. This window keeps only so many records of each kind, so some are in the
    /// reading alone. One it held then and no longer holds was removed since.
    init(_ scope: Scope, in state: BrainState, whole: BrainBoardContent?, now: Date) {
        let notes = Self.together(state.notes, whole?.notes, whole).filter { $0.board == scope.board.key }
        // By date first: notes brought over from an older board get new numbers.
        self.notes = notes.sorted { ($0.createdAt, $0.number, $0.id) > ($1.createdAt, $1.number, $1.id) }
        let claims = Self.together(state.claims, whole?.claims, whole).filter { claim in
            guard claim.until.map({ $0 > now }) ?? true else { return false }
            switch scope {
            case .group(let id): return state.groups[id]?.members.contains(claim.agent) == true
            case .project(let folder): return claim.project == folder
            }
        }
        self.claims = claims.sorted { ($0.path, $0.id) < ($1.path, $1.id) }
    }

    private static func together<Record: BrainRecord>(_ held: [String: Record], _ read: [Record]?, _ whole: BrainBoardContent?) -> [Record] {
        held.values + (read ?? []).filter { held[$0.id] == nil && whole?.heldThen.contains($0.id) != true }
    }
}

extension BrainWords {
    /// Why something the owner asked for wasn't done. Nil when it was.
    static func notDone(_ answer: BrainSession.Answer?, _ status: BrainStatus) -> String? {
        switch answer {
        case nil: return unreachable(status)
        case .refused(let why)?: return "Your server said no: " + clean(why)
        case .unknown?: return "Your server didn't say whether it was done. Look before you try again."
        default: return nil
        }
    }

    /// The owner's own notes carry this window's name.
    static func author(_ note: BrainBoardNote) -> String {
        note.authorID == nil && note.author == BrainInstall.window ? "You" : "@" + clean(note.author)
    }

    /// Over what is shown while the connection is down.
    static func heardEarlier(_ status: BrainStatus, lastHeard: Date?, now: Date) -> String {
        unreachable(status) + (ago(lastHeard, now: now).map { " This is what was last heard, \($0)." } ?? "")
    }
}

/// The longest note a board takes, counted as the service counts.
enum BrainNoteLimit {
    static let characters = 1_000

    static func over(_ text: String) -> Int { max(0, text.unicodeScalars.count - characters) }
}
