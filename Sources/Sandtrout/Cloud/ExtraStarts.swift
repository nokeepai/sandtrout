import Foundation

/// The provider includes a number of starts a minute, an hour and a day in its plans and takes money from
/// the account's wallet for each one above it. Sandtrout waits out a full minute, and pays for a start
/// only after the user's own click, with the price on today's spend before the provider is asked. When the provider
/// hasn't said the price, the click is on the most it can be, and the price is counted once known.
struct ExtraStart: Codable, Equatable {
    var id = UUID().uuidString
    /// The box's key. Nothing a box runs on or a project's cap counts: only today's limit.
    var key: String
    var at: Date
    var dollars: Double
}

/// Why nobody can say what a start costs.
enum PriceGap: Equatable, Sendable {
    /// The provider hasn't answered, or only with errors.
    case noAnswer
    /// The provider key can't read the account's limits.
    case unreadable
}

/// Why a start whose price isn't known was not made.
enum StartRefusal: Equatable, Sendable {
    case declined
    /// Nobody could be asked: an agent's start, or Phone Mode.
    case nobody
    /// The question was taken down after a while.
    case unanswered
}

/// What the user is asked before a start that costs extra, or may.
struct ExtraStartOffer: Equatable, Sendable {
    /// The most the provider takes for one start, by its price list.
    static let highestDollars = 0.07

    /// The price, or the most it can be when there is a `gap`.
    var dollars: Double
    /// Which of the provider's numbers is used up.
    var reason: String
    var spent: Double
    var limit: Double
    var gap: PriceGap?

    func title(_ project: String) -> String {
        gap == nil ? "Pay \(CloudSettings.dollars(dollars)) extra to start a cloud box for \(project)?"
            : "Start a cloud box for \(project) without knowing its price?"
    }

    var question: String {
        switch gap {
        case nil: return priced
        case .noAnswer:
            return "the provider hasn't said whether this start costs extra. It can be up to \(CloudSettings.dollars(dollars)). Start anyway?\n\n"
                + "A yes also covers other starts until the provider answers, for 10 minutes at most. What they cost extra comes from your cloud balance "
                + "and counts towards today's cloud limit once the provider says it: \(CloudSettings.dollars(spent)) of \(CloudSettings.dollars(limit)) is used."
        case .unreadable:
            return "Your provider key can't read whether a start costs extra. It can be up to \(CloudSettings.dollars(dollars)) for each start "
                + "above the ones your plan includes. Start anyway?\n\n"
                + "A yes covers today's starts, on every project. The extra comes from your cloud balance, and Sandtrout can't count it towards "
                + "today's cloud limit. A key that can read the account's limits is asked for each price instead."
        }
    }

    private var priced: String {
        "This start takes \(CloudSettings.dollars(dollars)) from your cloud balance, besides what the box costs while it runs, because \(reason). "
            + "It counts towards today's cloud limit: \(CloudSettings.dollars(spent)) of \(CloudSettings.dollars(limit)) is used. "
            + "If you don't pay, nothing starts, and you can try again later."
    }
}

extension BoxAccountLimits {
    /// One of the stretches the provider counts starts over: the last 60 seconds, 60 minutes or 24 hours.
    struct Window: Equatable, Sendable {
        var limit: Int?
        var remaining: Int?
        /// Goes above the limit with the starts that cost extra.
        var used: Int?
        var isFull: Bool { remaining.map { $0 <= 0 } ?? false }
        /// Only when the provider says so.
        var hasRoom: Bool { remaining.map { $0 > 0 } ?? false }
    }

    enum NextStart: Equatable {
        case go
        /// Sandtrout's own starts under way could use up what is left: look again when they are over.
        case lookAgain
        /// Free again within a minute.
        case waitAMinute
        case costs(Double)
    }

    /// `taken`: starts of Sandtrout's that this answer may not have counted yet.
    func nextStart(taken: Int) -> NextStart {
        // No price: the provider would refuse the start, which costs nothing, or doesn't say.
        guard let dollars = nextStartDollars else { return .go }
        if dollars <= 0 {
            guard taken > 0, let least = [minute, hour, day].compactMap(\.remaining).min() else { return .go }
            return least > taken ? .go : .lookAgain
        }
        if taken > 0 { return .lookAgain }
        return minute.isFull && hour.hasRoom && day.hasRoom ? .waitAMinute : .costs(dollars)
    }

    /// Whether a start is surely included, by an answer a few minutes old: the provider named no price, and
    /// every stretch has more left than Sandtrout has started since. What the provider doesn't say is no room.
    func hasClearRoom(taken: Int) -> Bool {
        nextStartDollars.map { $0 <= 0 } == true && [minute, hour, day].allSatisfy { ($0.remaining ?? 0) > taken }
    }

    /// What a start cost that the provider had counted before it gave this answer, with `later` starts of
    /// Sandtrout's after it. The next one's price is at least that much, unless a stretch has ended since.
    func price(later: Int) -> Double {
        if let nextStartDollars, nextStartDollars <= 0 { return 0 }
        let wasIncluded = [minute, hour, day].allSatisfy { window in
            guard let used = window.used, let limit = window.limit else { return false }
            return used - later <= limit
        }
        return wasIncluded ? 0 : nextStartDollars ?? highestStartDollars ?? ExtraStartOffer.highestDollars
    }

    /// The longest full stretch, which takes longest to have room again.
    var usedUp: String {
        for (window, name) in [(day, "a day"), (hour, "an hour"), (minute, "a minute")] where window.isFull {
            return "your cloud plan's \(window.limit.map { "\($0) " } ?? "")included starts \(name) are used up"
        }
        return "your cloud plan's included starts are used up"
    }
}
