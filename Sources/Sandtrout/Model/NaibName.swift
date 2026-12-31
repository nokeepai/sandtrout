import Foundation

/// What the user's organizer answers to. Agents that run through the update still write to its former
/// name, so both lead to it and nobody else may have either. Who the organizer is, is never decided by
/// a name: only by `TerminalSession.isNaib`, which an agent can't set.
enum NaibName {
    static let label = "naib"
    static let former = "sumi"  // rebrand:keep: running agents and saved lists have this name
    static let all: Set<String> = [label, former]

    static func isMeant(by name: String) -> Bool { all.contains(normalizeLabel(name.trimmingCharacters(in: .whitespaces))) }
}

extension SessionStore {
    /// `wanted`, or another label when it is the organizer's and `spec` isn't it. The organizer always
    /// has its own.
    func allowedLabel(_ wanted: String, for spec: LaunchSpec) -> String {
        if spec.naib == true { return NaibName.label }
        guard NaibName.isMeant(by: wanted) else { return wanted }
        return SessionLabelReservations.available(normalizeLabel(wanted), taken: labelsInUse(excluding: spec.id).union(launchLabels.occupied(excluding: spec.id)))
    }
}
