import SwiftUI

/// The worker lives on the VM. Closing this sheet only detaches the observer.
struct AutomationThreadView: View {
    let name: String
    let model: ScheduledTasksModel
    var mode: String? = nil
    let onDone: () -> Void
    @State var thread: AutomationThread? = nil
    var initialPage: AutomationRunView.Page? = nil
    var openDiscussion: Int? = nil
    @State private var opened = false
    @State private var selected: Int?
    @State private var loaded: Int?
    @State private var draft = AutomationDraft()
    @State private var draftKey: String?
    @State private var writing = false
    @State private var revision = 0
    @State private var error: String?
    @State private var confirmation: AutomationRequest?
    @State private var receipt: Int?
    @State private var topic: ScheduledTask.Run?
    @State private var reviewingNotes = false
    @State private var readingBrief = false
    @FocusState private var typing: Bool

    private var isGoal: Bool { mode == "goal" }
    private var noun: String { isGoal ? "goal" : "brief" }

    init(name: String, model: ScheduledTasksModel, mode: String? = nil, onDone: @escaping () -> Void,
         thread: AutomationThread? = nil, initialPage: AutomationRunView.Page? = nil, openDiscussion: Int? = nil) {
        self.name = name
        self.model = model
        self.mode = mode
        self.onDone = onDone
        self.initialPage = initialPage
        self.openDiscussion = openDiscussion
        _thread = State(initialValue: thread)
        if let thread {
            var initial = AutomationDraft()
            initial.reset(thread)
            _draft = State(initialValue: initial)
        }
    }

    var body: some View {
        if let topic, let thread {
            RunDiscussionView(name: name, model: model, run: topic, snapshot: thread) {
                self.topic = nil
            }
        } else { conversation }
    }

    private var conversation: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            header
            if let thread, loaded == selected {
                brief(thread)
                if selected == nil, let task = thread.firstTask(named: name, mode: mode) {
                    FirstRunView(task: task, snapshot: thread, hasDraft: draft.hasContent,
                                 locked: writing || error != nil) {
                        startFirst(task, snapshot: thread)
                    }
                } else {
                    AutomationRunView(name: name, snapshot: thread, run: thread.run(selected), mode: mode, selected: selected,
                                      comment: canComment ? feedback : nil, page: initialPage)
                        .id(thread.run(selected)?.id)
                }
                if selected == nil {
                    composer(thread)
                } else {
                    HStack {
                        Text("Viewing an earlier run").font(Typeface.body).foregroundStyle(Tone.muted)
                        Spacer()
                        Button("Return to latest") { selected = nil }.buttonStyle(.secondaryAction)
                    }
                }
            } else {
                Spacer()
                if error == nil { ProgressView().frame(maxWidth: .infinity) }
                Spacer()
            }
            notices
        }
        .padding(Space.xl).frame(width: 700, height: 590, alignment: .top)
        .background(Tone.deep).foregroundStyle(Tone.text)
        .interactiveDismissDisabled(writing)
        .task(id: selected) { await observe() }
        .onDisappear { if let draftKey { model.saveDraft(draft, for: draftKey) } }
        .confirmationDialog(confirmation?.scope == .stop ? "Stop this run?" : "Apply this \(noun) to future runs?",
                            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                            presenting: confirmation) { request in
            if request.scope == .stop {
                Button("Stop run", role: .destructive) { send(request) }
            } else {
                Button("Apply \(noun)") { send(request) }
            }
        } message: { request in
            Text(request.scope == .stop ? "What it did so far is thrown away. The timer stays as it is." : request.text)
        }
    }

    @ViewBuilder private var notices: some View {
        if let error {
            HStack {
                Text(error).font(Typeface.body).foregroundStyle(Palette.failed)
                    .textSelection(.enabled).lineLimit(3).help(error)
                Spacer()
                if selected != nil && loaded != selected {
                    Button("Return to latest") { selected = nil }.buttonStyle(.secondaryAction)
                }
            }
        }
        if let request = draft.uncertain {
            HStack {
                Text("It isn’t known whether this arrived. Retry asks again and won’t send it twice.").font(Typeface.body)
                Spacer()
                Button("Retry") { send(request) }.buttonStyle(.secondaryAction)
                Button("Dismiss") { draft.uncertain = nil }.buttonStyle(.secondaryAction)
            }.disabled(writing)
        }
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            Text("@\(name)").font(Typeface.display).tracking(-0.8).lineLimit(1).truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            if isGoal { StatePill(text: "Goal", tint: Palette.working) }
            if let thread {
                if !thread.online { StatePill(text: "Scheduler offline", tint: Palette.failed) }
                else if selected == nil && thread.stopping { StatePill(text: "Stopping", tint: Palette.working) }
                else if selected == nil && thread.queued { StatePill(text: "Queued", tint: Palette.working) }
                Spacer(minLength: Space.s)
                if !thread.history.isEmpty {
                    GlowChoice("Run", selection: $selected,
                               options: [.init(nil, "Latest · #\(thread.history.first?.id ?? 0)")]
                                   + thread.history.dropFirst().map { .init($0.id, "#\($0.id) · \($0.stateText)") })
                        .fixedSize().disabled(writing || draft.uncertain != nil)
                }
            } else { Spacer() }
            IconButton(symbol: "arrow.clockwise", help: "Refresh conversation") {
                Task { await refresh() }
            }.disabled(writing)
            Button("Done", action: onDone).buttonStyle(.secondaryAction).disabled(writing)
        }
    }

    private func brief(_ snapshot: AutomationThread) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            let revised = selected == nil && snapshot.runBrief != nil && snapshot.runBrief != snapshot.brief
            let title = revised ? "Next \(noun) · v\(snapshot.revision)" :
                selected == nil ? "Current \(noun) · v\(snapshot.revision)" : "\(noun.capitalized) for this run"
            let text = snapshot.displayedBrief(selected) ?? "The \(noun) of this run wasn’t kept."
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    Text(title).font(Typeface.callout).foregroundStyle(Tone.muted)
                    if revised || text.count > 80 || text.contains("\n") {
                        Button(revised ? "Compare" : "Read all") { readingBrief = true }
                            .buttonStyle(.plain).font(Typeface.callout).foregroundStyle(Palette.working)
                            .popover(isPresented: $readingBrief) {
                                instructions(title, text: text, original: revised ? snapshot.runBrief : nil)
                            }
                    }
                }
                Text(verbatim: text).font(Typeface.body).lineLimit(3).textSelection(.enabled).help(text)
            }
            Spacer(minLength: Space.s)
            if let run = snapshot.run(selected), run.state != .running, snapshot.discussion != nil {
                Button { topic = run } label: {
                    Label(snapshot.questions.isEmpty ? "Discuss" : "Discuss · \(snapshot.questions.count)",
                          systemImage: "bubble.left.and.bubble.right").labelStyle(CompactLabelStyle())
                }
                .buttonStyle(.secondaryAction)
                .disabled(writing || draft.uncertain != nil)
                .help("Ask about this run. It starts no new one.")
            }
            if selected == nil, snapshot.active == nil, !snapshot.queued, !draft.editing {
                Button("Edit \(noun)") {
                    draft.bind(to: snapshot, scope: .always)
                    draft.text = snapshot.brief
                    receipt = nil
                    typing = true
                }
                .buttonStyle(.secondaryAction)
                .disabled(writing || draft.hasContent || error != nil)
            }
        }.padding(Space.m).background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    private func instructions(_ title: String, text: String, original: String?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.s) {
                if let original {
                    Text("\(noun.capitalized) for this run").font(Typeface.headline)
                    Text(verbatim: original)
                    Hairline()
                }
                Text(title).font(Typeface.headline)
                Text(verbatim: text)
            }
            .textSelection(.enabled).font(Typeface.body)
            .frame(maxWidth: .infinity, alignment: .leading).padding(Space.l)
        }
        .frame(width: 440, height: 300).background(Tone.deep)
    }

    private var canComment: Bool { selected == nil && !draft.hasContent && !writing && error == nil }

    private func feedback(_ note: String) {
        guard canComment, let thread else { return }
        draft.bind(to: thread, scope: .next)
        draft.text = note
        typing = true
        receipt = nil
    }

    private func composer(_ snapshot: AutomationThread) -> some View {
        let issue = draft.hasContent ? draft.issue(snapshot) : nil
        return VStack(alignment: .leading, spacing: Space.s) {
            destinations(snapshot)
            HStack(alignment: .bottom, spacing: Space.s) {
                TextField(draft.editing ? "New \(noun)…" : "Message @\(name)…", text: $draft.text, axis: .vertical)
                    .font(Typeface.body).textFieldStyle(.plain).lineLimit(1...5)
                    .padding(Space.m).fieldWell(focused: typing)
                    .accessibilityLabel(draft.editing ? "New \(noun)" : "Message for \(name)")
                    .focused($typing)
                    .onSubmit { submit(snapshot) }
                    .disabled(draft.uncertain != nil)
                Button(writing ? "Sending…" : buttonTitle) { submit(snapshot) }
                    .buttonStyle(.primaryAction).disabled(error != nil || !draft.canSend(snapshot))
            }
            HStack(spacing: Space.s) {
                Text(issue ?? hint(snapshot)).font(Typeface.callout)
                    .foregroundStyle(issue == nil ? Tone.muted : Palette.attention)
                Spacer(minLength: 0)
                if draft.needsDestination(snapshot) {
                    Button("Move to next run") { draft.bind(to: snapshot, scope: .next) }
                        .buttonStyle(.secondaryAction)
                }
            }
        }
        .disabled(writing)
        .onChange(of: draft.text) { old, new in
            if old.isEmpty && !new.isEmpty { receipt = nil }
            if new.isEmpty && !draft.editing && draft.uncertain == nil { draft.reset(snapshot) }
        }
    }

    private func destinations(_ snapshot: AutomationThread) -> some View {
        let active = snapshot.active != nil
        let options: [(AutomationRequest.Scope, String)] = [(active ? .now : .ask, active ? "This run" : "Run with note"),
                                                            (.next, "Next run")]
        return HStack {
            if draft.editing {
                Text("Replace the \(noun) for future runs").font(Typeface.headline)
                Spacer()
                Button("Cancel edit") { draft.reset(snapshot) }.buttonStyle(.secondaryAction)
                    .disabled(draft.uncertain != nil)
            } else {
                SegmentedTabs(options: options, selection: Binding(get: { draft.scope }, set: { scope in
                    // Changing the destination is explicit. A poll must never do this for a draft.
                    guard draft.uncertain == nil else { return }
                    draft.bind(to: snapshot, scope: scope)
                    receipt = nil
                    typing = true
                }), style: .underline)
                .disabled(draft.uncertain != nil)
                Spacer()
                if let notes = snapshot.pendingNotes, !notes.isEmpty {
                    Button("Saved notes · \(notes.count)") { reviewingNotes = true }
                        .buttonStyle(.secondaryAction)
                        .popover(isPresented: $reviewingNotes, arrowEdge: .top) {
                            PendingNotesView(notes: notes, canRemove: error == nil && draft.uncertain == nil) { note in
                                reviewingNotes = false
                                send(AutomationRequest(snapshot, scope: .withdraw, text: "", note: note))
                            }
                        }
                }
            }
            if active {
                Button(snapshot.stopping ? "Stopping…" : "Stop run") {
                    confirmation = AutomationRequest(snapshot, scope: .stop, text: "")
                }.buttonStyle(.destructiveAction)
                    .disabled(snapshot.stopping || !snapshot.online || error != nil || draft.uncertain != nil)
            }
        }
    }

    private var buttonTitle: String {
        if draft.editing { return "Review" }
        return draft.scope == .ask ? "Start run" : draft.scope == .now ? "Send" : "Save"
    }

    private func hint(_ snapshot: AutomationThread) -> String {
        if let receipt, let status = snapshot.receipt(receipt) { return status }
        if draft.editing { return "Review the new \(noun) before replacing it for future runs." }
        if snapshot.reviewing { return "The final review is read-only. Save any feedback for the next run." }
        switch draft.scope {
        case .ask: return "Starts a full run now, with the notes you saved for next time."
        case .now where snapshot.run(nil)?.goalPhase == "measuring":
            return "The browser is measuring the original pages. Your message will wait for the editor."
        case .now where isGoal: return "Guide the planner or editor. During a check, your message waits for the next attempt."
        case .now: return "Goes to the maker while it works. During a check it may arrive later."
        default: return "Kept for the next run, once. Saving it starts nothing."
        }
    }

    private func submit(_ snapshot: AutomationThread) {
        guard !writing, error == nil, draft.canSend(snapshot) else { return }
        let request = AutomationRequest(snapshot, scope: draft.scope, text: draft.text)
        if draft.editing { confirmation = request } else { send(request) }
    }

    private func startFirst(_ task: ScheduledTask, snapshot: AutomationThread) {
        guard !writing, error == nil, !draft.hasContent, selected == nil,
              thread?.firstTask(named: name, mode: mode) == task else { return }
        writing = true
        receipt = nil
        revision += 1
        Task { @MainActor in
            defer { writing = false }
            do {
                try await model.startFirst(task, from: snapshot)
                await refresh()
            } catch ScheduleError.refused(let reason) {
                error = reason
            } catch {
                self.error = "It isn’t known whether the run started. Refresh to see."
            }
        }
    }

    private func send(_ request: AutomationRequest) {
        guard !writing, let current = thread else { return }
        writing = true
        revision += 1
        Task { @MainActor in
            defer { writing = false }
            do {
                let delivery = try await model.direct(name, request)
                receipt = delivery.id
                draft.uncertain = nil
                if request.scope != .stop && request.scope != .withdraw && request.text == draft.text { draft.reset(current) }
                if let fresh = delivery.thread { receive(fresh, run: nil) }
                else { await refresh() }
                // Live messages affect neither the task list nor its version.
                if request.scope != .now { Task { await model.reload() } }
            } catch let issue as ScheduleError {
                error = issue.description
                if case .refused = issue { draft.uncertain = nil } else { draft.uncertain = request }
            } catch {
                self.error = "\(error)"
                draft.uncertain = request
            }
        }
    }

    private func observe() async {
        if let openDiscussion, !opened {
            opened = true
            revision += 1
            let token = revision
            do {
                let detail = try await model.thread(name, run: openDiscussion)
                guard token == revision, !Task.isCancelled else { return }
                guard let pinned = detail.run(openDiscussion), detail.discussion != nil else {
                    throw ScheduleError.unexpectedReply
                }
                thread = detail
                loaded = openDiscussion
                topic = pinned
            } catch {
                if token == revision && !Task.isCancelled { self.error = "\(error)" }
            }
            return
        }
        if let thread, draftKey == nil { draft.reset(thread) }
        await refresh()
        var idle = 0
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            idle += 1
            let fast = selected == nil && (thread?.active != nil || thread?.queued == true)
            if !writing && error == nil && (fast || idle >= 5) {
                idle = 0
                await refresh()
            }
        }
    }

    private func refresh() async {
        revision += 1
        let token = revision
        let run = selected
        do {
            let fresh = try await model.thread(name, run: run)
            guard revision == token, run == selected, !Task.isCancelled else { return }
            receive(fresh, run: run)
        } catch {
            guard revision == token, run == selected, !Task.isCancelled else { return }
            self.error = "\(error)"
        }
    }

    private func receive(_ fresh: AutomationThread, run: Int?) {
        guard run == selected else { return }
        guard draftKey == nil || draftKey == fresh.key else {
            error = "Another task now has this name. Close this and open it again to see that one."
            return
        }
        if draftKey == nil {
            draftKey = fresh.key
            if let saved = model.draft(for: fresh.key) { draft = saved }
            else { draft.reset(fresh) }
        } else if !draft.hasContent && (thread?.active != fresh.active || thread?.reviewing != fresh.reviewing
                    || thread?.revision != fresh.revision || thread?.history.first?.id != fresh.history.first?.id) {
            draft.reset(fresh)
        }
        thread = fresh
        loaded = run
        error = nil
    }
}

/// Saved while a run was busy, these notes remain editable by taking one back before claim.
struct PendingNotesView: View {
    let notes: [AutomationThread.Event]
    let canRemove: Bool
    let withdraw: (Int) -> Void
    @State private var chosen: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Saved for the next run").font(Typeface.headline)
            Text("Removing a note changes nothing else: the timer and a waiting run stay.")
                .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    ForEach(notes) { note in
                        Hairline()
                        Text(verbatim: note.text).font(Typeface.body).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: Space.s) {
                            Text(note.created.formatted(date: .abbreviated, time: .shortened))
                                .font(Typeface.caption).foregroundStyle(Tone.muted)
                            Spacer()
                            if chosen == note.id {
                                Button("Keep") { chosen = nil }.buttonStyle(.secondaryAction)
                                Button("Remove note") { withdraw(note.id) }.buttonStyle(.destructiveAction)
                                    .disabled(!canRemove)
                            } else {
                                Button("Remove…") { chosen = note.id }.buttonStyle(.secondaryAction)
                                    .disabled(!canRemove)
                            }
                        }
                    }
                }.padding(.trailing, Space.s)
            }.frame(height: notes.count == 1 ? 148 : 240)
        }.padding(Space.l).frame(width: 390).background(Tone.deep).foregroundStyle(Tone.text)
    }
}
