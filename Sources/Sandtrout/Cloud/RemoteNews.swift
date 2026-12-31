import Foundation

/// A server agent Sandtrout can't hear: its hooks and the poll come over the link, and that is down.
/// What the card said last may long be over, so it says "unknown" instead of a clock that runs on.
struct Silence: Equatable, Sendable {
    /// When the agent or its server was last heard; nil when never.
    var lastHeard: Date?
    /// Why, in words: `LinkProblem`.
    var reason: String

    /// A link that drops and comes back within this isn't worth a word.
    static let grace: TimeInterval = 90

    /// "last heard 12 min ago".
    func age(now: Date = Date()) -> String {
        lastHeard.map { "last heard " + Self.ago($0, now: now) } ?? "not heard yet"
    }

    /// "12 min ago".
    static func ago(_ date: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        if minutes < 48 * 60 { return "\(minutes / 60) h ago" }
        return "\(minutes / 1440) days ago"
    }

    func sentence(now: Date = Date()) -> String { "\(age(now: now)) · \(reason)" }

    /// Only for states that claim something goes on right now. A question stays a question, and a
    /// turn that was reported over is over.
    static func of(state: AgentState, linked: Bool, problem: String?, lastHook: Date, lastPoll: Date?, startedAt: Date, now: Date) -> Silence? {
        guard !linked, state == .working || state == .starting else { return nil }
        let heard = [lastHook == .distantPast ? nil : lastHook, lastPoll].compactMap { $0 }.max()
        guard now.timeIntervalSince(heard ?? startedAt) >= grace else { return nil }
        return Silence(lastHeard: heard, reason: problem ?? "no link to your server yet")
    }
}
