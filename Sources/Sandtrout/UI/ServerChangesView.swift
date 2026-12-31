import SwiftUI

/// The Changes tab of an agent the server's service runs: its files are read there, one question for
/// the list and one for each patch. What was read stays on screen, with its time, when the server
/// can't be reached.
struct ServerChangesView: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    @ObservedObject var pane: InspectorPane
    @AppStorage("diffSideBySide") private var sideBySide = false
    @State private var uncommittedOnly = false
    @State private var changes: BrainChanges?
    @State private var readAt: Date?
    @State private var hasRepository = true
    @State private var loading = false
    /// Why the last reading failed. What was read before stays.
    @State private var problem: String?
    @State private var selected: String?
    /// Narrows a long list of files.
    @State private var fileQuery = ""
    @FocusState private var findingFile: Bool
    @State private var patch: ShownPatch?
    @State private var draftLine: Int?
    @State private var draftText = ""
    @FocusState private var isDrafting: Bool
    @State private var result: String?
    @State private var failure: String?

    /// `changes` is there from the start only in a preview.
    init(session: TerminalSession, store: SessionStore, pane: InspectorPane, changes: BrainChanges? = nil, readAt: Date? = nil) {
        (self.session, self.store, self.pane) = (session, store, pane)
        _changes = State(initialValue: changes)
        _readAt = State(initialValue: readAt)
        _patch = State(initialValue: changes?.files.first.map { ShownPatch(path: $0.path, lines: Self.lines(of: changes?.patch)) })
    }

    private var file: BrainChanges.File? { changes?.files.first { $0.path == selected } ?? changes?.files.first }
    private var comments: [ReviewComment] { session.reviewComments }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if let changes, !changes.files.isEmpty {
                if let problem { InlineErrorRow(message: problem, retry: reload).padding(.horizontal, Space.s) }
                fileList(changes)
                Hairline()
                patchView
            } else {
                empty
            }
            Hairline()
            footer
        }
        .task(id: loadKey) { if loadKey != nil { await load() } }
        .task(id: PatchKey(path: file?.path, readAt: readAt)) { await showPatch() }
        .onAppear {
            session.readyForReview = false
            session.hasUnreviewedWork = false
        }
    }

    @ViewBuilder private var empty: some View {
        if loading && changes == nil {
            EmptyMessage(symbol: "hourglass", title: "Reading changes…", detail: "")
        } else if let problem {
            VStack(spacing: Space.s) {
                EmptyMessage(symbol: "exclamationmark.triangle", title: "Changes unavailable", detail: problem)
                Button("Try again", action: reload).buttonStyle(.secondaryAction)
                    .padding(.bottom, Space.l)
            }
        } else if !hasRepository {
            EmptyMessage(symbol: "folder", title: "No Git repository",
                         detail: "Sandtrout shows changes against Git, and \(shortPath(session.spec.cwd)) on your server has no repository with commits.")
        } else {
            EmptyMessage(symbol: "checkmark.circle", title: uncommittedOnly ? "Nothing uncommitted" : "No changes",
                         detail: "Changes \(session.label) makes on your server appear here. Double-click a line, or press C on it, to leave a comment.")
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: Space.s) {
            Menu {
                Picker("Changes", selection: $uncommittedOnly) {
                    Text("All changes").tag(false)
                    Text("Uncommitted").tag(true)
                }
                .pickerStyle(.inline)
            } label: {
                Text(uncommittedOnly ? "Uncommitted" : "All changes").font(Typeface.callout.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Which changes to show")
            if let changes, changes.fileCount > 0 {
                Text("\(changes.fileCount) file\(changes.fileCount == 1 ? "" : "s")").font(Typeface.caption).foregroundStyle(Tone.faint)
                DiffCount(added: changes.added, removed: changes.removed)
            }
            Spacer(minLength: Space.xs)
            if loading { ProgressView().controlSize(.mini) }
            Menu {
                Toggle("Side by side", isOn: $sideBySide)
                Divider()
                Button("Refresh", action: reload)
            } label: {
                Image(systemName: "slider.horizontal.3").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("View options")
            .accessibilityLabel("View options")
        }
        .padding(.horizontal, Space.m)
        .frame(height: Size.barHeight + Space.xs)
    }

    // MARK: Files

    /// From this many files on, finding one by name is quicker than reading the list.
    private static let manyFiles = 8

    private var listedFiles: [BrainChanges.File] {
        let files = changes?.files ?? []
        guard files.count > Self.manyFiles, !fileQuery.isEmpty else { return files }
        return files.filter { $0.path.localizedCaseInsensitiveContains(fileQuery) }
    }

    @ViewBuilder private func fileList(_ changes: BrainChanges) -> some View {
        let listed = listedFiles
        if changes.files.count > Self.manyFiles { fileSearch(listed) }
        if listed.isEmpty {
            Text("No changed file matches “\(fileQuery)”.")
                .font(Typeface.caption).foregroundStyle(Tone.muted).frame(maxWidth: .infinity, minHeight: Size.button * 2)
        } else {
            fileRows(listed, notListed: changes.fileCount - changes.files.count)
        }
    }

    private func fileRows(_ listed: [BrainChanges.File], notListed: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(listed) { fileRow($0).id($0.path) }
                    if notListed > 0 {
                        Text("\(notListed) more not listed")
                            .font(Typeface.caption).foregroundStyle(Tone.faint).frame(height: Size.button)
                    }
                }
                .padding(Space.xs)
            }
            .onChange(of: selected) { _, path in if let path { proxy.scrollTo(path) } }
        }
        .frame(height: min(CGFloat(listed.count + (notListed > 0 ? 1 : 0)) * Size.button + Space.s, 160))
    }

    private func fileSearch(_ listed: [BrainChanges.File]) -> some View {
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

    private func show(_ row: BrainChanges.File) { (selected, draftLine) = (row.path, nil) }

    private func neighbor(_ offset: Int, in listed: [BrainChanges.File]) -> BrainChanges.File? {
        guard let index = listed.firstIndex(where: { $0.path == file?.path }) else { return offset > 0 ? listed.first : nil }
        return listed.indices.contains(index + offset) ? listed[index + offset] : nil
    }

    private func step(_ offset: Int) {
        if let next = neighbor(offset, in: listedFiles) { show(next) }
    }

    private func fileRow(_ row: BrainChanges.File) -> some View {
        let isShown = file?.path == row.path, name = BrainWords.clean(row.path) as NSString
        return Button { show(row) } label: {
            HStack(spacing: Space.s) {
                Text(name.lastPathComponent).font(Typeface.callout).foregroundStyle(isShown ? Tone.text : Tone.muted)
                Text(name.deletingLastPathComponent).font(Typeface.caption).foregroundStyle(Tone.faint).truncationMode(.head)
                Spacer(minLength: Space.xs)
                if row.isNew {
                    Text("New").font(Typeface.caption).foregroundStyle(Palette.running)
                } else {
                    DiffCount(added: row.added ?? 0, removed: row.removed ?? 0)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Space.s)
            .frame(height: Size.button)
            .modifier(FileRowFill(isShown: isShown))
        }
        .buttonStyle(.plain)
        .help(name as String)
        .contextMenu {
            Button("Open") {
                if let folder = changes?.folder { ServerLinkOpener.open((folder as NSString).appendingPathComponent(row.path), from: session) }
            }
            Button("Copy path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.path, forType: .string)
            }
        }
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }

    // MARK: Patch

    private var patchView: some View {
        let lines = patch.flatMap { $0.path == file?.path ? $0.lines : nil } ?? []
        let own = comments.filter { $0.path == file?.path }
        return VStack(spacing: 0) {
            if let file {
                let listed = listedFiles
                DiffFileHeader(path: BrainWords.clean(file.path), added: file.added, removed: file.removed,
                               step: listed.count > 1 ? { step($0) } : nil,
                               hasPrevious: neighbor(-1, in: listed) != nil, hasNext: neighbor(1, in: listed) != nil)
            }
            DiffText(identity: (file?.path ?? "") + "\u{0}\(uncommittedOnly)", lines: lines, sideBySide: sideBySide,
                     commented: Set(own.map(\.line))) { startComment($0) }
            if !own.isEmpty || draftLine != nil {
                Hairline()
                VStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(own) { comment in
                        CommentBubble(line: comment.line, text: comment.text) { session.reviewComments.removeAll { $0.id == comment.id } }
                    }
                    if let file, let number = draftLine, let line = lines.first(where: { $0.newNumber == number && $0.kind != .removed }) {
                        draft(for: line, in: file)
                    }
                }
                .padding(.vertical, Space.s)
            }
        }
    }

    private func draft(for line: PatchLine, in file: BrainChanges.File) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Text("Line \(line.newNumber ?? 0)").font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.faint)
                TextField("Comment for \(session.label)", text: $draftText)
                    .textFieldStyle(.plain)
                    .font(Typeface.callout)
                    .focused($isDrafting)
                    .onSubmit { addComment(line, in: file) }
                    .padding(.horizontal, Space.s)
                    .frame(minHeight: Size.button)
                    .fieldWell(focused: isDrafting)
            }
            HStack(spacing: Space.s) {
                Button("Add") { addComment(line, in: file) }
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { draftLine = nil }
            }
            .buttonStyle(.secondaryAction)
        }
        .padding(.horizontal, Space.s)
    }

    private func startComment(_ line: PatchLine) {
        guard line.kind != .header, let number = line.newNumber else { return }
        (draftLine, draftText) = (number, "")
    }

    private func addComment(_ line: PatchLine, in file: BrainChanges.File) {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let number = line.newNumber else { return }
        session.reviewComments.append(ReviewComment(path: file.path, line: number, code: line.text, text: text))
        draftLine = nil
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if !comments.isEmpty {
                Button(action: sendComments) {
                    Label("Send \(comments.count) comment\(comments.count == 1 ? "" : "s") to \(session.label)", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.primaryAction)
                .disabled(store.brain?.session.isLive != true)
                .help(store.brain?.session.isLive == true ? "" : "Your server can't be reached now. The comments stay here.")
            }
            if let failure { InlineErrorRow(message: failure, retry: sendComments) } else if let result {
                Text(result).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
            if let changes, !uncommittedOnly, !changes.commits.isEmpty { CommitList(changes: changes) }
            HStack(spacing: Space.s) {
                if let changes { Text(Self.where(changes)).lineLimit(1).truncationMode(.middle) }
                Spacer(minLength: Space.xs)
                if let readAt { Text("Read \(readAt.formatted(date: .omitted, time: .shortened))").fixedSize() }
            }
            .font(Typeface.caption).foregroundStyle(Tone.faint)
        }
        .padding(Space.m)
    }

    /// "feature/x · 2 uncommitted · 1 unpushed". What nobody could read isn't said.
    static func `where`(_ changes: BrainChanges) -> String {
        let counts = [(changes.uncommitted, "uncommitted"), (changes.unpushed, "unpushed")]
            .compactMap { number, word in number.flatMap { $0 > 0 ? "\($0) \(word)" : nil } }
        return ([changes.branch.map(BrainWords.clean) ?? "no branch (at \(changes.head))"] + counts).joined(separator: " · ")
    }

    // MARK: Reading

    private struct LoadKey: Equatable {
        let uncommittedOnly: Bool
        /// A reading for the card means that something may be new here too.
        let work: Date?
        let isLive: Bool
    }

    private struct PatchKey: Equatable {
        let path: String?
        let readAt: Date?
    }

    /// Nil while collapsed, where nothing is read.
    private var loadKey: LoadKey? {
        pane.isShown ? LoadKey(uncommittedOnly: uncommittedOnly, work: session.serverWork?.readAt, isLive: session.silence == nil) : nil
    }

    private func reload() { Task { await load() } }

    private func ended(_ sentence: String) -> String { sentence.hasSuffix(".") ? sentence : sentence + "." }

    private func load() async {
        guard let agent = session.spec.brain?.agent, let brain = store.brain else {
            if changes == nil { problem = "The service on your server is off, so its makers' files can't be read." }
            return
        }
        let wanted = uncommittedOnly
        loading = true
        let answer = await brain.read(.changes(agent: agent, uncommittedOnly: wanted, patch: false, paths: []))
        // Another choice took over, and shows its own.
        guard !Task.isCancelled, wanted == uncommittedOnly else { return }
        loading = false
        switch answer {
        case .gave(let json):
            hasRepository = json["changes"] != .null
            (changes, readAt) = (BrainChanges(json["changes"]), Date())
            problem = hasRepository && changes == nil ? "The service's answer made no sense. It may be another version than this app." : nil
        case .refused(let why): problem = BrainWords.clean(why)
        case .unreachable:
            problem = ended(BrainWords.unreachable(brain.status)) + (readAt.map { " Below is what was there at \($0.formatted(date: .omitted, time: .shortened))." } ?? "")
        }
    }

    private func showPatch() async {
        guard let path = file?.path, let agent = session.spec.brain?.agent, let brain = store.brain else { return }
        let answer = await brain.read(.changes(agent: agent, uncommittedOnly: uncommittedOnly, patch: true, paths: [path]))
        guard !Task.isCancelled, path == file?.path else { return }
        switch answer {
        case .gave(let json): patch = ShownPatch(path: path, lines: Self.lines(of: BrainChanges(json["changes"])?.patch))
        case .refused(let why): patch = .note(BrainWords.clean(why), for: path)
        case .unreachable: if patch?.path != path { patch = .note("Your server can't be reached now, so this file's changes can't be read.", for: path) }
        }
    }

    /// The service ends a patch that is too long with a line of its own, which is no line of the file.
    static func lines(of patch: String?) -> [PatchLine] {
        guard let patch, !patch.isEmpty else { return [PatchLine(id: 0, kind: .header, text: "No lines to show: the file is binary or only its rights changed.", newNumber: nil)] }
        let rows = patch.components(separatedBy: "\n")
        let end = rows.lastIndex { $0.hasPrefix("… ") }
        let read = PatchLine.parse(rows[..<(end ?? rows.count)].joined(separator: "\n"))
        return read + (end.map { [PatchLine(id: rows.count, kind: .header, text: rows[$0], newNumber: nil)] } ?? [])
    }

    private func sendComments() {
        failure = nil
        guard let delivery = session.sendFollowUp(ReviewComment.message(comments), now: false), delivery.accepted else {
            result = nil
            failure = "The comments weren't sent, and stay here to send again."
            return
        }
        result = delivery.outcome == .queued ? "Queued for when \(session.label) is free" : "Sent to \(session.label)"
        session.record(.message, "Sent \(comments.count) review comments")
        session.reviewComments = []
    }
}

private extension ShownPatch {
    static func note(_ text: String, for path: String) -> ShownPatch {
        ShownPatch(path: path, lines: [PatchLine(id: 0, kind: .header, text: text, newNumber: nil)])
    }
}

private struct CommitList: View {
    let changes: BrainChanges

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: Space.xxs) {
                ForEach(Array(changes.commits.enumerated()), id: \.offset) { _, commit in
                    Text(BrainWords.clean(commit)).font(Typeface.codeSmall).lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                }
                if changes.hasMoreCommits { Text("and more").foregroundStyle(Tone.faint) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(changes.hasMoreCommits ? "More than \(changes.commits.count) commits" : "\(changes.commits.count) commit\(changes.commits.count == 1 ? "" : "s")")
        }
        .font(Typeface.caption)
        .foregroundStyle(Tone.muted)
    }
}

// MARK: - The Info tab

/// What an agent of the service waits for, what it said it did, and its account's limits.
struct BrainFactsSection: View {
    let facts: BrainFacts

    var body: some View {
        if !facts.waitsFor.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                SectionHeader("Waiting for") { EmptyView() }
                Text("Its turn is over. It goes on when these end.").font(Typeface.caption).foregroundStyle(Tone.muted)
                ForEach(Array(facts.waitsFor.enumerated()), id: \.offset) { _, what in
                    Text(what).font(Typeface.codeSmall).lineLimit(2).textSelection(.enabled).help(what)
                }
            }
        }
        if let result = facts.result {
            VStack(alignment: .leading, spacing: Space.xs) {
                SectionHeader("Its result") { if let at = result.at { Text(at.formatted(date: .omitted, time: .shortened)) } }
                Text(Self.title(result.status)).font(Typeface.callout.weight(.medium)).foregroundStyle(result.status == .done ? Palette.running : Palette.attention)
                Text(BrainWords.clean(result.summary)).font(Typeface.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let tests = result.tests { Text("Tests: " + BrainWords.clean(tests)).font(Typeface.caption).foregroundStyle(Tone.muted) }
            }
        }
    }

    static func title(_ status: BrainResult.Status) -> String {
        switch status {
        case .done: return "Done"
        case .blocked: return "Blocked"
        case .question: return "Has a question"
        }
    }
}

/// The hover is kept in the row, so pointing at one doesn't draw the whole tab again.
private struct FileRowFill: ViewModifier {
    let isShown: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(isShown ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
