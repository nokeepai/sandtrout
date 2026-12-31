import Foundation

/// What one output wait looks for, and the output it has already seen. Used only on `queue`, so
/// splitting and matching never hold up the main thread and one wait's looks stay in order.
final class OutputWatch: @unchecked Sendable {
    enum Look: Equatable {
        case nothing
        case found(String)
        case tooSlow
    }

    static let queue = DispatchQueue(label: "dev.sandtrout.output-waits", qos: .userInitiated)

    private let regex: NSRegularExpression
    private let first: String
    private lazy var seen = LogTail.lines(first)

    /// `output` is what the terminal shows as the wait begins: none of it counts.
    init(regex: NSRegularExpression, output: String) {
        self.regex = regex
        first = output
    }

    /// Matches the lines printed since the last look. When none of those are left, more printed
    /// than the window holds: every line in it is new.
    func look(at lines: [String], budget: TimeInterval) -> Look {
        let fresh = Array(lines[(LogTail.firstNew(in: lines, after: seen) ?? 0)...])
        guard let hits = try? LogTail.matching(regex, in: fresh, budget: budget) else { return .tooSlow }
        if let hit = hits.first { return .found(hit.trimmingCharacters(in: .whitespaces)) }
        seen = lines
        return .nothing
    }
}
