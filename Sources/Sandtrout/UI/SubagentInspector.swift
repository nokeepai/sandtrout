import SwiftUI

struct SubagentInspector: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    @State private var transcript = ""
    @State private var facts: WorkFacts?
    @State private var problem: String?
    /// Whether its transcript and Git were read once: until then the panel says more is coming.
    @State private var hasRead = false

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.xl) {
                    HelperRequest(session: session, store: store, actions: actions)
                    if let plan = session.pendingPlan { section("Plan", plan) }
                    if let task = session.spec.memory?.task { section("Task", task) }
                    if let reply = session.turnLog.last?.reply ?? session.lastReply {
                        section(session.brainFacts?.isReplyOld == true ? "Last reply, about earlier work" : session.helperPhase.busy ? "Last reply" : "Final reply", reply)
                    }
                    if let detail = session.state.detail, !session.state.needsAttention { section("Status", detail) }
                    activity
                    if let facts {
                        let shared = session.sharesCheckout
                        let detail = facts.summary(shared: shared)
                        section(shared ? "Workspace" : "Changes", detail.isEmpty ? "No Git details available" : detail)
                    }
                    if !transcript.isEmpty { section("Recent conversation", transcript) }
                    if !hasRead {
                        HStack(spacing: Space.s) {
                            ProgressView().controlSize(.small)
                            Text("Reading its work…").font(Typeface.callout).foregroundStyle(Tone.muted)
                        }
                    }
                }
                .padding(.horizontal, Space.l)
                .padding(.vertical, Space.s)
            }
            FollowUp(session: session)
        }
        .task(id: Reading(session)) {
            await refresh()
            if !Task.isCancelled { hasRead = true }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                AgentAvatar(kind: session.kind)
                Text(session.label).font(Typeface.headline).lineLimit(1).truncationMode(.middle).help(session.label)
                Spacer(minLength: Space.xs)
                Text(session.helperPhase.rawValue).font(Typeface.caption.weight(.medium)).foregroundStyle(Tone.muted).fixedSize()
                IconButton(symbol: "xmark", help: "Back to selected terminal") { store.inspectedHelper = nil }
            }
            Text(session.modelInUse ?? session.spec.options?.summary ?? session.kind.displayName)
                .font(Typeface.caption).foregroundStyle(Tone.muted)
            HStack(spacing: Space.s) {
                if session.isAsleep {
                    Button("Wake") { store.wake(session) }
                } else {
                    Button("Stop") { problem = session.stopSubagent().error }
                        .buttonStyle(.destructiveAction)
                        .disabled(session.state != .working)
                }
                Button("Open terminal") { store.openTerminal(session) }
                Spacer(minLength: 0)
                Button("Close") { actions.close(session) }
            }
            .buttonStyle(.secondaryAction)
            if let problem { Text(problem).font(Typeface.caption).foregroundStyle(Palette.attention) }
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.l)
        .padding(.bottom, Space.m)
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Activity")
            if let line = session.activity ?? session.agentStatus ?? session.summary {
                Text(line).font(Typeface.callout)
            } else if !session.timeline.contains(where: { $0.kind != .prompt }) {
                Text("Nothing yet. Its steps appear here as it works.").font(Typeface.callout).foregroundStyle(Tone.muted)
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
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader(title)
            Text(text).font(Typeface.body).lineSpacing(Space.xxs).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Tool bursts update the live timeline immediately. Read the transcript and Git
    /// only after a pause, while this session still owns the inspector.
    private struct Reading: Equatable {
        let event: UUID?
        let state: AgentState
        let conversation: String?
        let diff: DiffStat?
        let work: Date?

        @MainActor init(_ session: TerminalSession) {
            event = session.timeline.last?.id
            state = session.state
            conversation = session.spec.agentSessionId
            diff = session.diffStat
            work = session.serverWork?.readAt
        }
    }

    private func refresh() async {
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, store.inspectedHelper === session else { return }
        let spec = session.spec
        if session.isOnBrain {
            facts = session.serverWork?.facts
            return
        }
        if spec.isCloud {
            let work = await CloudSessions.active?.workFacts(for: spec)
            if !Task.isCancelled { facts = work ?? WorkFacts(branch: spec.worktreeBranch, isOnBox: true) }
            return
        }
        let account = AccountStore.shared.given(spec.account, kind: spec.kind)
        let includeFiles = !session.sharesCheckout
        let read = Task.detached(priority: .utility) {
            let work = WorkFacts.read(.init(spec), includeFiles: includeFiles)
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
