import SwiftUI

struct SubagentInspector: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    @State private var transcript = ""
    @State private var facts: WorkFacts?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.m) {
                    HelperRequest(session: session, store: store, actions: actions)
                    if let plan = session.pendingPlan { section("Plan", plan) }
                    if let task = session.spec.memory?.task { section("Task", task) }
                    if let reply = session.turnLog.last?.reply ?? session.lastReply {
                        section(session.helperPhase.busy ? "Last reply" : "Final reply", reply)
                    }
                    if let detail = session.state.detail, !session.state.needsAttention { section("Status", detail) }
                    activity
                    if let facts { section("Changes", facts.line.isEmpty ? "No Git details available" : facts.line) }
                    if !transcript.isEmpty { section("Recent conversation", transcript) }
                }
                .padding(Space.m)
            }
            Hairline()
            FollowUp(session: session)
        }
        .task(id: Reading(session)) { await refresh() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                AgentAvatar(kind: session.kind)
                Text(session.label).font(Typeface.headline).lineLimit(1)
                Spacer()
                Text(session.helperPhase.rawValue).font(Typeface.caption)
                IconButton(symbol: "xmark", help: "Back to selected terminal") { store.inspectedHelper = nil }
            }
            Text(session.modelInUse ?? session.spec.options?.summary ?? session.kind.displayName)
                .font(Typeface.caption).foregroundStyle(Tone.muted)
            HStack(spacing: Space.s) {
                if session.isAsleep {
                    Button("Wake") { store.wake(session) }
                } else {
                    Button("Stop") { problem = session.stopSubagent().error }
                        .disabled(session.state != .working)
                }
                Button("Open Terminal") { store.openTerminal(session) }
                Spacer(minLength: 0)
                Button("Close") { actions.close(session) }
            }
            .buttonStyle(.secondaryAction)
            if let problem { Text(problem).font(Typeface.caption).foregroundStyle(Palette.attention) }
        }
        .padding(Space.m)
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionHeader("Activity")
            if let line = session.activity ?? session.agentStatus ?? session.summary {
                Text(line).font(Typeface.callout)
            }
            ForEach(session.timeline.suffix(20).reversed()) { event in
                if event.kind != .prompt {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Text(event.date, style: .time).monospacedDigit().foregroundStyle(Tone.faint)
                        Text(event.text).textSelection(.enabled)
                    }
                    .font(Typeface.caption)
                }
            }
        }
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionHeader(title)
            Text(text).font(Typeface.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Tool bursts update the live timeline immediately. Read the transcript and Git
    /// only after a pause, while this session still owns the inspector.
    private struct Reading: Equatable {
        let event: UUID?
        let state: AgentState
        let conversation: String?
        let diff: DiffStat?

        @MainActor init(_ session: TerminalSession) {
            event = session.timeline.last?.id
            state = session.state
            conversation = session.spec.agentSessionId
            diff = session.diffStat
        }
    }

    private func refresh() async {
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, store.inspectedHelper === session else { return }
        let spec = session.spec
        if spec.isCloud {
            let work = await CloudSessions.active?.workFacts(for: spec)
            if !Task.isCancelled { facts = work ?? WorkFacts(branch: spec.worktreeBranch, isOnBox: true) }
            return
        }
        let account = AccountStore.shared.given(spec.account, kind: spec.kind)
        let read = Task.detached(priority: .utility) {
            let work = WorkFacts.read(.init(spec))
            guard !Task.isCancelled, let id = spec.agentSessionId else { return (work, "") }
            let lines = AgentTranscript.conversation(kind: spec.kind, id: id, cwds: [spec.workPath, expandTilde(spec.cwd)],
                                                     root: account.homeDirectory)
            return (work, lines.suffix(80).joined(separator: "\n"))
        }
        let result = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
        guard !Task.isCancelled, store.inspectedHelper === session else { return }
        facts = result.0
        transcript = result.1
    }
}
