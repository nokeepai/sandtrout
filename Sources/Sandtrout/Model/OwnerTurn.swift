import Foundation

/// What Naib may be asked to do to another agent.
enum NaibAct: Hashable {
    case interrupt, restart, close, choose, keys, type, mode, trust, signIn

    /// For the question to the user: "restart @api".
    func words(_ label: String) -> String {
        switch self {
        case .interrupt: return "interrupt @\(label)"
        case .restart: return "restart @\(label)"
        case .close: return "close @\(label)"
        case .choose: return "pick that option for @\(label)"
        case .keys: return "press those keys in @\(label)"
        case .type: return "type that into @\(label)"
        case .mode: return "change @\(label)'s permission mode"
        case .trust: return "trust @\(label)'s folder"
        case .signIn: return "sign @\(label) in"
        }
    }
}

/// The user's own prompt that Naib's current turn began with, kept apart from every message that
/// arrives during it.
///
/// A message landing in the user's turn could pose as the user asking, so from then on
/// `user_requested` counts only for what this prompt orders outright ("restart @api and @web"), once
/// each, and only while no message from or about that agent has arrived. The orders are read here,
/// from the user's words, and tied to the agents that had those names then: nothing an agent writes,
/// and no agent taking another's name, can add one.
struct OwnerTurn {
    struct Order: Hashable {
        let act: NaibAct
        let agent: UUID
    }

    struct Joined {
        /// Nil for Sandtrout's own notes, which quote agents.
        let from: String?
        let text: String

        var words: String { from.map { "@\($0)'s message" } ?? "A note from Sandtrout" }
    }

    /// A turn the user stopped by hand may end without a word from the CLI, so orders lapse.
    static let lasts: TimeInterval = 600

    let startedAt: Date
    private(set) var orders: Set<Order>
    private(set) var joined: [Joined] = []

    init(orders: Set<Order>, startedAt: Date = Date()) {
        self.orders = orders
        self.startedAt = startedAt
    }

    mutating func join(_ message: Joined) { joined.append(message) }

    /// The message that names one of `names` or came from it; else the last one to arrive.
    func inTheWay(of names: [String]) -> Joined? { joined.first { Self.concerns($0, names) } ?? joined.last }

    /// Uses the order up: "do it again" in someone's message finds nothing left.
    mutating func take(_ order: Order, names: [String], now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(startedAt) < Self.lasts, !joined.contains(where: { Self.concerns($0, names) }) else { return false }
        return orders.remove(order) != nil
    }

    mutating func used(_ order: Order) { orders.remove(order) }

    static func concerns(_ message: Joined, _ names: [String]) -> Bool {
        let words = Set(message.text.lowercased().split { !$0.isLetter && !$0.isNumber && !"-_.#".contains($0) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
        return names.contains { name in message.from?.lowercased() == name.lowercased() || words.contains(name.lowercased()) }
    }
}

/// An outright order in the user's prompt: "stop @api", "please restart @api and @web". Read
/// strictly, because it is what still counts once others' messages have joined the turn: every word
/// must be known, and a prompt with a condition, a "don't", a quote or pasted text has no orders.
/// What isn't read here is only asked about again.
struct OwnerOrder: Equatable {
    let act: NaibAct
    var names: [String]

    private static let verbs: [String: NaibAct] = [
        "stop": .interrupt, "interrupt": .interrupt, "pause": .interrupt, "halt": .interrupt,
        "restart": .restart, "relaunch": .restart, "close": .close, "kill": .close,
    ]
    private static let openers = Set(["please", "now", "also", "just", "ok", "okay", "hey", "yes", "can", "could", "will", "would", "you"]).union(NaibName.all)
    // rebrand:keep-start: the owner may type the old words or the new ones, and both must count.
    private static let fillers: Set<String> = [
        "please", "now", "again", "both", "the", "agent", "agents", "maker", "makers", "terminal", "terminals", "for", "me", "too", "thanks",
    ]
    // rebrand:keep-end
    /// Any of these may turn the order around, or make it wait for something.
    private static let doubts: Set<String> = [
        "not", "no", "never", "without", "unless", "until", "till", "if", "when", "whenever", "once", "after", "before", "while",
        "except", "but", "wait", "instead", "actually", "maybe", "later", "should", "cancel", "undo", "ignore", "nevermind", "cannot",
        "dont", "say", "says", "said", "ask", "asks", "asked", "told", "tells", "wants", "or",
    ]
    private static let longest = 400

    static func parse(_ prompt: String) -> [OwnerOrder] {
        let text = prompt.lowercased().replacingOccurrences(of: "’", with: "'")
        guard text.count <= longest, !text.contains(where: { "\"“”`<>:".contains($0) }) else { return [] }
        let clauses = clauses(of: text)
        let words = clauses.flatMap { $0 }
        guard !words.contains(where: { doubts.contains($0) || $0.hasSuffix("n't") }) else { return [] }
        // "restart @api?" may be a question; "can you restart @api?" is an order.
        if text.contains("?"), !["can", "could", "will", "would", "please"].contains(words.first ?? "") { return [] }
        return clauses.reduce(into: []) { orders, clause in
            let rest = clause.drop { openers.contains($0) }
            guard let act = rest.first.flatMap({ verbs[$0] }) else { return }
            let names = rest.dropFirst().filter { !fillers.contains($0) }
            if !names.isEmpty { orders.append(OwnerOrder(act: act, names: names)) }
        }
    }

    /// Cut at the end of a sentence, at "then", and at an "and" or a comma that isn't followed by one
    /// more @name: "restart @api and @web, check the logs" orders two restarts and nothing else.
    private static func clauses(of text: String) -> [[String]] {
        var clauses: [[String]] = [[]]
        var isJoined = false
        for word in text.split(whereSeparator: \.isWhitespace) {
            // Labels may hold a dot, so only the end of a word ends a sentence.
            let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?()"))
            if bare == "then" || (isJoined && bare != "and" && !bare.hasPrefix("@") && !bare.hasPrefix("#")) { clauses.append([]) }
            isJoined = bare == "and" || word.hasSuffix(",")
            if !bare.isEmpty, !["then", "and"].contains(bare) { clauses[clauses.count - 1].append(bare) }
            if let end = word.last, ".;!?".contains(end) { clauses.append([]) }
        }
        return clauses.filter { !$0.isEmpty }
    }
}

extension SessionStore {
    /// The user's prompt as Naib's turn starts, or nil for a turn that isn't theirs.
    func ownerTurn(_ prompt: String?) -> OwnerTurn? {
        guard let prompt else { return nil }
        let orders = OwnerOrder.parse(prompt).flatMap { order -> [OwnerTurn.Order] in
            let (found, unknown) = sessions(matching: order.names)
            // A word that names no agent means the sentence says more than was understood.
            guard unknown.isEmpty else { return [] }
            return found.filter { !$0.isNaib }.map { OwnerTurn.Order(act: order.act, agent: $0.id) }
        }
        return OwnerTurn(orders: Set(orders))
    }
}

extension TerminalSession {
    /// Text that isn't the user's reaches Naib: whether it lands in a turn or starts one, the rest
    /// of that turn is no longer the user's alone.
    func othersMessageJoins(from label: String?, _ text: String) {
        turnFromUser = false
        // At rest it starts a turn of its own, in which nothing the user said earlier is an order.
        guard state == .working || state.needsAttention else { return ownerTurn = nil }
        let named = label ?? (text.hasPrefix(agentMessagePrefix)
            ? String(text.dropFirst(agentMessagePrefix.count).prefix { !$0.isWhitespace && $0 != ":" }) : nil)
        ownerTurn?.join(OwnerTurn.Joined(from: named, text: text))
    }
}
