import SwiftUI

/// Where something asked of the server stands.
private enum Reading: Equatable { case waiting, done, failed(String) }

/// Said over whatever is shown while the connection is down.
private struct HeardEarlier: View {
    @ObservedObject var brain: BrainService

    var body: some View {
        if !brain.session.isLive, brain.session.state.epoch != nil {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Label(BrainWords.heardEarlier(brain.status, lastHeard: brain.lastHeard, now: context.date), systemImage: "bolt.horizontal.circle")
                    .font(Typeface.caption).foregroundStyle(Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct AskingServer: View {
    var body: some View {
        HStack(spacing: Space.s) {
            ProgressView().controlSize(.small)
            Text("Asking your server…").font(Typeface.callout).foregroundStyle(Tone.muted)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ReadingFailed: View {
    let what: String
    let why: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("\(what) \(why)").font(Typeface.caption).foregroundStyle(Palette.attention).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try again", action: retry).buttonStyle(.secondaryAction)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func moment(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
}

// MARK: - What was said

/// Everything said in a group of the service: the posts to all of it, and what its agents wrote to each
/// other. The older part is read when it opens, the rest comes live.
struct BrainTalkView: View {
    @ObservedObject var brain: BrainService
    /// Its id there.
    let group: String
    let address: String
    /// Links in the text are this agent's.
    let agent: TerminalSession?
    @State private var older: [BrainPost] = []
    /// Which memory of the service `older` is from: in another one the same id is another message.
    @State private var epoch: String?
    @State private var reading = Reading.waiting
    @State private var limit = Self.firstLimit
    @State private var attempt = 0

    private static let firstLimit = 200, mostLimit = 1_000

    /// Read again after each reconnect: what was missed meanwhile isn't all sent.
    private struct Question: Equatable { let isLive: Bool, epoch: String?, limit: Int, attempt: Int }

    var body: some View {
        let live = brain.session.state.groups[group].map { BrainPost.live(in: $0, brain.session.state) } ?? []
        let posts = BrainPost.merged(epoch == brain.session.state.epoch ? older : [], live)
        VStack(spacing: 0) {
            HeardEarlier(brain: brain).padding(.horizontal, Space.m).padding(.top, Space.s)
            if posts.isEmpty { nothing } else { list(posts) }
        }
        .task(id: Question(isLive: brain.session.isLive, epoch: brain.session.state.epoch, limit: limit, attempt: attempt)) { await read() }
    }

    @ViewBuilder private var nothing: some View {
        Group {
            switch reading {
            case .waiting where brain.session.isLive: AskingServer()
            case .failed(let why) where brain.session.isLive:
                ReadingFailed(what: "Sandtrout couldn't load the messages.", why: why) { attempt += 1 }.padding(Space.m)
            case .done:
                EmptyMessage(symbol: "bubble.left.and.bubble.right", title: "No messages yet",
                             detail: "Write below to reach everyone in the ring. Makers reach each other by sending to \(address).")
            default:
                EmptyMessage(symbol: "bolt.horizontal.circle", title: "Messages can't be shown right now", detail: BrainWords.unreachable(brain.status))
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func list(_ posts: [BrainPost]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.l) {
                if brain.session.isLive {
                    switch reading {
                    case .waiting: AskingServer()
                    case .failed(let why): ReadingFailed(what: "Sandtrout couldn't load the older messages.", why: why) { attempt += 1 }
                    case .done: olderEnd
                    }
                }
                ForEach(posts) { BrainPostRow(post: $0).equatable() }
            }
            .padding(Space.m)
        }
        .defaultScrollAnchor(.bottom)
        .opensLinks(from: agent)
    }

    @ViewBuilder private var olderEnd: some View {
        if older.count >= limit {
            if limit < Self.mostLimit {
                Button("Show older messages") { limit = Self.mostLimit }.buttonStyle(.secondaryAction)
            } else {
                Text("These are the latest \(Self.mostLimit.formatted()) messages. Older ones aren't shown.").font(Typeface.caption).foregroundStyle(Tone.faint)
            }
        }
    }

    private func read() async {
        guard brain.session.isLive else { return }
        reading = .waiting
        let answer = await brain.read(.groupHistory(group, limit: limit))
        guard !Task.isCancelled else { return }
        switch answer {
        case .gave(let json):
            guard let posts = BrainPost.history(json) else { return reading = .failed("Your server sent something Sandtrout can't read.") }
            (older, epoch, reading) = (posts, brain.session.state.epoch, .done)
        case .refused(let why): reading = .failed(BrainWords.clean(why))
        case .unreachable: reading = .failed(BrainWords.unreachable(brain.status))
        }
    }
}

private struct BrainPostRow: View, Equatable {
    let post: BrainPost

    var body: some View {
        let isOwners = post.writer == .owner
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Text(post.writerName).font(Typeface.caption.weight(.semibold))
                    .foregroundStyle(isOwners ? Tone.text : Tone.muted).lineLimit(1)
                if let readers = post.readers {
                    Image(systemName: "arrow.right").font(Typeface.micro).foregroundStyle(Tone.faint).accessibilityLabel("to")
                    Text(readers).font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted).lineLimit(1)
                }
                Text(moment(post.date)).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).fixedSize()
            }
            Text(BrainWords.paragraphs(post.text)).font(Typeface.body).lineSpacing(Space.xxs).foregroundStyle(Tone.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !post.copies.isEmpty {
                Text(post.outcome).font(Typeface.caption).foregroundStyle(post.didNotArrive ? Palette.failed : Tone.faint)
                    .help(post.outcomeByName)
            }
        }
        .padding(.horizontal, isOwners ? Space.m : 0).padding(.vertical, isOwners ? Space.s : 0)
        .background(isOwners ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The board

/// A board of the service: the files agents reserved, and the notes and decisions they and the owner
/// left. The owner can write, remove a note and release a file.
struct BrainBoardView: View {
    @ObservedObject var brain: BrainService
    let store: SessionStore
    let scope: BrainBoardContent.Scope
    /// Links in the text are this agent's.
    let agent: TerminalSession?
    /// Between other sections: short, and without scrolling of its own.
    var isSection = false

    @State private var whole: BrainBoardContent?
    /// Which memory of the service `whole` is from.
    @State private var epoch: String?
    @State private var reading = Reading.waiting
    @State private var attempt = 0
    @State private var showsAll = false
    @State private var asking: Removal?
    @State private var busy: Set<String> = []
    @State private var problem: String?

    private static let shownInSection = 4

    private enum Removal: Equatable {
        case note(BrainBoardNote), claim(BrainClaim)

        var id: String {
            switch self {
            case .note(let note): return note.id
            case .claim(let claim): return claim.id
            }
        }
    }

    /// Read again after a reconnect and after every change, since a change may bring an older record back into view.
    private struct Question: Equatable { let isLive: Bool, epoch: String?, held: [String], attempt: Int }

    var body: some View {
        let state = brain.session.state
        let content = BrainBoardContent(scope, in: state, whole: epoch == state.epoch ? whole : nil, now: Date())
        let held = BrainBoardContent(scope, in: state, whole: nil, now: Date())
        Group {
            if isSection {
                VStack(alignment: .leading, spacing: Space.s) {
                    SectionHeader("Project board")
                    sections(content)
                    NoteComposer(brain: brain, store: store, board: scope.board)
                }
            } else {
                VStack(spacing: 0) {
                    ScrollView { sections(content).padding(Space.m) }.frame(maxHeight: .infinity)
                    NoteComposer(brain: brain, store: store, board: scope.board).padding(Space.m)
                }
            }
        }
        .opensLinks(from: agent)
        .task(id: Question(isLive: brain.session.isLive, epoch: state.epoch, held: held.notes.map(\.id) + held.claims.map(\.id), attempt: attempt)) { await read() }
        .confirmationDialog(title, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { removal in
            switch removal {
            case .note: Button("Remove", role: .destructive) { remove(removal) }
            case .claim: Button("Release", role: .destructive) { remove(removal) }
            }
        } message: { removal in
            switch removal {
            case .note: Text("It is removed for every maker. You can't undo this.")
            case .claim(let claim): Text("Other makers can then edit \(BrainWords.clean(claim.path)). @\(BrainWords.clean(claim.label)) is told.")
            }
        }
    }

    private var title: LocalizedStringKey {
        switch asking {
        case .note(let note)?: return note.isDecision ? "Remove this decision?" : "Remove this note?"
        case .claim?: return "Release this file?"
        case nil: return ""
        }
    }

    // MARK: Showing

    private func sections(_ content: BrainBoardContent) -> some View {
        VStack(alignment: .leading, spacing: isSection ? Space.m : Space.xl) {
            HeardEarlier(brain: brain)
            if let problem {
                Text(problem).font(Typeface.caption).foregroundStyle(Palette.failed).fixedSize(horizontal: false, vertical: true)
            }
            if brain.session.isLive, case .failed(let why) = reading {
                ReadingFailed(what: "Sandtrout couldn't load the whole board.", why: why) { attempt += 1 }
            }
            if !content.claims.isEmpty { claims(content.claims) }
            if !content.notes.isEmpty { notes(content.notes) }
            if content.claims.isEmpty, content.notes.isEmpty { nothing }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var nothing: some View {
        if !brain.session.isLive {
            // With something heard before, the line above says it.
            if brain.session.state.epoch == nil { quiet(BrainWords.unreachable(brain.status)) } else { quiet("The board was empty.") }
        } else if reading == .waiting {
            AskingServer()
        } else if reading == .done {
            if isSection {
                quiet("No notes and no reserved files yet.")
            } else {
                EmptyMessage(symbol: "note.text", title: "Nothing on the board yet",
                             detail: "Write the first note below: every maker here can read it. Makers add notes and decisions too, and reserve the files they work on.")
            }
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func claims(_ claims: [BrainClaim]) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionHeader("Reserved files") { Text(String(claims.count)).monospacedDigit() }
            ForEach(claims) { claim in
                let path = BrainWords.clean(claim.path), holder = "@" + BrainWords.clean(claim.label)
                HStack(spacing: Space.s) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Image(systemName: "lock").font(Typeface.caption).foregroundStyle(Tone.faint).accessibilityHidden(true)
                        Text(path).font(Typeface.codeSmall).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: Space.xs)
                        Text(holder).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1).fixedSize()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(held(path, by: holder, claim))
                    .help(held(path, by: holder, claim))
                    IconButton(symbol: "lock.open", help: "Release \(path)") { asking = .claim(claim) }
                        .disabled(!canChange(claim.id))
                }
            }
        }
    }

    private func held(_ path: String, by holder: String, _ claim: BrainClaim) -> String {
        "\(holder) reserved \(path)" + (claim.until.map { " until " + moment($0) } ?? "")
    }

    private func notes(_ notes: [BrainBoardNote]) -> some View {
        let shown = isSection && !showsAll ? Array(notes.prefix(Self.shownInSection)) : notes
        return VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Notes") { Text(String(notes.count)).monospacedDigit() }
            ForEach(shown) { row($0) }
            if isSection, notes.count > Self.shownInSection {
                Button(showsAll ? "Show fewer" : "Show all \(notes.count) notes") { showsAll.toggle() }
                    .buttonStyle(.plain).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
        }
    }

    private func row(_ note: BrainBoardNote) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    if note.isDecision { Tag(text: "Decision", tint: Tone.text) }
                    Text(BrainWords.author(note)).font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted).lineLimit(1)
                    Text(moment(note.createdAt)).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).fixedSize()
                }
                Text(BrainWords.paragraphs(note.text)).font(Typeface.callout).foregroundStyle(Tone.text).lineLimit(isSection && !showsAll ? 3 : nil)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", help: note.isDecision ? "Remove this decision" : "Remove this note") { asking = .note(note) }
                .disabled(!canChange(note.id))
        }
        .padding(.leading, Space.m).padding([.vertical, .trailing], Space.s)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    // MARK: Doing

    private func canChange(_ id: String) -> Bool { brain.session.isLive && !busy.contains(id) }

    private func remove(_ removal: Removal) {
        problem = nil
        busy.insert(removal.id)
        Task {
            let answer: BrainSession.Answer?
            switch removal {
            case .note(let note): answer = await brain.ask(.removeNote(note.id))
            case .claim(let claim): answer = await brain.ask(.releaseClaim(claim.id))
            }
            busy.remove(removal.id)
            problem = BrainWords.notDone(answer, brain.status)
            // One this window held only from the last reading goes with the next.
            attempt += 1
        }
    }

    private func read() async {
        guard brain.session.isLive else { return }
        // Several changes at once are one reading.
        if whole != nil { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return }
        if whole == nil { reading = .waiting }
        let answer = await brain.read(scope.question)
        guard !Task.isCancelled else { return }
        switch answer {
        case .gave(let json):
            guard let content = BrainBoardContent(json, while: brain.session.state) else { return reading = .failed("Your server sent something Sandtrout can't read.") }
            (whole, epoch, reading) = (content, brain.session.state.epoch, .done)
        case .refused(let why): reading = .failed(BrainWords.clean(why))
        case .unreachable: reading = .failed(BrainWords.unreachable(brain.status))
        }
    }
}

/// The owner's own note or decision. The draft stays until the server has it.
private struct NoteComposer: View {
    @ObservedObject var brain: BrainService
    let store: SessionStore
    let board: BrainBoard
    @State private var text: String
    @State private var isDecision = false
    @State private var isSending = false
    @State private var problem: String?
    @FocusState private var isFocused: Bool

    init(brain: BrainService, store: SessionStore, board: BrainBoard) {
        (self.brain, self.store, self.board) = (brain, store, board)
        _text = State(initialValue: store.brainDesk.noteDrafts[board.key] ?? "")
    }

    private var canPost: Bool {
        brain.session.isLive && !isSending && BrainNoteLimit.over(text) == 0 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let over = BrainNoteLimit.over(text)
        VStack(alignment: .leading, spacing: Space.s) {
            TextField(isDecision ? "Write a decision…" : "Write a note…", text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(Typeface.body).lineLimit(1...5)
                .focused($isFocused)
                .disabled(isSending)
                .onSubmit { post() }
            if over > 0 {
                Text("\(over) character\(over == 1 ? "" : "s") too long. A note has at most \(BrainNoteLimit.characters.formatted()).")
                    .font(Typeface.caption).foregroundStyle(Palette.failed)
            }
            if let problem {
                Text(problem).font(Typeface.caption).foregroundStyle(Palette.failed).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Space.s) {
                Toggle("Decision", isOn: $isDecision).toggleStyle(.inkCheck).font(Typeface.caption)
                    .help("Mark it as something makers must keep to")
                Spacer(minLength: 0)
                if isSending { ProgressView().controlSize(.small) }
                Button("Post") { post() }.buttonStyle(.primaryAction).disabled(!canPost)
                    .help(brain.session.isLive ? "Post it on the board (Return)" : BrainWords.unreachable(brain.status))
            }
        }
        .padding(.leading, Space.m).padding([.vertical, .trailing], Space.s)
        .fieldWell(focused: isFocused)
        .onChange(of: text) {
            store.brainDesk.noteDrafts[board.key] = text.isEmpty ? nil : text
            problem = nil
        }
    }

    private func post() {
        guard canPost else { return }
        let words = sanitizeMessage(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        (isSending, problem) = (true, nil)
        Task {
            let answer = await brain.ask(.postNote(board, text: words, isDecision: isDecision))
            isSending = false
            if let why = BrainWords.notDone(answer, brain.status) {
                problem = why
            } else {
                // Also when this view is gone by now.
                store.brainDesk.noteDrafts[board.key] = nil
                (text, isDecision) = ("", false)
            }
        }
    }
}
