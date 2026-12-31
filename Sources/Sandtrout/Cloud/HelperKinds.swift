import Foundation

/// How many helpers of each kind a start asks for, by the kind's name as start_agent takes it.
struct HelperKinds: Codable, Equatable, Sendable {
    var counts: [String: Int]

    init(_ counts: [String: Int]) { self.counts = counts }
    init(_ kind: SessionKind, _ count: Int) { counts = [kind.rawValue: count] }

    var total: Int { counts.values.reduce(0, +) }

    /// "1 Claude Code, 2 Codex".
    var words: String {
        counts.sorted { $0.key < $1.key }.map { "\($0.value) \(SessionKind(rawValue: $0.key)?.displayName ?? $0.key)" }.joined(separator: ", ")
    }

    /// What a request says, checked: `kind` is the helper it starts now.
    static func read(_ request: ControlRequest, kind: SessionKind) -> Result<HelperKinds?, DelegationError> {
        guard let counts = request.kinds else { return .success(nil) }
        guard counts.allSatisfy({ SessionKind(rawValue: $0.key)?.isAgent == true && (1...SwarmTerms.mostHelpers).contains($0.value) }) else {
            return .failure(DelegationError("kinds takes claude, codex and agy, each with how many helpers, at least 1"))
        }
        guard counts[kind.rawValue] != nil else { return .failure(DelegationError("kinds must also name \(kind.rawValue), which this call starts")) }
        let kinds = HelperKinds(counts)
        guard request.helpers.map({ $0 == kinds.total }) ?? true else {
            return .failure(DelegationError("helpers is \(request.helpers ?? 0), but kinds add up to \(kinds.total). Leave out helpers"))
        }
        return .success(kinds)
    }
}
