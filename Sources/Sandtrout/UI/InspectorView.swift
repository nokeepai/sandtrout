import SwiftUI

enum InspectorTab: String, CaseIterable, Identifiable {
    case changes = "Changes", activity = "Activity", info = "Info", plan = "Plan", group = "Ring"
    var id: String { rawValue }

    /// The names of the facts in Info, so that their values line up.
    static let labelWidth: CGFloat = 64
}

/// Whether the inspector is open. Collapsed, its views stay as they were and only stop reading.
@MainActor
final class InspectorPane: ObservableObject {
    @Published var isShown: Bool
    init(isShown: Bool) { self.isShown = isShown }
}

/// Right-hand inspector for the selected session: review its changes, follow and steer its
/// turns, and see what it's running on.
struct InspectorView: View {
    @ObservedObject var store: SessionStore
    let actions: SessionActions
    var pane = InspectorPane(isShown: true)

    var body: some View {
        Group {
            if let child = store.inspectedHelper {
                SubagentInspector(session: child, store: store, actions: actions).id(child.id)
            } else if let session = store.selected {
                InspectorContent(session: session, store: store, actions: actions, pane: pane)
                    .id(session.id)
            } else {
                EmptyMessage(symbol: "sidebar.right", title: "Nothing selected",
                             detail: "Pick a maker to review its changes, follow its work and see what it runs on.")
            }
        }
        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The fill is the AppKit backing's (the theme's).
        .foregroundStyle(Tone.text)
        .tint(Palette.accent)
    }
}

private struct InspectorContent: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var store: SessionStore
    let actions: SessionActions
    let pane: InspectorPane

    private var tabs: [InspectorTab] {
        guard session.kind != .browser else { return [.info] }
        return (session.pendingPlan != nil ? [.plan] : []) + (store.group(of: session) != nil ? [.group] : []) + [.changes, .activity, .info]
    }

    private var tab: InspectorTab {
        tabs.contains(store.inspectorTab) ? store.inspectorTab : tabs.first { $0 != .group } ?? .info
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if tabs.count > 1 {
                // Five tabs don't fit the narrowest panel as a pill.
                ViewThatFits(in: .horizontal) {
                    tabBar(.pill)
                    tabBar(.underline).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, Space.l)
                .padding(.bottom, Space.s)
            }
            if let expired = session.expiredRequest {
                ExpiredRequestNote(expired: expired) { store.select(session) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.m)
                    .needsYou(true)
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.xs)
            }
            nextStep
            switch tab {
            case .plan: PlanView(session: session, store: store)
            case .group: if let group = store.group(of: session) { GroupChat(group: group, store: store).id(group.id) }
            case .changes:
                if session.isOnBrain { ServerChangesView(session: session, store: store, pane: pane) }
                else { ChangesView(session: session, store: store, pane: pane) }
            case .activity: ActivityView(session: session, store: store, sent: store.sentMessages)
            case .info: InfoView(session: session, store: store, actions: actions)
            }
        }
        .onAppear { store.loadTurns(session) }
    }

    /// What waits on another tab, with the way there. The tab itself never changes under the user.
    @ViewBuilder private var nextStep: some View {
        if session.pendingPlan != nil, tab != .plan {
            NextStepRow(text: "Its plan waits for your approval", action: "Read plan", needsYou: true) { store.inspectorTab = .plan }
        } else if session.readyForReview, session.state == .idle, tab != .changes, tabs.contains(.changes) {
            NextStepRow(text: "Done, ready to review", diff: session.diffStat, action: "Review") { store.inspectorTab = .changes }
        }
    }

    private func tabBar(_ style: SegmentedTabs<InspectorTab>.Style) -> some View {
        SegmentedTabs(options: tabs.map { ($0, $0.rawValue) },
                      selection: Binding(get: { tab }, set: { store.inspectorTab = $0 }), style: style)
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            AgentAvatar(kind: session.kind)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(session.label).font(Typeface.headline).lineLimit(1).truncationMode(.middle).help(session.label)
                Text(session.kind == .browser ? (session.spec.url ?? "New tab") : shortPath(session.spec.workPath))
                    .font(Typeface.codeSmall)
                    .foregroundStyle(Tone.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: Space.xs)
            if let badge = session.cloudBadge {
                CloudSessionBadge(status: badge)
            } else if session.kind.isAgent {
                Label("Mac", systemImage: "laptopcomputer")
                    .labelStyle(CompactLabelStyle()).font(Typeface.caption.weight(.medium))
                    .foregroundStyle(Tone.muted).fixedSize()
                    .help("This session runs on this Mac")
            }
            if session.kind != .browser && session.cloudMoveTarget == nil { StateLabel(session: session) }
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.l)
        .padding(.bottom, Space.m)
    }
}

private struct NextStepRow: View {
    let text: String
    var diff: DiffStat?
    let action: String
    var needsYou = false
    let go: () -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            Text(text).font(Typeface.callout.weight(.medium)).foregroundStyle(needsYou ? Palette.attention : Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            if let diff { DiffCount(added: diff.added, removed: diff.removed).fixedSize() }
            Spacer(minLength: Space.xs)
            Button(action, action: go).buttonStyle(.secondaryAction).fixedSize()
        }
        .padding(.leading, Space.m)
        .padding([.vertical, .trailing], Space.xs)
        .background(needsYou ? .clear : Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .needsYou(needsYou)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.xs)
    }
}

// MARK: - Plan

private struct PlanView: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(planText)
                    .font(Typeface.body)
                    .lineSpacing(Space.xs)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.s)
            }
            HStack(spacing: Space.s) {
                Button("Keep planning") {
                    _ = store.answer(session, .deny, reason: "Keep planning; the user wants to refine the plan before you start.")
                }
                .buttonStyle(.secondaryAction)
                Spacer()
                Button("Approve plan") { _ = store.answer(session, .approve) }
                    .buttonStyle(.primaryAction)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Space.l)
        }
    }

    private var planText: AttributedString {
        let plan = session.pendingPlan ?? ""
        return (try? AttributedString(markdown: plan, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(plan)
    }
}

// MARK: - Changes

struct ReviewComment: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let line: Int
    let code: String
    var text: String
    /// Set when made on an earlier turn's diff: `line` is where the code was as that turn ended.
    var turn: Int? = nil

    /// As the agent reads them.
    static func message(_ comments: [ReviewComment]) -> String {
        let body = comments.map { comment -> String in
            let place = comment.turn.map { "\(comment.path):\(comment.line) (line as of turn \($0); find it by the code)" }
                ?? "\(comment.path):\(comment.line)"
            return "\(place) — \(comment.text) (on: \(comment.code.trimmingCharacters(in: .whitespaces).prefix(80)))"
        }
        return "Review comments on your changes:\n" + body.map { "- " + $0 }.joined(separator: "\n") + "\nPlease address them."
    }
}

/// Which changes the panel shows.
private enum ChangeScope: Hashable {
    case all, uncommitted, turn(Int)

    func title(turns: [Checkpoints.Turn]) -> String {
        switch self {
        case .all: return "All changes"
        case .uncommitted: return "Uncommitted"
        case .turn(let index):
            return index == turns.last?.index ? "Last turn" : "Turn \(index)"
        }
    }
}

/// One reading of an agent's changes. They run one at a time, whichever agent they are for: each
/// can hold many megabytes of patches. One nobody waits for any more is skipped, or ends at its
/// next step.
final class ChangesLoad: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "dev.sandtrout.changes", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    /// Nil when it was cancelled, also by the end of the task that waits for it.
    func run<T: Sendable>(_ work: @escaping @Sendable (ChangesLoad) -> T) async -> T? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiting: CheckedContinuation<T?, Never>) in
                Self.queue.async {
                    guard !self.isCancelled else { return waiting.resume(returning: nil) }
                    let result = work(self)
                    waiting.resume(returning: self.isCancelled ? nil : result)
                }
            }
        } onCancel: { cancel() }
    }
}

/// The one file whose patch is on show, as lines.
struct ShownPatch: Sendable {
    let path: String
    let lines: [PatchLine]

    /// Off the main thread.
    static func read(_ file: Review.FileDiff, at directory: String, ignoreWhitespace: Bool) -> ShownPatch {
        switch Review.shownPatch(of: file, at: directory, ignoreWhitespace: ignoreWhitespace) {
        case .success(let patch): return ShownPatch(path: file.path, lines: PatchLine.parse(patch))
        case .failure(let error):
            return ShownPatch(path: file.path, lines: [PatchLine(id: 0, kind: .header, text: error.description, newNumber: nil)])
        }
    }
}

/// What one load found, with the patch of the file on show ready.
private struct LoadedChanges: Sendable {
    var files: [Review.FileDiff] = []
    var shown: ShownPatch?
    var problem: String?

    static func read(at path: String, base: String?, scope: Review.Scope, ignoreWhitespace: Bool, selected: String?,
                     isCancelled: () -> Bool) -> LoadedChanges {
        switch Review.changes(at: path, base: base, scope: scope, ignoreWhitespace: ignoreWhitespace, limit: Review.loadLimit, isCancelled: isCancelled) {
        case .failure(let error): return LoadedChanges(problem: error.description)
        case .success(let files):
            guard !isCancelled(), let file = files.first(where: { $0.path == selected }) ?? files.first else { return LoadedChanges(files: files) }
            return LoadedChanges(files: files, shown: ShownPatch.read(file, at: path, ignoreWhitespace: ignoreWhitespace))
        }
    }
}

private struct ChangesView: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    @ObservedObject var pane: InspectorPane
    @AppStorage("diffSideBySide") private var sideBySide = false
    @AppStorage("diffIgnoreWhitespace") private var ignoreWhitespace = false
    @State private var scope: ChangeScope = .all
    @State private var files: [Review.FileDiff] = []
    /// Parsed off the main thread, and only this file: the body re-runs on every session change.
    @State private var shown: ShownPatch?
    /// Counts the loads that finished, whose files replaced the ones before.
    @State private var loads = 0
    @State private var selected: String?
    /// Narrows a long list of files.
    @State private var fileQuery = ""
    @FocusState private var findingFile: Bool
    @State private var loading = false
    /// Why the changes couldn't be read, so that doesn't look like having none.
    @State private var loadProblem: String?
    /// Kept on the session so drafts survive switching tabs or agents.
    private var comments: [ReviewComment] {
        get { session.reviewComments }
        nonmutating set { session.reviewComments = newValue }
    }
    @State private var draftLine: Int?
    @State private var draftText = ""
    @State private var result: String?
    /// The last action that failed, and how to try it again.
    @State private var failure: (message: String, retry: () -> Void)?
    @State private var working = false
    @State private var currentLoad: ChangesLoad?
    @State private var committing = false
    @State private var confirmRevert: Checkpoints.Turn?

    private var path: String { session.spec.workPath }
    /// Reverting while the agent writes would race it.
    private var agentBusy: Bool { session.state == .working || session.state == .starting || session.state.needsAttention }
    private var isWorktree: Bool { session.spec.isWorktree || session.git?.isWorktree == true }
    private var totals: DiffStat {
        DiffStat(added: files.reduce(0) { $0 + $1.added }, removed: files.reduce(0) { $0 + $1.removed }, files: files.count)
    }

    private var shownFile: Review.FileDiff? { files.first { $0.path == selected } ?? files.first }

    private var selectedTurn: Checkpoints.Turn? {
        if case .turn(let index) = scope { return session.turns.first { $0.index == index } }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if files.isEmpty {
                nothingToShow
            } else {
                fileList
                patchView
                    .well()
                    .clipShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                    .padding(.horizontal, Space.s)
                    .padding(.top, Space.xs)
            }
            footer
        }
        .task(id: loadKey) { await load() }
        .task(id: PatchKey(path: shownFile?.path, loads: loads)) { await showPatch() }
        .onAppear {
            session.readyForReview = false
            session.hasUnreviewedWork = false
        }
        .onReceive(store.$reviewTurn) { turn in
            guard let turn else { return }
            scope = .turn(turn)
            store.reviewTurn = nil
        }
        .sheet(isPresented: $committing) {
            CommitSheet(session: session, scope: scope == .uncommitted ? .uncommitted : .branch) { message in
                committing = false
                guard let message else { return }
                let directory = path
                run { Review.commit(at: directory, message: message).map { "Committed \($0)" } }
            }
        }
        .alert(item: $confirmRevert) { turn in
            Alert(title: Text("Revert files to before turn \(turn.index)?"),
                  message: Text("Files \(session.label) changed since then go back to how they were. Other makers' changes and the conversation aren't touched, and you can undo this."),
                  primaryButton: .destructive(Text("Revert files")) { revert(to: turn.start, label: "before turn \(turn.index)", fromTurn: turn.index) },
                  secondaryButton: .cancel())
        }
    }

    private var nothingToShow: some View {
        VStack(spacing: Space.l) {
            EmptyMessage(symbol: loading ? "hourglass" : loadProblem == nil ? "checkmark.circle" : "exclamationmark.triangle",
                         title: loading ? "Reading changes…" : loadProblem == nil ? emptyTitle : "Couldn't read the changes",
                         detail: loading ? "" : loadProblem ?? "Changes \(session.label) makes appear here. Double-click a line, or press C on it, to leave a comment.")
                .fixedSize(horizontal: false, vertical: true)
            if !loading {
                if loadProblem != nil {
                    Button("Try again") { Task { await load() } }
                } else if scope != .all {
                    Button("Show all changes") { scope = .all }
                }
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.secondaryAction)
    }

    private var emptyTitle: String {
        switch scope {
        case .all: return "No changes"
        case .uncommitted: return "Nothing uncommitted"
        case .turn: return "This turn changed no files"
        }
    }

    private struct LoadKey: Equatable {
        let stat: DiffStat?
        let scope: ChangeScope
        let whitespace: Bool
        /// Whole turns, not a count: a turn ending sets its end snapshot without adding one.
        let turns: [Checkpoints.Turn]
    }

    /// Nil while collapsed, where nothing is read.
    private var loadKey: LoadKey? {
        guard pane.isShown else { return nil }
        return LoadKey(stat: session.diffStat, scope: scope, whitespace: ignoreWhitespace, turns: session.turns)
    }

    private struct PatchKey: Equatable {
        let path: String?
        let loads: Int
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: Space.s) {
            Menu {
                Picker("Changes", selection: $scope) {
                    Text("All changes").tag(ChangeScope.all)
                    Text("Uncommitted").tag(ChangeScope.uncommitted)
                }
                .pickerStyle(.inline)
                if !session.turns.isEmpty {
                    Picker("Turns", selection: $scope) {
                        ForEach(session.turns.reversed()) { turn in
                            Text("\(turn.index). \(turn.prompt)").tag(ChangeScope.turn(turn.index))
                        }
                    }
                    .pickerStyle(.inline)
                }
            } label: {
                Text(scope.title(turns: session.turns)).font(Typeface.callout.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Which changes to show")
            if !files.isEmpty {
                Text("\(files.count) file\(files.count == 1 ? "" : "s")").font(Typeface.caption).foregroundStyle(Tone.faint)
                DiffCount(added: totals.added, removed: totals.removed)
            }
            Spacer(minLength: Space.xs)
            if loading { ProgressView().controlSize(.mini) }
            Menu {
                Toggle("Side by side", isOn: $sideBySide)
                Toggle("Hide whitespace changes", isOn: $ignoreWhitespace)
                Divider()
                Button("Refresh") { Task { await load() } }
            } label: {
                Image(systemName: "slider.horizontal.3").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("View options")
            .accessibilityLabel("View options")
        }
        .padding(.horizontal, Space.l)
        .frame(height: Size.barHeight)
    }

    // MARK: Files

    /// From this many files on, the list can be searched.
    private static let manyFiles = 8

    private var listedFiles: [Review.FileDiff] {
        guard files.count > Self.manyFiles, !fileQuery.isEmpty else { return files }
        return files.filter { $0.path.localizedCaseInsensitiveContains(fileQuery) }
    }

    @ViewBuilder private var fileList: some View {
        let listed = listedFiles
        if files.count > Self.manyFiles { fileSearch(listed) }
        if listed.isEmpty {
            Text("No file matches").font(Typeface.callout).foregroundStyle(Tone.muted).frame(height: ChangedFileRow.height + Space.s)
        } else {
            fileRows(listed)
        }
    }

    private func fileSearch(_ listed: [Review.FileDiff]) -> some View {
        HStack(spacing: Space.xs) {
            Image(systemName: "magnifyingglass").font(Typeface.caption).foregroundStyle(Tone.muted).accessibilityHidden(true)
            TextField("Find a file", text: $fileQuery)
                .textFieldStyle(.plain).font(Typeface.callout).focused($findingFile)
                .accessibilityLabel("Find a changed file")
                .onSubmit { if let first = listed.first { show(first) } }
                .onExitCommand { fileQuery = ""; findingFile = false }
            if !fileQuery.isEmpty { IconButton(symbol: "xmark.circle.fill", help: "Clear search") { fileQuery = "" } }
        }
        .padding(.leading, Space.m).padding(.trailing, Space.xs)
        .frame(height: Size.button)
        .fieldWell(focused: findingFile)
        .padding(.horizontal, Space.s)
    }

    private func fileRows(_ listed: [Review.FileDiff]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(listed) { file in
                        ChangedFileRow(file: file, selected: shownFile?.path == file.path) { show(file) }
                            .contextMenu { fileMenu(file) }
                            .id(file.path)
                    }
                }
                .padding(.horizontal, Space.s)
                .padding(.vertical, Space.xs)
            }
            .onChange(of: selected) { _, path in if let path { proxy.scrollTo(path) } }
        }
        // Five and a half rows: the half one shows there is more.
        .frame(height: min(CGFloat(listed.count) * ChangedFileRow.height + Space.s, ChangedFileRow.height * 5.5 + Space.xs))
    }

    @ViewBuilder private func fileMenu(_ file: Review.FileDiff) -> some View {
        Button("Open in \(Editors.preferred?.name ?? "Editor")") {
            let whole = ((session.git?.root ?? path) as NSString).appendingPathComponent(file.path)
            if session.isOnBrain { ServerLinkOpener.open(whole, from: session) } else { Editors.open(whole) }
        }
        Button("Copy path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(file.path, forType: .string)
        }
    }

    private func show(_ file: Review.FileDiff) {
        selected = file.path
        draftLine = nil
    }

    /// The file before or after the one on show, among those listed. From a file the search hides, on to the first.
    private func neighbor(_ offset: Int, in listed: [Review.FileDiff]) -> Review.FileDiff? {
        guard let index = listed.firstIndex(where: { $0.path == shownFile?.path }) else { return offset > 0 ? listed.first : nil }
        return listed.indices.contains(index + offset) ? listed[index + offset] : nil
    }

    private func step(_ offset: Int) {
        if let file = neighbor(offset, in: listedFiles) { show(file) }
    }

    // MARK: Patch

    private var patchView: some View {
        let file = shownFile
        let lines = shown.flatMap { $0.path == file?.path ? $0.lines : nil } ?? []
        let fileComments = comments.filter { $0.path == file?.path }
        return VStack(spacing: 0) {
            if let file {
                let listed = listedFiles
                DiffFileHeader(path: file.path, added: file.added, removed: file.removed, step: files.count > 1 ? { step($0) } : nil,
                               hasPrevious: neighbor(-1, in: listed) != nil, hasNext: neighbor(1, in: listed) != nil)
            }
            DiffText(identity: (file?.path ?? "") + "\u{0}" + String(describing: scope),
                     lines: lines, sideBySide: sideBySide,
                     commented: Set(fileComments.map(\.line))) { line in startComment(line) }
                .overlay { if lines.isEmpty { noLines(isRead: shown?.path == file?.path) } }
            if !fileComments.isEmpty || draftLine != nil {
                VStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(fileComments) { comment in
                        CommentBubble(line: comment.line, text: comment.text) { comments.removeAll { $0.id == comment.id } }
                    }
                    if let file, let number = draftLine, let line = lines.first(where: { $0.newNumber == number && $0.kind != .removed }) {
                        draft(for: line, file: file)
                    }
                }
                .padding(.vertical, Space.s)
                .background(Tone.surface)
            }
        }
    }

    /// Said rather than left blank: the patch is on its way, or has no lines.
    @ViewBuilder private func noLines(isRead: Bool) -> some View {
        if isRead {
            Text("No lines to show. The file is empty or not text, or only its name or permissions changed.")
                .font(Typeface.callout).foregroundStyle(Tone.muted).multilineTextAlignment(.center)
                .padding(Space.xl)
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("Reading this file's changes")
        }
    }

    @ViewBuilder private func draft(for line: PatchLine, file: Review.FileDiff) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            TextField("Comment for \(session.label)", text: $draftText)
                .textFieldStyle(.plain)
                .font(Typeface.callout)
                .padding(.horizontal, Space.m)
                .frame(minHeight: Size.button)
                .well()
                .onSubmit { addComment(file: file, line: line) }
            HStack(spacing: Space.s) {
                Text("Line \(line.newNumber ?? 0)").font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
                Spacer(minLength: Space.xs)
                Button("Add") { addComment(file: file, line: line) }
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { draftLine = nil }
            }
            .buttonStyle(.secondaryAction)
        }
        .padding(.horizontal, Space.m)
    }

    private func startComment(_ line: PatchLine) {
        guard line.kind != .header, let number = line.newNumber else { return }
        draftLine = number
        draftText = ""
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if !comments.isEmpty {
                Button { sendComments() } label: {
                    Label("Send \(comments.count) comment\(comments.count == 1 ? "" : "s") to \(session.label)", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.primaryAction)
            }
            HStack(spacing: Space.s) {
                if let turn = selectedTurn {
                    Button("Revert files…") { confirmRevert = turn }
                        .buttonStyle(.secondaryAction)
                        .disabled(agentBusy)
                        .help(agentBusy ? "Wait for \(session.label) to finish its turn" : "Put the files \(session.label) changed back to how they were before this turn")
                } else {
                    // The next step once the agent is done, unless comments wait to be sent.
                    Button("Commit…") { committing = true }
                        .buttonStyle(PanelButtonStyle(role: comments.isEmpty && !files.isEmpty && !agentBusy ? .primary : .secondary))
                        .disabled(files.isEmpty || agentBusy)
                        .help(agentBusy ? "Wait for \(session.label) to finish its turn" : "Commit everything in \(session.label)'s folder")
                }
                Menu("More") {
                    Button("Push") { let directory = path; run { Review.push(at: directory) } }
                    Button("Open pull request…") { openPullRequest() }
                    if let base = session.spec.baseBranch, let branch = session.git?.branch, isWorktree {
                        Button("Merge into \(base)") {
                            let root = session.git.map(GitInfo.mainRoot) ?? path
                            let directory = path
                            run { Review.merge(branch: branch, into: base, mainRoot: root, worktree: directory) }
                        }
                    }
                    Divider()
                    if let undo = undoPoint {
                        Button("Undo last revert") { revert(to: undo, label: "how they were before the last revert", fromTurn: nil) }
                    }
                    Button("Open in \(Editors.preferred?.name ?? "Editor")") { if session.isOnBrain { Editors.open(workOf: session) } else { Editors.open(path) } }
                    if isWorktree {
                        Divider()
                        Button("Archive worktree") { store.onArchiveRequest?(session) }
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.secondaryAction)
                .fixedSize()
                Spacer()
                if working { ProgressView().controlSize(.small) }
            }
            .disabled(working)
            if let failure {
                InlineErrorRow(message: failure.message, retry: failure.retry)
            } else if let result {
                Text(result)
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                    .textSelection(.enabled)
                    .lineLimit(6)
                    .help(result)
            }
        }
        .font(Typeface.callout)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .task(id: pane.isShown ? session.turns.count : nil) {
            if pane.isShown { await refreshUndoPoint() }
        }
    }

    @State private var undoPoint: String?

    private func refreshUndoPoint() async {
        let path = self.path, id = session.id.uuidString
        undoPoint = await Task.detached { Checkpoints.undoPoint(at: path, session: id) }.value
    }

    // MARK: Actions

    private func load() async {
        // Only the latest load counts; the one before may stop.
        currentLoad?.cancel()
        currentLoad = nil
        loading = false
        // Opening the inspector loads again.
        guard pane.isShown else { return }
        let reviewScope: Review.Scope
        switch scope {
        case .all: reviewScope = .branch
        case .uncommitted: reviewScope = .uncommitted
        case .turn(let index):
            guard let turn = session.turns.first(where: { $0.index == index }) else {
                scope = .all
                return
            }
            reviewScope = .turn(from: turn.start, to: turn.end)
        }
        let request = ChangesLoad()
        currentLoad = request
        loading = true
        let path = self.path, base = session.spec.baseBranch, whitespace = ignoreWhitespace, wanted = selected
        let loaded = await request.run { request in
            LoadedChanges.read(at: path, base: base, scope: reviewScope, ignoreWhitespace: whitespace, selected: wanted) { request.isCancelled }
        }
        guard currentLoad === request else { return }
        currentLoad = nil
        loading = false
        guard let loaded else { return }
        loadProblem = loaded.problem
        files = loaded.files
        if selected == nil || !files.contains(where: { $0.path == selected }) { selected = files.first?.path }
        // Another file picked meanwhile is read by `showPatch`.
        shown = loaded.shown?.path == selected ? loaded.shown : nil
        loads += 1
    }

    /// Reads the patch of a file just picked. After a load it is there already.
    private func showPatch() async {
        guard let file = shownFile, shown?.path != file.path else { return }
        let path = self.path, whitespace = ignoreWhitespace
        let patch = await Task.detached(priority: .userInitiated) { ShownPatch.read(file, at: path, ignoreWhitespace: whitespace) }.value
        // Another file or a newer load took over.
        guard !Task.isCancelled else { return }
        shown = patch
    }

    private func addComment(file: Review.FileDiff, line: PatchLine) {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let number = line.newNumber else { return }
        // An earlier turn's diff numbers lines as that turn left them; later turns may have moved them.
        var pastTurn: Int?
        if case .turn(let index) = scope, index != session.turns.last?.index { pastTurn = index }
        comments.append(ReviewComment(path: file.path, line: number, code: line.text, text: text, turn: pastTurn))
        draftLine = nil
    }

    private func sendComments() {
        let message = ReviewComment.message(comments)
        failure = nil
        // Not taken, the comments stay here to send again.
        guard let delivery = session.sendFollowUp(message, now: false), delivery.accepted else {
            result = nil
            failure = ("The comments weren't sent: @\(session.label) has exited. Restart it, then try again.", sendComments)
            return
        }
        result = delivery.outcome == .queued ? "Queued for when \(session.label) is free" : "Sent to \(session.label)"
        session.record(.message, "Sent \(comments.count) review comments")
        comments = []
    }

    private func revert(to commit: String, label: String, fromTurn: Int?) {
        working = true
        failure = nil
        store.restoreCheckpoint(session, to: commit, label: label, fromTurn: fromTurn) { outcome in
            working = false
            switch outcome {
            case .success(let restored):
                // The first few by name; the Activity tab's note names them all.
                result = (["Files restored to \(label). Undo it from More."] + [Checkpoints.describe(restored.left, limit: 3)].compactMap { $0 })
                    .joined(separator: " ")
            case .failure(let error):
                result = nil
                failure = ("Couldn't restore the files: " + error.description, { revert(to: commit, label: label, fromTurn: fromTurn) })
            }
            Task {
                await load()
                await refreshUndoPoint()
            }
        }
    }

    private func openPullRequest() {
        let directory = path, base = session.spec.baseBranch, context = session.agentStatus ?? session.summary
        working = true
        failure = nil
        result = "Writing the pull request…"
        Task {
            let (nothing, uncommitted) = await Task.detached {
                (Review.nothingToPropose(at: directory, base: base), Review.uncommittedFiles(at: directory) ?? 0)
            }.value
            if let nothing {
                working = false
                result = nil
                failure = (nothing, { openPullRequest() })
                return
            }
            // Described from what is committed: that is all the pull request will hold.
            let request = await Task.detached { () -> CommitWriter.PullRequest? in
                CommitWriter.pullRequest(diff: Review.committedPatch(at: directory, base: base), context: context, at: directory)
            }.value
            working = false
            let title = request?.title ?? String((context ?? "Changes from \(session.label)").prefix(72))
            let alert = NSAlert()
            alert.messageText = "Open a pull request"
            alert.informativeText = "Pushes the branch and opens the pull request with gh."
                + (uncommitted > 0 ? " \(uncommitted) uncommitted file\(uncommitted == 1 ? "" : "s") won't be in it." : "")
            let field = NSTextField(string: title)
            field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
            alert.accessoryView = field
            alert.addButton(withTitle: "Open pull request")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            // A sheet on Sandtrout's window, not an app-modal box (Design.swift › Presentation).
            presentAlert(alert, in: nil) { response in
                guard response == .alertFirstButtonReturn else { result = nil; return }
                let finalTitle = field.stringValue, body = request?.body ?? "Opened from Sandtrout."
                run { Review.openPullRequest(at: directory, base: base, title: finalTitle, body: body).map { "Opened \($0)" } }
            }
        }
    }

    private func run(_ operation: @escaping @Sendable () -> Result<String, ReviewError>) {
        working = true
        result = nil
        failure = nil
        Task {
            let outcome = await Task.detached { operation() }.value
            working = false
            switch outcome {
            case .success(let text):
                result = text
                session.record(.note, text)
            case .failure(let error):
                failure = (error.description, { run(operation) })
            }
            await load()
            store.refreshReview(session)
        }
    }
}

/// One changed file in the list. Its hover is its own, so moving over the list redraws a row, not the panel.
private struct ChangedFileRow: View {
    let file: Review.FileDiff
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    static let height: CGFloat = 30

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Text((file.path as NSString).lastPathComponent)
                    .font(Typeface.callout)
                    .foregroundStyle(selected ? Tone.text : Tone.muted)
                    .layoutPriority(1)
                Text((file.path as NSString).deletingLastPathComponent)
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.faint)
                    .truncationMode(.head)
                Spacer(minLength: Space.xs)
                DiffCount(added: file.added, removed: file.removed).fixedSize()
            }
            .lineLimit(1)
            .padding(.horizontal, Space.s)
            .frame(height: Self.height)
            .background(selected ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(file.path)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Writes the message (with the agent's help), then commits.
private struct CommitSheet: View {
    @ObservedObject var session: TerminalSession
    let scope: Review.Scope
    let finish: (String?) -> Void
    @State private var draft = CommitDraft()
    @State private var writing = false

    private var agentBusy: Bool { session.state == .working || session.state == .starting || session.state.needsAttention }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            PlaceHeader(title: "Commit changes") { EmptyView() }
            Text("Commits everything in \(shortPath(session.spec.workPath)).")
                .font(Typeface.body)
                .foregroundStyle(Tone.muted)
            TextEditor(text: $draft.message)
                .font(Typeface.code)
                .scrollContentBackground(.hidden)
                .padding(Space.s)
                .frame(minHeight: 120)
                .well()
                .overlay(alignment: .topLeading) {
                    if draft.message.isEmpty && !writing {
                        Text("Message").font(Typeface.code).foregroundStyle(Tone.faint).padding(Space.s + Space.xs)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Commit message")
            if draft.offered != nil {
                HStack(spacing: Space.s) {
                    Text("A draft is ready. What you typed is kept.").font(Typeface.caption).foregroundStyle(Tone.muted)
                    Button("Use draft") { draft.useOffered() }.buttonStyle(.secondaryAction).controlSize(.small)
                }
            }
            if agentBusy {
                Text("\(session.label) is still working. Commit once its turn ends, so half an edit doesn't go in.")
                    .font(Typeface.caption)
                    .foregroundStyle(Palette.attention)
            }
            HStack(spacing: Space.s) {
                Button {
                    write()
                } label: {
                    if writing { ProgressView().controlSize(.small) } else { Label("Write it for me", systemImage: "sparkles") }
                }
                .buttonStyle(.secondaryAction)
                .disabled(writing)
                .help("Writes a draft from the changes, with your own Claude Code or Codex")
                Spacer()
                Button("Cancel") { finish(nil) }
                    .buttonStyle(.secondaryAction)
                    .keyboardShortcut(.cancelAction)
                // ⌘Return, since Return is a new line in the message.
                Button("Commit") { finish(draft.trimmed) }
                    .buttonStyle(.primaryAction)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft.trimmed.isEmpty || agentBusy)
                    .help(agentBusy ? "Wait for \(session.label) to finish its turn" : "Commit (⌘Return)")
            }
        }
        .padding(Space.xl)
        .frame(width: 480)
        .background(Tone.deep)
        .onAppear {
            if draft.message.isEmpty { write() }
        }
    }

    private func write() {
        writing = true
        let path = session.spec.workPath, base = session.spec.baseBranch, scope = self.scope
        let context = session.agentStatus ?? session.summary
        Task {
            let text = await Task.detached {
                CommitWriter.commitMessage(diff: Review.patchText(at: path, base: base, scope: scope), context: context, at: path)
            }.value
            writing = false
            if let text { draft.receive(text) } else if draft.message.isEmpty {
                draft.receive(String((context ?? "Changes from \(session.label)").trimmingCharacters(in: CharacterSet(charactersIn: "› ")).prefix(72)))
            }
        }
    }
}

struct CommentBubble: View {
    let line: Int
    let text: String
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Circle().fill(Tone.text).frame(width: 6, height: 6)
            Text("Line \(line)").font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
            Text(text).font(Typeface.callout).frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: "xmark", help: "Remove comment", action: onDelete)
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.s)
    }
}

/// One rendered line of a unified diff, with its line numbers in the old and new file.
struct PatchLine: Identifiable, Equatable {
    enum Kind {
        case header, added, removed, context
    }
    let id: Int
    let kind: Kind
    let text: String
    let newNumber: Int?
    var oldNumber: Int? = nil

    static func parse(_ patch: String, includeFileHeaders: Bool = false) -> [PatchLine] {
        var result: [PatchLine] = []
        var newLine = 0, oldLine = 0
        // Lines still to come in the current hunk. Inside one, "---", "+++", "diff …" and the
        // like are the file's own lines (a removed YAML "---", an added "++i;"), not headers.
        var oldLeft = 0, newLeft = 0
        for (index, raw) in patch.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(raw)
            // The patch's trailing newline is not a line of the file, but inside a hunk an empty
            // line is a blank context line (git's diff.suppressBlankEmpty).
            if line.isEmpty && !(oldLeft > 0 && newLeft > 0) { continue }
            // Hunk lines start with "+", "-" or " ", so this can only be the next file's header.
            if line.hasPrefix("diff --git ") {
                oldLeft = 0
                newLeft = 0
                if includeFileHeaders {
                    result.append(PatchLine(id: index, kind: .header, text: line, newNumber: nil))
                }
                continue
            }
            let inHunk = oldLeft > 0 || newLeft > 0
            if line.hasPrefix("@@") {
                let lengths = Review.hunkLengths(raw)
                oldLeft = lengths?.old ?? 0
                newLeft = lengths?.new ?? 0
                // @@ -a,b +c,d @@
                let fields = line.split(separator: " ")
                if let plus = fields.first(where: { $0.hasPrefix("+") }),
                   let start = Int(plus.dropFirst().split(separator: ",").first ?? ""), start < Int.max - patch.utf8.count {
                    newLine = start
                }
                if let minus = fields.first(where: { $0.hasPrefix("-") }),
                   let start = Int(minus.dropFirst().split(separator: ",").first ?? ""), start < Int.max - patch.utf8.count {
                    oldLine = start
                }
                result.append(PatchLine(id: index, kind: .header, text: line, newNumber: nil))
            } else if line.hasPrefix("\\") || (!inHunk && (line.hasPrefix("diff ") || line.hasPrefix("index ")
                        || line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("new file") || line.hasPrefix("deleted file"))) {
                continue
            } else if line.hasPrefix("+") {
                result.append(PatchLine(id: index, kind: .added, text: String(line.dropFirst()), newNumber: newLine))
                newLine += 1
                if inHunk { newLeft -= 1 }
            } else if line.hasPrefix("-") {
                result.append(PatchLine(id: index, kind: .removed, text: String(line.dropFirst()), newNumber: nil, oldNumber: oldLine))
                oldLine += 1
                if inHunk { oldLeft -= 1 }
            } else {
                result.append(PatchLine(id: index, kind: .context, text: String(line.dropFirst(min(1, line.count))),
                                        newNumber: newLine, oldNumber: oldLine))
                newLine += 1
                oldLine += 1
                if inHunk { oldLeft -= 1; newLeft -= 1 }
            }
        }
        return result
    }
}

/// A unified diff laid out in two columns: removals on the left, additions on the right, paired
/// up within each block of changes.
struct SplitRow: Identifiable {
    let id: Int
    var header: PatchLine?
    var left: PatchLine?
    var right: PatchLine?

    static func rows(from lines: [PatchLine]) -> [SplitRow] {
        var rows: [SplitRow] = []
        var removed: [PatchLine] = [], added: [PatchLine] = []
        func flush() {
            for index in 0..<max(removed.count, added.count) {
                let left = index < removed.count ? removed[index] : nil
                let right = index < added.count ? added[index] : nil
                rows.append(SplitRow(id: (left ?? right)?.id ?? rows.count, left: left, right: right))
            }
            removed = []
            added = []
        }
        for line in lines {
            switch line.kind {
            case .removed: removed.append(line)
            case .added: added.append(line)
            case .header:
                flush()
                rows.append(SplitRow(id: line.id, header: line))
            case .context:
                flush()
                rows.append(SplitRow(id: line.id, left: line, right: line))
            }
        }
        flush()
        return rows
    }
}

// MARK: - Activity

private struct ActivityView: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    @ObservedObject var sent: SentMessageLog

    var body: some View {
        let sentByThis = sent.entries(for: session.id)
        VStack(spacing: 0) {
            if session.timeline.isEmpty && session.turns.isEmpty && sentByThis.isEmpty {
                EmptyMessage(symbol: "clock", title: "No activity yet",
                             detail: "Prompts, commands, approvals and test results appear here as \(session.label) works.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Space.xl) {
                        let recent = session.timeline.filter { $0.date > session.lastViewedAt }
                        if !recent.isEmpty {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                Label("Since you last looked", systemImage: "clock.arrow.circlepath")
                                    .labelStyle(CompactLabelStyle())
                                    .font(Typeface.caption.weight(.medium))
                                    .foregroundStyle(Tone.muted)
                                    .accessibilityAddTraits(.isHeader)
                                Text(Recap.sentence(for: recent))
                                    .font(Typeface.headline)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(Space.m)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                        }
                        if !sentByThis.isEmpty { SentMessagesSection(entries: sentByThis) }
                        if !session.turns.isEmpty { turns }
                        if !session.timeline.isEmpty { timeline }
                    }
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.s)
                }
            }
            if session.kind.isAgent { FollowUp(session: session) }
        }
    }

    private var turns: some View {
        LazyVStack(alignment: .leading, spacing: Space.xs) {
            SectionHeader("Turns") { Text(String(session.turns.count)).monospacedDigit() }
            ForEach(session.turns.reversed()) { turn in
                TurnRow(turn: turn, session: session, store: store)
            }
            // The row's hover fill reaches past its text, which stays on the panel's margin.
            .padding(.horizontal, -Space.s)
        }
    }

    private var timeline: some View {
        LazyVStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Timeline") { Text(String(session.timeline.count)).monospacedDigit().foregroundStyle(Tone.muted) }
            ForEach(session.timeline.reversed()) { event in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Image(systemName: Recap.symbol(event.kind))
                        .font(Typeface.caption.weight(.medium))
                        .foregroundStyle(Recap.color(event.kind))
                        .frame(width: 18)
                        .accessibilityHidden(true)
                    Text(event.text)
                        .font(Typeface.callout)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .help(event.text)
                    Text(event.date.formatted(date: .omitted, time: .shortened))
                        .font(Typeface.caption.monospacedDigit())
                        .foregroundStyle(Tone.muted)
                        .fixedSize()
                        .help(event.date.formatted())
                }
            }
        }
    }
}

private struct TurnRow: View {
    let turn: Checkpoints.Turn
    let session: TerminalSession
    let store: SessionStore
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.row, style: .continuous) }

    private func showChanges() {
        store.reviewTurn = turn.index
        store.inspectorTab = .changes
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Text(String(turn.index))
                .font(Typeface.micro.monospacedDigit())
                .foregroundStyle(Tone.muted)
                .frame(width: 18, height: 18)
                .background(Tone.surface, in: Circle())
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(turn.prompt).font(Typeface.callout).lineLimit(1)
                Text(turn.end == nil ? "Running" : turn.date.formatted(date: .omitted, time: .shortened))
                    .font(Typeface.caption)
                    .foregroundStyle(turn.end == nil ? Palette.working : Tone.faint)
            }
            Spacer(minLength: Space.xs)
            if hovering || focused {
                Button("Changes", action: showChanges)
                    .buttonStyle(.secondaryAction)
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Space.s)
        .frame(minHeight: Size.button + Space.l)
        .background(hovering || focused ? Tone.surface : .clear, in: shape)
        .contentShape(shape)
        .onHover { hovering = $0 }
        .focusable(interactions: .activate)
        .focused($focused)
        .focusEffectDisabled()
        .overlay(shape.strokeBorder(focused ? Tone.focus : .clear))
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            showChanges()
            return .handled
        }
        .help(turn.prompt)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Changes", showChanges)
    }
}

/// Return keeps its usual queue behavior. Sending now asks the CLI to take input
/// immediately, but the CLI still decides when the agent will act on it.
struct FollowUp: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject private var message: InspectorMessage
    @FocusState private var focused: Bool
    @State private var notice: String?
    @State private var waitingForID: String?
    @State private var queueExpanded = true

    init(session: TerminalSession) {
        self.session = session
        self.message = session.inspectorMessage
    }

    private var busy: Bool { session.state == .working || session.state == .starting }
    private var blank: Bool { message.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if !session.queue.isEmpty { queue }
            if let pending = message.interrupted { interruptedSend(pending) }
            VStack(alignment: .leading, spacing: Space.m) {
                TextField("Message @\(session.label)…", text: $message.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Typeface.body)
                    .lineLimit(1...5)
                    .focused($focused)
                    .accessibilityLabel("Message @\(session.label)")
                    .onSubmit { send(now: false) }
                controls
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s + Space.xxs)
            .fieldWell(focused: focused)
            .acceptsAttachments($message.draft, for: session)
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                feedback
                if !blank {
                    Spacer(minLength: 0)
                    Button {
                        notice = ScheduledTasksController.shared.reviewGoal(from: message.draft)
                    } label: {
                        Label("Draft goal…", systemImage: "clock.badge.plus")
                            .labelStyle(CompactLabelStyle()).font(Typeface.caption.weight(.medium))
                            .foregroundStyle(Tone.text).fixedSize()
                    }
                    .buttonStyle(.plain)
                    .help("Copies only this unsent text into a draft in Scheduled tasks, on this Mac")
                    .accessibilityLabel("Review this message as a scheduled goal")
                }
            }
        }
        .padding(Space.m)
        .onChange(of: session.id) { _, _ in
            queueExpanded = true
            notice = nil
            waitingForID = nil
        }
        .onChange(of: session.queue.isEmpty) { _, empty in if empty { queueExpanded = true } }
        .onChange(of: session.state) { _, _ in notice = nil }
        .onChange(of: message.draft) { _, draft in if !draft.isEmpty { notice = nil } }
    }

    private var controls: some View {
        HStack(spacing: Space.xs) {
            if session.state == .working {
                Button("Stop") {
                    notice = session.requestTurnStop() ? "Stop requested" : "Couldn't stop it safely. Stop it in its terminal."
                }
                .buttonStyle(.secondaryAction)
                .help("Stops this turn by sending Escape. Queued messages stay queued.")
                .accessibilityLabel("Stop current turn")
            }
            Spacer(minLength: 0)
            if busy {
                Button { send(now: false) } label: {
                    HStack(spacing: Space.xs) {
                        Text("After turn")
                        Image(systemName: "return").font(Typeface.micro)
                    }
                }
                .buttonStyle(.secondaryAction)
                .help("Queue for the next turn (Return)")
                .accessibilityLabel("Queue for the next turn")
                .disabled(blank)
            }
            Button { send(now: busy) } label: {
                HStack(spacing: Space.xs) {
                    Text(busy ? "Send now" : "Send")
                    Image(systemName: "arrow.up").font(Typeface.caption.weight(.bold))
                }
            }
            .buttonStyle(.primaryAction)
            .disabled(blank)
            .keyboardShortcut(focused && busy ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .accessibilityLabel(busy ? "Send now" : "Send")
            .help(busy ? "Send now (⌘Return): it goes in as soon as the maker can take it. The maker may finish its current step first." : "Send (Return)")
        }
    }

    @ViewBuilder private var feedback: some View {
        if let notice {
            Text(notice).font(Typeface.caption).foregroundStyle(Tone.muted)
        } else if let waitingForID, session.queue.contains(where: { $0.id == waitingForID }) {
            Text(Self.stillQueued(session, waitingForID))
                .font(Typeface.caption).foregroundStyle(Tone.muted)
        } else if blank, let receipt = message.receipt, receipt.id != message.interrupted?.id {
            let waitingToSteer = session.queue.contains { $0.id == receipt.id && $0.steers }
            let line = Self.feedback(for: receipt.outcome, waitingToSteer: waitingToSteer)
            Label(line.text, systemImage: line.symbol)
                .labelStyle(CompactLabelStyle())
                .font(Typeface.caption)
                .foregroundStyle(line.tint)
                .fixedSize(horizontal: false, vertical: true)
                .help(receipt.outcome.failure ?? line.text)
        } else if busy {
            Text("↵  After turn     ⌘↵  Send now")
                .font(Typeface.caption).foregroundStyle(Tone.muted)
                .accessibilityLabel("Return queues a message. Command Return sends now.")
        }
    }

    static func feedback(for outcome: MessageOutcome, waitingToSteer: Bool = false) -> (text: String, symbol: String, tint: Color) {
        switch outcome {
        case .queued: return (waitingToSteer ? "Waiting until the maker can take it" : "Queued until the maker is ready", "clock", Tone.muted)
        case .stillWaiting(.working): return ("Queued · the maker is still working", "clock", Tone.muted)
        case .stillWaiting(.blocked(let why)): return ("Not delivered yet: \(why)", "clock", Palette.attention)
        case .channelUnconfirmed: return ("Waiting for confirmation", "ellipsis.circle", Palette.working)
        case .uncertain: return ("Delivery unknown · check before resending", "questionmark.circle", Palette.attention)
        case .delivered: return ("Delivered · the maker may finish its step first", "checkmark", Palette.working)
        case .seen: return ("Read by the maker", "checkmark.circle", Palette.running)
        case .dropped: return ("Removed from queue", "minus.circle", Tone.muted)
        case .targetGone: return ("Maker closed before delivery", "exclamationmark.circle", Palette.failed)
        case .expired, .refused: return ("Message not delivered", "exclamationmark.circle", Palette.failed)
        }
    }

    /// Why Send now didn't.
    @MainActor private static func stillQueued(_ session: TerminalSession, _ id: String) -> String {
        guard let entry = session.queue.first(where: { $0.id == id }), case .blocked(let why) = session.whyWaiting(entry) else {
            return "Still queued. It goes in as soon as the prompt is free."
        }
        return "Still queued: \(why)."
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Button { queueExpanded.toggle() } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: queueExpanded ? "chevron.down" : "chevron.right").font(Typeface.micro)
                    Text("\(session.queue.count) queued").font(Typeface.caption.weight(.semibold))
                    if !queueExpanded, let first = session.queue.first {
                        Text(queuedText(first)).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Tone.muted)
                .frame(minHeight: Size.iconButton)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(queueExpanded ? "Collapse" : "Expand") queue, \(session.queue.count) messages")
            if queueExpanded {
                if session.queue.count > 3 {
                    ScrollView { queuedRows }.frame(height: Size.barHeight * 3)
                } else {
                    queuedRows
                }
            }
        }
    }

    private func queuedText(_ message: AgentMessage) -> String {
        session.isPhoneRequest(message) ? "Open Remote Control on this maker" : message.text
    }

    private var queuedRows: some View {
        VStack(spacing: Space.xs) {
            ForEach(session.queue) { entry in
                HStack(spacing: Space.xs) {
                    Group {
                        if let sender = entry.sender {
                            Text("@\(sender)  ").foregroundColor(Tone.muted).fontWeight(.medium) + Text(entry.text)
                        } else {
                            Text(queuedText(entry))
                        }
                    }
                    .font(Typeface.callout).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading).help(queuedText(entry))
                    if !session.isPhoneRequest(entry) {
                        IconButton(symbol: "arrow.up.circle", help: "Send now") {
                            guard let index = session.queue.firstIndex(where: { $0.id == entry.id }) else { return }
                            session.sendQueuedNow(at: index)
                            notice = nil
                            waitingForID = entry.id
                        }
                    }
                    if entry.from == nil, !session.isPhoneRequest(entry), message.draft.isEmpty {
                        IconButton(symbol: "pencil", help: "Edit: take it back into the message field") {
                            guard let index = session.queue.firstIndex(where: { $0.id == entry.id }) else { return }
                            if session.editQueued(at: index) { focused = true }
                            notice = nil
                        }
                    }
                    IconButton(symbol: "xmark", help: "Remove from queue") {
                        guard let index = session.queue.firstIndex(where: { $0.id == entry.id }) else { return }
                        session.removeQueued(at: index)
                        notice = nil
                    }
                }
            }
        }
    }

    private func interruptedSend(_ pending: AgentMessage) -> some View {
        let same = session.stillAccepts(pending)
        let changed = message.interruptedFailure != nil
        return VStack(alignment: .leading, spacing: Space.xs) {
            if message.interruptedCount > 1 {
                Text("\(message.interruptedCount) messages to review")
                    .font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.text)
            }
            Text(changed ? "Not sent, because the conversation changed." : "It isn't certain that this arrived. Check the chat before you send it again.")
                .font(Typeface.caption).foregroundStyle(Palette.attention)
                .fixedSize(horizontal: false, vertical: true)
            if same {
                Text(pending.text)
                    .font(Typeface.callout).foregroundStyle(Tone.text)
                    .lineLimit(2).textSelection(.enabled)
            }
            HStack(spacing: Space.s) {
                if same {
                    Button("Review text") {
                        guard session.stillAccepts(pending), message.interrupted?.id == pending.id else { return }
                        message.recoverDraft()
                        focused = true
                    }
                    .buttonStyle(.secondaryAction)
                    .disabled(!message.draft.isEmpty)
                    .help(message.draft.isEmpty ? "Restore the text without sending" : "Finish your current draft first")
                } else {
                    Button("Copy text") {
                        guard message.interrupted?.id == pending.id else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pending.text, forType: .string)
                    }
                    .buttonStyle(.secondaryAction)
                    if changed {
                        Button("Resend") {
                            notice = session.resendInterrupted(pending.id) ? nil : "Not sent. Check the terminal and try again."
                        }
                        .buttonStyle(.secondaryAction)
                        .help("Send it to the conversation that is open now")
                    }
                }
                Button("Dismiss") { message.dismissInterrupted(pending.id) }
                    .buttonStyle(.plain).font(Typeface.callout).foregroundStyle(Tone.muted)
            }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .needsYou(true)
    }

    private func send(now: Bool) {
        guard !blank else { return }
        waitingForID = nil
        notice = session.sendInspectorMessage(now: now) ? nil : "Not sent. Check the terminal and try again."
    }
}

enum Recap {
    /// "6 edits, 2 commands, tests passed, finished: Added refresh rotation."
    static func sentence(for events: [TimelineEvent]) -> String {
        var parts: [String] = []
        let edits = events.filter { $0.kind == .edit }.count
        let tools = events.filter { $0.kind == .tool }.count
        if edits > 0 { parts.append("\(edits) edit\(edits == 1 ? "" : "s")") }
        if tools > 0 { parts.append("\(tools) command\(tools == 1 ? "" : "s")") }
        if let test = events.last(where: { $0.kind == .test }) { parts.append(test.text.lowercased().hasPrefix("tests passed") ? "tests passed" : "tests failing") }
        let approvals = events.filter { $0.kind == .approval }.count
        if approvals > 0 { parts.append("\(approvals) approval\(approvals == 1 ? "" : "s")") }
        if let failure = events.last(where: { $0.kind == .failure }) { parts.append("failed: \(failure.text)") }
        if let done = events.last(where: { $0.kind == .done }) { parts.append("finished: \(done.text)") }
        return parts.isEmpty ? "No activity." : parts.joined(separator: ", ").capitalizedFirst + "."
    }

    static func symbol(_ kind: TimelineEvent.Kind) -> String {
        switch kind {
        case .prompt: return "text.bubble"
        case .tool: return "terminal"
        case .edit: return "pencil"
        case .approval: return "hand.raised"
        case .test: return "checkmark.diamond"
        case .done: return "flag.checkered"
        case .failure: return "exclamationmark.triangle"
        case .message: return "paperplane"
        case .note: return "info.circle"
        }
    }

    static func color(_ kind: TimelineEvent.Kind) -> Color {
        switch kind {
        case .approval: return Palette.attention
        case .failure: return Palette.failed
        case .done, .test: return Palette.running
        case .prompt, .message: return Palette.working
        default: return Tone.muted
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Info

private struct InfoView: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    @State private var copiedResume = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l + Space.xs) {
                if session.kind == .claude, !session.isChromeHelper, session.phoneHandoff != nil {
                    section("Phone request") {
                        PhoneHandoffAction(session: session).id(session.id)
                            .padding(.horizontal, -Space.s)
                    }
                }
                section(session.kind == .browser ? "Browser" : session.kind.isAgent ? "Maker" : "Terminal") {
                    pair(("Kind", session.kind.displayName), ("Status", session.statusWord + (session.state.detail.map { " · " + $0 } ?? "")))
                    if session.kind == .browser {
                        row("Page", session.spec.url ?? "New tab", mono: true)
                        if let owner = session.spec.owner.flatMap({ id in store.sessions.first { $0.id == id } }) {
                            row("Maker", owner.label, mono: true)
                        }
                    } else {
                        row("Folder", abbreviateHome(session.spec.workPath), mono: true)
                    }
                    pair((session.git?.branch).map { (label: "Branch", value: $0) }, session.spec.baseBranch.map { (label: "Base", value: $0) }, mono: true)
                    if let options = session.spec.options?.summary { row("Launched", options) }
                    if let port = session.spec.port, store.sessions.contains(where: { $0.kind == .server && $0.spec.port == port }) {
                        row("Dev server", "localhost:\(port)", mono: true)
                    }
                }
                let tasks = session.tasks
                if tasks.total > 0 {
                    section("Tasks", trailing: "\(tasks.done) of \(tasks.total)") {
                        Meter(fraction: Double(tasks.done) / Double(tasks.total))
                            .padding(.bottom, Space.xxs)
                        ForEach(tasks.order, id: \.self) { id in
                            let done = tasks.completed.contains(id)
                            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                    .font(Typeface.caption)
                                    .foregroundStyle(done ? Palette.running : Tone.faint)
                                Text(tasks.subjects[id] ?? "Task")
                                    .foregroundStyle(done ? Tone.faint : Tone.text)
                                    .strikethrough(done, color: Tone.faint)
                            }
                        }
                    }
                }
                if let facts = session.brainFacts { BrainFactsSection(facts: facts) }
                if session.kind.isAgent {
                    section("Usage") {
                        pair(session.modelInUse.map { (label: "Model", value: $0) }, costWords.map { (label: "Cost", value: $0) })
                        ResourceRow(steward: .shared, sessionID: session.id)
                        if let context = session.usage.contextPercent {
                            HStack(spacing: Space.s) {
                                Text("Context").foregroundStyle(Tone.muted).frame(width: InspectorTab.labelWidth, alignment: .leading)
                                Meter(fraction: context / 100, warning: 0.9)
                                Text(percentText(context)).monospacedDigit()
                                    .foregroundStyle(context >= 90 ? Palette.attention : Tone.muted)
                                    .frame(width: 34, alignment: .trailing)
                            }
                        }
                        if let facts = session.brainFacts {
                            ForEach(Array(facts.limits.enumerated()), id: \.offset) { _, limit in row(limit.name, limit.words()) }
                            if !facts.limits.isEmpty { row("", RateLimits(readAt: facts.limitsAt).age()) }
                        } else if let limits = session.usage.limits { row("Limits", limitsText(limits)) }
                        if let evidence = session.testEvidence {
                            row("Tests", evidence.summary + (session.isOnBrain ? " · \(elapsed(since: evidence.date)) ago" : ""))
                        }
                        if session.usage == UsageSnapshot(), session.testEvidence == nil {
                            Text("Shows after the first turn.").foregroundStyle(Tone.faint)
                        }
                    }
                }
                if session.kind.isAgent {
                    TeamBoardSection(session: session, store: store)
                    RememberedApprovalsSection(session: session, store: store)
                }
                section("Actions") {
                    VStack(spacing: 0) {
                        if session.kind != .browser {
                            ActionRow(symbol: "arrow.up.forward.app", title: "Open in \(Editors.preferred?.name ?? "Editor")", detail: "⌥⌘O") {
                                Editors.open(workOf: session)
                            }
                        }
                        // A folder on the server isn't in this Mac's Finder.
                        if !session.isOnBrain {
                            ActionRow(symbol: "folder", title: "Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.spec.workPath)])
                            }
                        }
                        if let id = session.spec.agentSessionId {
                            ActionRow(symbol: copiedResume ? "checkmark" : "doc.on.doc",
                                      title: copiedResume ? "Copied" : "Copy resume command",
                                      detail: String(id.prefix(8))) {
                                let command = session.kind.adapter?.resumeCommand(id) ?? id
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                                copiedResume = true
                            }
                            .help(id)
                            if session.kind == .claude {
                                ActionRow(symbol: "arrow.triangle.branch", title: "Fork conversation") { _ = store.fork(session) }
                                    .help("Start a new maker from this point in the conversation")
                                if !session.isChromeHelper && session.phoneHandoff == nil {
                                    PhoneHandoffAction(session: session).id(session.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, -Space.s)
                }
                SandtroutHealthSection(steward: .shared, store: store)
            }
            .padding(.horizontal, Space.l)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
            .font(Typeface.callout)
        }
        .task(id: copiedResume) {
            guard copiedResume else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedResume = false
        }
    }

    private func section<Content: View>(_ title: String, trailing: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
            SectionHeader(title) { if let trailing { Text(trailing) } }
            content()
        }
    }

    private func limitsText(_ limits: RateLimits) -> String {
        [limits.fiveHourPercent.map { "5h \(percentText($0))" }, limits.sevenDayPercent.map { "week \(percentText($0))" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private typealias Fact = (label: String, value: String)

    private var costWords: String? {
        if let cost = session.usage.costUSD { return String(format: "$%.2f", cost) }
        return session.brainFacts?.hidesCost == true ? "\(session.kind.displayName) doesn't tell" : nil
    }

    /// Two short facts beside each other where both fit whole, else below each other.
    @ViewBuilder private func pair(_ first: Fact?, _ second: Fact?, mono: Bool = false) -> some View {
        if let first, let second {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.l) {
                    fact(first, mono: mono, labelWidth: InspectorTab.labelWidth).frame(minWidth: Self.column, alignment: .leading)
                    fact(second, mono: mono, labelWidth: nil)
                }
                VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
                    row(first.label, first.value, mono: mono)
                    row(second.label, second.value, mono: mono)
                }
            }
        } else if let only = first ?? second {
            row(only.label, only.value, mono: mono)
        }
    }

    /// Where the second of two facts begins, unless the first is longer.
    private static let column: CGFloat = 156

    private func fact(_ fact: Fact, mono: Bool, labelWidth: CGFloat?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(fact.label).foregroundStyle(Tone.muted).frame(width: labelWidth, alignment: .leading)
            Text(fact.value).font(mono ? Typeface.codeSmall : Typeface.callout).textSelection(.enabled).help(fact.value)
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func row(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(label).foregroundStyle(Tone.muted).frame(width: InspectorTab.labelWidth, alignment: .leading)
            Text(value)
                .font(mono ? Typeface.codeSmall : Typeface.callout)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
            Spacer(minLength: 0)
        }
    }
}
