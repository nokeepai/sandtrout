import SwiftUI

/// Shared by all rows in one sidebar pass, including the second level of helpers.
@MainActor
struct SidebarHelpers {
    let store: SessionStore
    let actions: SessionActions
    var children: [UUID: [TerminalSession]] = [:]
    var queued: [UUID: [LaunchSpec]] = [:]
    var orphans: [TerminalSession] = []

    init(store: SessionStore, actions: SessionActions) {
        self.store = store
        self.actions = actions
        let present = Set(store.sessions.map(\.id))
        for child in store.sessions where child.spec.isSubagent {
            guard let parent = child.spec.delegatedBy?.session, present.contains(parent) else {
                orphans.append(child)
                continue
            }
            children[parent, default: []].append(child)
        }
        for spec in store.queuedHelpers where !present.contains(spec.id) {
            if let parent = spec.delegatedBy?.session { queued[parent, default: []].append(spec) }
        }
    }

    func phases(under parent: UUID) -> [HelperPhase] {
        (children[parent] ?? []).flatMap { child in
            let pending: [HelperPhase] = queued[child.id]?.isEmpty == false ? [.queued] : []
            return [child.helperPhase] + pending + (children[child.id] ?? []).map(\.helperPhase)
        }
    }
}

struct HelpersLine: View {
    @ObservedObject var session: TerminalSession
    let tree: SidebarHelpers
    @State private var expanded: Bool?

    var body: some View {
        let native = session.helpers
        let children = tree.children[session.id] ?? []
        let queued = tree.queued[session.id] ?? []
        let count = native.count + children.count + queued.count
        if count > 0 {
            let phases = tree.phases(under: session.id)
            let waiting = phases.contains(.waiting)
            let active = !native.isEmpty || !queued.isEmpty || phases.contains(where: \.busy)
            let asleep = phases.contains(.asleep)
            let open = waiting || (expanded ?? ((active || asleep) && count <= 3))
            VStack(alignment: .leading, spacing: Space.xxs) {
                Button { expanded = !open } label: {
                    HStack(spacing: Space.xs) {
                        Text("\(open ? "▾" : "▸") \(count) helper\(count == 1 ? "" : "s")")
                        if waiting { Text("Needs you").foregroundStyle(Palette.attention) }
                        else if active { BrailleSpinner() }
                        else if phases.contains(.failed) { Text("Failed").foregroundStyle(Palette.failed) }
                        else if asleep { Text(HelperPhase.asleep.rawValue) }
                    }
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                }
                .buttonStyle(.plain)
                .padding(.leading, Size.avatar + Space.s)
                .onChange(of: active) { _, _ in expanded = nil }
                if open {
                    ForEach(native) { helper in
                        nativeRow(helper, last: helper.id == native.last?.id && children.isEmpty && queued.isEmpty)
                    }
                    ForEach(children) { child in
                        SubagentRow(session: child, tree: tree, last: child.id == children.last?.id && queued.isEmpty)
                    }
                    ForEach(queued) { spec in queuedRow(spec) }
                }
            }
            .padding(.horizontal, Space.s)
        }
    }

    private func nativeRow(_ helper: Helper, last: Bool) -> some View {
        HStack(spacing: Space.xs) {
            rail(last)
            BrailleSpinner()
            Text(helper.type).lineLimit(1)
            Spacer(minLength: Space.xs)
            HelperElapsed(start: helper.startedAt)
        }
        .foregroundStyle(Tone.muted)
        .font(Typeface.caption)
    }

    private func queuedRow(_ spec: LaunchSpec) -> some View {
        HStack(spacing: Space.xs) {
            rail(spec.id == tree.queued[session.id]?.last?.id)
            AgentAvatar(kind: spec.kind)
            VStack(alignment: .leading) {
                Text(spec.label.isEmpty ? spec.kind.displayName : spec.label).lineLimit(1)
                Text(spec.options?.model ?? "Default model").lineLimit(1)
            }
            Spacer(minLength: Space.xs)
            Text("Queued")
            HelperElapsed(start: spec.createdAt)
        }
        .font(Typeface.caption)
        .foregroundStyle(Tone.muted)
        .help(spec.memory?.task ?? "")
    }
}

@MainActor private func rail(_ last: Bool) -> some View {
    HelperRail(last: last).stroke(Tone.hairline, lineWidth: Size.hairline).frame(width: Size.avatar)
}

private struct HelperElapsed: View {
    let start: Date
    var end: Date?

    var body: some View {
        if let end {
            Text(elapsed(since: start, now: max(start, end))).monospacedDigit()
        } else {
            TimelineView(ElapsedSchedule(since: start)) { context in
                Text(elapsed(since: start, now: max(context.date, Date()))).monospacedDigit()
            }
        }
    }
}

struct SubagentRow: View {
    @ObservedObject var session: TerminalSession
    let tree: SidebarHelpers
    let last: Bool

    private var detail: String {
        session.state.detail ?? session.activity ?? session.agentStatus ?? session.summary ?? session.spec.memory?.task ?? ""
    }

    var body: some View {
        let phase = session.helperPhase
        VStack(alignment: .leading, spacing: Space.xs) {
            Button { tree.store.select(session) } label: {
                HStack(spacing: Space.xs) {
                    rail(last)
                    AgentAvatar(kind: session.kind)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        HStack(spacing: Space.xs) {
                            Text(session.label).fontWeight(.semibold).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(phase.rawValue)
                                .foregroundStyle(phase == .waiting ? Palette.attention : phase == .failed ? Palette.failed : Tone.muted)
                            HelperElapsed(start: session.spec.createdAt, end: phase.busy ? nil : session.turnLog.last?.endedAt ?? session.stateChangedAt)
                        }
                        Text(session.modelInUse ?? session.spec.options?.model ?? "Default model").foregroundStyle(Tone.faint)
                        Text(detail).foregroundStyle(Tone.muted)
                    }
                    .font(Typeface.caption)
                    .lineLimit(1)
                }
                .padding(.vertical, Space.xs)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(detail)
            .contextMenu {
                if session.isAsleep { Button("Wake") { tree.store.wake(session) } }
                Button("Open Terminal") { tree.store.openTerminal(session) }
                Button("Close") { tree.actions.close(session) }
            }
            if session.needsUserAttention {
                HelperRequest(session: session, store: tree.store, actions: tree.actions)
                    .padding(.leading, Size.avatar)
            }
            HelpersLine(session: session, tree: tree).padding(.leading, Space.s)
        }
    }
}

struct HelperRequest: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    @State private var error: String?

    var body: some View {
        if session.state.needsAttention {
            ApprovalStrip(session: session, store: store, actions: actions, error: error) { choice in
                let reason = choice == .deny && session.pendingPlan != nil ? "Keep planning." : nil
                switch store.pressAnswer(session, choice, reason: reason) {
                case .success: error = nil
                case .failure(let failure): error = failure.description
                }
            }
        }
        if session.signInNeeded || session.limitStop != nil { LimitActions(session: session, store: store) }
    }
}
