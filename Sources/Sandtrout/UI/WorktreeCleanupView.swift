import SwiftUI

/// Worktrees Sandtrout or Claude created, with whether their work already landed, so leftovers
/// can be archived without guessing.
struct WorktreeEntry: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let branch: String
    let repoRoot: String
    let merged: Bool
    let dirty: Bool
    let inUse: Bool
    /// What the janitor would do with it on its next pass, and why.
    var decision: WorktreeDecision?
}

/// What the store knows that the janitor's decision needs, captured on the main actor.
struct WorktreeContext: Sendable {
    /// Folder → when its agent was closed.
    var closed: [String: Date] = [:]
    /// Folder → the label of the open session working there.
    var users: [String: String] = [:]
    /// Folder → base branch, for agents the ledger doesn't know.
    var bases: [String: String] = [:]
}

enum WorktreeScanner {
    /// Every repository that may hold an agent's worktree: the open sessions', those Sandtrout recorded
    /// making one in, and the closed agents'. Runs Git, so off the main thread.
    static func roots(open: [String], ledger: [WorktreeRecord], closed: [LaunchSpec]) -> [String] {
        var roots = Set(open).union(ledger.compactMap(\.root))
        for spec in closed where spec.isWorktree && !roots.contains(expandTilde(spec.cwd)) {
            if let root = SessionStore.repositoryRoot(of: spec) { roots.insert(root) }
        }
        return roots.sorted()
    }

    /// One recorded worktree, for `ht doctor`: the same facts and plan as in `scan`.
    static func decision(_ record: WorktreeRecord, inUse: Bool, closed: Date?, base: String?, now: Date) -> WorktreeDecision {
        let listed = runGit(["-C", record.path, "worktree", "list", "--porcelain"]).map(WorktreeJanitor.parseWorktrees)?
            .first { CloudTransport.realPath($0.path) == CloudTransport.realPath(record.path) }
        let status = runGit(["-C", record.path, "status", "--porcelain"])
        var facts = WorktreeJanitor.Facts(inUse: inUse, dirty: status?.isEmpty == false, idleSince: closed ?? record.created)
        facts.lock = WorktreeJanitor.lockState(reason: listed?.lockReason, isRunning: WorktreeJanitor.isRunning)
        facts.detached = listed?.detached ?? false
        if !inUse, status != nil { facts.risk = WorkAtRisk.evaluate(at: record.path, base: base) }
        return WorktreeJanitor.decision(facts, now: now)
    }

    static func scan(repoRoots: [String], inUse: Set<String>, context: WorktreeContext = WorktreeContext(),
                     ledger: [WorktreeRecord] = [], now: Date = Date()) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        let recorded = Dictionary(ledger.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for root in Set(repoRoots) {
            guard let porcelain = runGit(["-C", root, "worktree", "list", "--porcelain"]) else { continue }
            let listed = Dictionary(WorktreeJanitor.parseWorktrees(porcelain).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            let head = runGit(["-C", root, "rev-parse", "--abbrev-ref", "HEAD"]) ?? "HEAD"
            let merged = Set((runGit(["-C", root, "branch", "--merged", head, "--format=%(refname:short)"]) ?? "").split(separator: "\n").map(String.init))
            for block in porcelain.components(separatedBy: "\n\n") {
                var path: String?
                var branch = "detached"
                for line in block.split(separator: "\n") {
                    if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                    if line.hasPrefix("branch refs/heads/") { branch = String(line.dropFirst(18)) }
                }
                guard let path, path != root,
                      WorktreeJanitor.isAgentWorktree(path) else { continue }
                let dirty = !(runGit(["-C", path, "status", "--porcelain"]) ?? "").isEmpty
                // The janitor's own facts and plan, without acting on them.
                var facts = WorktreeJanitor.Facts(inUse: inUse.contains(path), dirty: dirty,
                                                  idleSince: context.closed[path] ?? recorded[path]?.created)
                facts.lock = WorktreeJanitor.lockState(reason: listed[path]?.lockReason, isRunning: WorktreeJanitor.isRunning)
                facts.detached = listed[path]?.detached ?? false
                if !facts.inUse { facts.risk = WorkAtRisk.evaluate(at: path, base: recorded[path]?.base ?? context.bases[path]) }
                entries.append(WorktreeEntry(path: path, branch: branch, repoRoot: root, merged: merged.contains(branch),
                                             dirty: dirty, inUse: inUse.contains(path),
                                             decision: WorktreeJanitor.decision(facts, usedBy: context.users[path], now: now)))
            }
        }
        return entries.sorted { $0.path < $1.path }
    }
}

struct WorktreeCleanupView: View {
    let repoRoots: [String]
    /// Closed agents, whose projects may have no session open any more.
    var closed: [LaunchSpec] = []
    let inUse: Set<String>
    /// Worktree path → ids of the sessions that ran there, so archiving drops their checkpoints.
    var sessionIDs: [String: [String]] = [:]
    var context = WorktreeContext()
    /// Rows and janitor history given up front (snapshots); otherwise scanned on open.
    var preview: (entries: [WorktreeEntry], recent: [(date: Date, text: String)])? = nil
    let onDone: () -> Void
    @State private var entries: [WorktreeEntry] = []
    @State private var recent: [(date: Date, text: String)] = []
    @State private var loading = true
    @State private var message: String?
    /// Rows holding work that asked "Archive anyway?" once already.
    @State private var confirming: Set<String> = []
    @State private var archiving: Set<String> = []
    /// Why a worktree couldn't be archived, by path: kept until it is tried again, so the next
    /// one's success doesn't hide it.
    @State private var failures: [String: String] = [:]

    private var clean: [WorktreeEntry] { entries.filter { $0.merged && !$0.dirty && !$0.inUse && !archiving.contains($0.id) } }

    /// The answer first: what can go now.
    private var verdict: String? {
        guard !entries.isEmpty else { return nil }
        let used = entries.filter(\.inUse).count, count = clean.count
        let ready = count == 0 ? "Nothing is ready to go yet" : count == 1 ? "1 can go now" : "\(count) can go now"
        return "\(ready), of \(entries.count) in all" + (used == 0 ? "." : "; \(used) in use.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            PlaceHeader(title: "Clean up worktrees", detail: verdict) { EmptyView() }
            Text("Archiving saves any leftover work to the worktree's branch, then removes the folder. The branch is kept. Sandtrout also cleans up by itself: the third column says what it will do next time.")
                .font(Typeface.body).foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            if loading, entries.isEmpty {
                ProgressView("Looking through your projects…")
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .frame(maxWidth: .infinity, minHeight: 200)
                    .glass()
            } else if entries.isEmpty {
                EmptyMessage(symbol: "checkmark.seal", title: "Nothing to clean up", detail: "Makers have left no worktrees behind.")
                    .frame(minHeight: 200).glass()
            } else {
                Table(entries) {
                    // The folder's own name is at the end: keep both ends, lose the middle.
                    TableColumn("Worktree") { Text(shortPath($0.path)).lineLimit(1).truncationMode(.middle).help($0.path) }
                        .width(min: 130, ideal: 170)
                    TableColumn("Branch") { Text($0.branch).font(Typeface.code).lineLimit(1).truncationMode(.middle).help($0.branch) }
                        .width(min: 90, ideal: 120)
                    TableColumn("Automatic cleanup") { entry in
                        let text = entry.decision?.text
                            ?? (entry.inUse ? "in use" : entry.merged ? "merged" : entry.dirty ? "uncommitted work" : "unmerged")
                        Text(text)
                            .foregroundStyle(Self.tint(entry))
                            .lineLimit(2)
                            .help(text)
                    }
                    .width(min: 180, ideal: 220)
                    TableColumn("Action") { entry in
                        let atRisk = !entry.merged || entry.dirty
                        let sure = confirming.contains(entry.id)
                        Button(archiving.contains(entry.id) ? "Archiving…" : atRisk && sure ? "Archive anyway" : "Archive") {
                            if atRisk && !sure { confirming.insert(entry.id) } else { archive(entry) }
                        }
                        .buttonStyle(atRisk && sure ? .destructiveAction : .secondaryAction)
                        .disabled(entry.inUse || archiving.contains(entry.id))
                        .help(atRisk ? "Not everything here is merged. Its work is kept on the branch \(entry.branch)." : "Nothing in it is left to lose.")
                    }
                    .width(110)
                }
                // Rows only where there are worktrees: no striped filler under the last one.
                .alternatingRowBackgrounds(.disabled)
                .scrollContentBackground(.hidden)
                .font(Typeface.callout)
                .padding(Space.s)
                .frame(minHeight: 220)
                .glass()
            }
            if !recent.isEmpty { recentActions }
            ForEach(failures.sorted { $0.key < $1.key }, id: \.key) { path, reason in
                Label("\(shortPath(path)): \(reason)", systemImage: "exclamationmark.triangle")
                    .font(Typeface.callout)
                    .foregroundStyle(Palette.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message { Text(message).font(Typeface.callout).foregroundStyle(Tone.muted) }
            HStack {
                Button(clean.isEmpty ? "Archive all clean" : "Archive all clean (\(clean.count))") { clean.forEach(archive) }
                    .buttonStyle(.secondaryAction)
                    .disabled(clean.isEmpty)
                    .help("Archives every worktree that no maker uses and whose work is all merged")
                Spacer()
                Button("Done", action: onDone).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl)
        .frame(width: 760)
        .foregroundStyle(Tone.text)
        .background(Tone.floor)
        .onAppear {
            guard let preview else { return }
            entries = preview.entries
            recent = preview.recent
            loading = false
        }
        .task { if preview == nil { await reload() } }
    }

    /// The janitor's last archives and cleared locks: worktrees it removed no longer have a row.
    private var recentActions: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionHeader("Cleaned up by Sandtrout recently")
            ForEach(Array(recent.enumerated()), id: \.offset) { _, action in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text(elapsed(since: action.date) + " ago").font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.faint)
                        .frame(width: 56, alignment: .leading)
                    Text(action.text).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1).truncationMode(.middle)
                        .help(action.text)
                }
            }
        }
    }

    private static func tint(_ entry: WorktreeEntry) -> Color {
        guard let decision = entry.decision else { return entry.merged ? Palette.running : Palette.attention }
        switch decision.kind {
        case .archives: return Palette.running
        case .kept: return entry.inUse ? Tone.muted : Palette.attention
        case .blocked: return Palette.failed
        }
    }

    private func reload() async {
        loading = true
        let open = repoRoots, closed = closed, used = inUse, context = context
        let scanned = await Task.detached { () -> ([WorktreeEntry], [(date: Date, text: String)]) in
            let ledger = WorktreeLedger.load()
            let roots = WorktreeScanner.roots(open: open, ledger: ledger, closed: closed)
            let entries = WorktreeScanner.scan(repoRoots: roots, inUse: used, context: context, ledger: ledger)
            let recent = WorktreeJanitor.recentActions(since: Date().addingTimeInterval(-WorktreeJanitor.keepFor))
            return (entries, recent)
        }.value
        entries = scanned.0
        recent = scanned.1
        loading = false
    }

    private func archive(_ entry: WorktreeEntry) {
        guard archiving.insert(entry.id).inserted else { return }
        failures[entry.path] = nil
        Task {
            let sessions = sessionIDs[entry.path] ?? []
            let result = await Task.detached { () -> Result<String, ReviewError> in
                let outcome = Review.archive(worktree: entry.path, mainRoot: entry.repoRoot)
                if case .success = outcome {
                    for id in sessions { Checkpoints.prune(at: entry.repoRoot, session: id) }
                }
                return outcome
            }.value
            switch result {
            case .success(let text): message = "\(shortPath(entry.path)): \(text)"
            case .failure(let error): failures[entry.path] = error.description
            }
            await reload()
            archiving.remove(entry.id)
        }
    }
}
