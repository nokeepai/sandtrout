import SwiftUI

// Inspector sections for v2's coordination and health state. Each is quiet: it draws nothing
// until there is something to show.

/// The project's team board: who holds which files, and the notes agents left for each other.
struct TeamBoardSection: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    @State private var showsAllNotes = false

    private static let notesShown = 4

    var body: some View {
        if let brain = store.brain, let agent = session.spec.brain?.agent {
            ServerBoardSection(session: session, store: store, brain: brain, agent: agent)
        } else {
            ownBoard
        }
    }

    @ViewBuilder private var ownBoard: some View {
        // Read on each render of the session: claims expire, and the board is in memory (its
        // notes file is read once per project).
        let board = store.teamBoard(for: session)
        if !board.claims.isEmpty || !board.notes.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader("Team board") { Text(session.git?.project ?? "") }
                if !board.claims.isEmpty { claims(board) }
                if !board.notes.isEmpty { notes(board) }
            }
        }
    }

    private func claims(_ board: TeamBoard) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(Array(board.claims.enumerated()), id: \.offset) { _, claim in
                let mine = claim.owner == session.id
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Image(systemName: "lock").font(Typeface.caption).foregroundStyle(mine ? Tone.text : Tone.faint)
                    Text(claim.path).font(Typeface.codeSmall).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: Space.xs)
                    Text("@" + claim.ownerLabel).font(Typeface.caption).foregroundStyle(mine ? Tone.text : Tone.muted)
                        .lineLimit(1).fixedSize()
                }
                .help("\(mine ? "This maker holds" : "@\(claim.ownerLabel) holds") \(claim.path) until \(claim.expires.formatted(date: .omitted, time: .shortened))")
            }
        }
    }

    private func notes(_ board: TeamBoard) -> some View {
        let recent = Array(board.notes.reversed())
        let shown = showsAllNotes ? recent : Array(recent.prefix(Self.notesShown))
        return VStack(alignment: .leading, spacing: Space.m) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, note in
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.xs) {
                        Text("@" + note.author).font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
                        Text(elapsed(since: note.date) + " ago").font(Typeface.caption).foregroundStyle(Tone.faint)
                    }
                    Text(note.text).font(Typeface.callout).foregroundStyle(Tone.text)
                        .lineLimit(showsAllNotes ? nil : 3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if recent.count > Self.notesShown {
                ShowMoreButton(title: showsAllNotes ? "Show fewer" : "Show all \(recent.count) notes") { showsAllNotes.toggle() }
            }
        }
    }
}

/// The board an agent of the service uses: its group's, which has a tab of its own, or its project's.
private struct ServerBoardSection: View {
    let session: TerminalSession
    let store: SessionStore
    @ObservedObject var brain: BrainService
    let agent: String

    var body: some View {
        let state = brain.session.state
        if let group = state.groups.values.first(where: { $0.members.contains(agent) }) {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader("Team board")
                Text("Its notes and reserved files are on the board of \(SessionGroup.address(BrainWords.clean(group.name))).")
                    .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
                if store.group(of: session) != nil {
                    Button("Show ring") { store.inspectorTab = .group }.buttonStyle(.secondaryAction)
                }
            }
        } else if let record = state.agents[agent], !record.isOrganizer {
            let folder = record.project ?? record.cwd
            BrainBoardView(brain: brain, store: store, scope: .project(folder), agent: session, isSection: true).id(folder)
        }
    }
}

/// Requests the user answered in this project, which Naib and Phone Mode answer the same way
/// next time. Forgetting one makes it ask again.
struct RememberedApprovalsSection: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var store: SessionStore
    @State private var expanded = false

    private static let collapsedCount = 3

    var body: some View {
        let remembered = store.rememberedApprovals(for: session)
        if !remembered.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader("Remembered answers") { Text(String(remembered.count)).monospacedDigit() }
                ForEach(expanded ? remembered : Array(remembered.prefix(Self.collapsedCount)), id: \.key) { item in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Text(item.key).font(Typeface.codeSmall).lineLimit(1).truncationMode(.middle).help(item.key)
                        Spacer(minLength: Space.xs)
                        Text(ApprovalMemory.precedent(item.record))
                            .font(Typeface.caption)
                            .foregroundStyle(item.record.always ? Palette.running : Tone.faint)
                            .lineLimit(1).fixedSize()
                        IconButton(symbol: "xmark", help: "Forget: ask again next time") {
                            store.forgetApproval(item.key, for: session)
                        }
                    }
                }
                if remembered.count > Self.collapsedCount {
                    ShowMoreButton(title: expanded ? "Show fewer" : "Show all \(remembered.count)") { expanded.toggle() }
                }
            }
        }
    }
}

/// Sandtrout's own memory, and the processes it started that no terminal owns any more, with a way
/// to stop them. The scan runs only when asked.
struct SandtroutHealthSection: View {
    @ObservedObject var steward: Steward
    let store: SessionStore

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Sandtrout")
            if steward.takoBytes > 0 {
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text("Memory").foregroundStyle(Tone.muted).frame(width: InspectorTab.labelWidth, alignment: .leading)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(steward.takoBytes), countStyle: .memory))
                        .monospacedDigit()
                        .foregroundStyle(steward.takoBytes >= SandtroutFootprint.warnBytes ? Palette.attention : Tone.text)
                    Spacer(minLength: 0)
                }
                .help(steward.takoBytes >= SandtroutFootprint.warnBytes
                      ? "Sandtrout itself has grown large. Restart it when nothing is mid-task; makers pick up where they left off."
                      : "Sandtrout's own memory, browsers and makers not included")
            }
            StrayProcessesView(store: store)
        }
    }
}

/// What Sandtrout started whose terminal has closed: found on demand, each with Stop. Shared by the
/// inspector's Info tab and the machine popover.
/// Stopping a stray process is a small matter: plain words, red only under the pointer.
private struct QuietStopStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Words(configuration: configuration) }

    private struct Words: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(Typeface.callout.weight(.medium))
                .foregroundStyle(!isEnabled ? Tone.faint : hovering || configuration.isPressed ? Palette.failed : Tone.muted)
                .frame(minHeight: Size.button)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

struct StrayProcessesView: View {
    let store: SessionStore
    /// Shown found already (snapshots); otherwise nothing is scanned until asked.
    var initial: [OrphanProcess]? = nil
    @State private var orphans: [OrphanProcess]?
    @State private var scanning = false
    @State private var stopping: Set<pid_t> = []

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let found = orphans ?? initial {
                orphanList(found)
            } else {
                ActionRow(symbol: "magnifyingglass", title: scanning ? "Looking…" : "Find stray processes") { scan() }
                    .help("Dev servers, browsers and tools Sandtrout started whose terminal has closed")
                    .disabled(scanning)
                    .padding(.horizontal, -Space.s)
            }
        }
    }

    @ViewBuilder private func orphanList(_ found: [OrphanProcess]) -> some View {
        if found.isEmpty {
            Text("No stray processes: everything Sandtrout started belongs to an open terminal.")
                .foregroundStyle(Tone.faint).fixedSize(horizontal: false, vertical: true)
        } else {
            let total = found.compactMap(\.memory).reduce(0, +)
            HStack {
                Text("\(found.count) stray process\(found.count == 1 ? "" : "es")" + (total > 0 ? " · " + Self.size(total) : ""))
                    .foregroundStyle(Palette.attention)
                Spacer(minLength: Space.xs)
                Button("Stop all") { stop(found) }.buttonStyle(QuietStopStyle())
            }
            ForEach(found, id: \.pid) { orphan in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(orphan.command).font(Typeface.codeSmall).lineLimit(1).truncationMode(.middle).help(orphan.command)
                        Text(detail(orphan)).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1)
                    }
                    Spacer(minLength: Space.xs)
                    Button(stopping.contains(orphan.pid) ? "Stopping…" : "Stop") { stop([orphan]) }
                        .buttonStyle(QuietStopStyle())
                        .disabled(stopping.contains(orphan.pid))
                }
            }
        }
        ShowMoreButton(title: "Look again") { scan() }
    }

    private func detail(_ orphan: OrphanProcess) -> String {
        let started = Date(timeIntervalSince1970: TimeInterval(orphan.start) / 1_000_000)
        return (["pid \(orphan.pid)", Orphans.age(Date().timeIntervalSince(started)), orphan.memory.map(Self.size), orphan.why]
            .compactMap { $0 }).joined(separator: " · ")
    }

    private static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    private func scan() {
        scanning = true
        store.scanOrphans { found in
            scanning = false
            orphans = found
        }
    }

    /// The user clicked Stop: TERM, then KILL after a grace period, then a fresh list.
    private func stop(_ chosen: [OrphanProcess]) {
        stopping.formUnion(chosen.map(\.pid))
        Orphans.stop(chosen) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    stopping.subtract(chosen.map(\.pid))
                    scan()
                }
            }
        }
    }
}

/// Messages this agent sent other agents, and what became of each: the receipts Sandtrout typed
/// back to it, kept where the user can see them. Newest first; only shown once it has sent one.
struct SentMessagesSection: View {
    let entries: [SentMessageLog.Entry]
    @State private var expanded = false

    private static let collapsedCount = 4

    var body: some View {
        let recent = entries.sorted { $0.sentAt > $1.sentAt }
        let open = recent.filter { !$0.outcome.isFinal }.count
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Sent messages") {
                Text(open > 0 ? "\(open) pending" : String(recent.count))
                    .monospacedDigit().foregroundStyle(open > 0 ? Palette.working : Tone.muted)
            }
            ForEach(expanded ? recent : Array(recent.prefix(Self.collapsedCount))) { entry in
                row(entry)
            }
            if recent.count > Self.collapsedCount {
                ShowMoreButton(title: expanded ? "Show fewer" : "Show all \(recent.count)") { expanded.toggle() }
            }
        }
    }

    private func row(_ entry: SentMessageLog.Entry) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Image(systemName: "paperplane").font(Typeface.caption).foregroundStyle(Tone.muted).frame(width: 18)
                Text("@" + entry.target).font(Typeface.callout.weight(.medium)).lineLimit(1)
                if let id = entry.messageID {
                    Text(id).font(Typeface.codeSmall).foregroundStyle(Tone.muted)
                }
                Spacer(minLength: Space.xs)
                Tag(text: entry.outcome.receiptName, tint: Self.tint(entry.outcome))
                Text(elapsed(since: entry.sentAt)).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
            }
            Text(entry.preview).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1).truncationMode(.tail)
                .padding(.leading, 18 + Space.s)
            if let why = entry.outcome.failure {
                Text("Not delivered: " + why).font(Typeface.caption).foregroundStyle(Palette.failed).lineLimit(2)
                    .padding(.leading, 18 + Space.s)
            }
        }
        .help(Self.help(entry))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("To \(entry.target), \(entry.outcome.receiptName), \(elapsed(since: entry.sentAt)) ago: \(entry.preview)")
    }

    static func tint(_ outcome: SentMessageLog.Outcome) -> Color {
        switch outcome {
        case .delivered: return Palette.working
        case .seen: return Palette.running
        case .queued, .channelUnconfirmed, .stillWaiting(.working): return Tone.muted
        case .stillWaiting, .uncertain: return Palette.attention
        case .refused, .expired, .targetGone, .dropped: return Palette.failed
        }
    }

    private static func help(_ entry: SentMessageLog.Entry) -> String {
        let what: String
        switch entry.outcome {
        case .delivered: what = "Delivered to @\(entry.target). The maker may still be working on an earlier step."
        case .seen: what = "@\(entry.target) read it after \(elapsed(since: entry.sentAt, now: entry.updatedAt))."
        case .queued: what = "Waiting in @\(entry.target)'s queue; it lands when @\(entry.target) is free."
        case .channelUnconfirmed: what = "Waiting for confirmation from @\(entry.target)."
        case .uncertain: what = "Delivery to @\(entry.target) is unknown. Check the conversation before resending."
        case .stillWaiting(.working): what = "Still queued: @\(entry.target) is working. It goes in when this turn ends."
        case .stillWaiting(.blocked(let why)): what = "Still queued: \(why)."
        case .refused(let why), .expired(let why), .targetGone(let why), .dropped(let why): what = "Not delivered: \(why)."
        }
        let changed = entry.updatedAt > entry.sentAt ? " Updated \(elapsed(since: entry.updatedAt)) ago." : ""
        return "Sent \(entry.sentAt.formatted(date: .omitted, time: .shortened)). " + what + changed
    }
}
