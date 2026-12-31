import SwiftUI

/// Ask about one immutable run. The worker answers read-only using its report and recent
/// discussion. This view never starts a new task run and cannot edit its instructions.
struct RunDiscussionView: View {
    let name: String
    let model: ScheduledTasksModel
    let run: ScheduledTask.Run
    @State var snapshot: AutomationThread
    let back: () -> Void
    @State private var draft = DiscussionDraft()
    @State private var sending = false
    @State private var error: String?
    @State private var generation = 0
    @State private var atEnd = true
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Button(action: back) {
                    Label("Back", systemImage: "chevron.left").labelStyle(CompactLabelStyle())
                }.buttonStyle(.secondaryAction).disabled(sending)
                Text("@\(name) · #\(run.id)").font(Typeface.title).lineLimit(1).truncationMode(.middle)
                StatePill(text: "Discussion", tint: Palette.working)
                Spacer()
                if !snapshot.online { StatePill(text: "Scheduler offline", tint: Palette.failed) }
                IconButton(symbol: "arrow.clockwise", help: "Refresh discussion") {
                    Task { await refresh() }
                }.disabled(sending)
            }
            subject
            messages
            if let error {
                Text(error).foregroundStyle(Palette.failed).font(Typeface.body).textSelection(.enabled)
                    .lineLimit(3).help(error)
            }
            if let request = draft.uncertain {
                HStack {
                    Text("It isn’t known whether this arrived. Retry asks again and won’t send it twice.").font(Typeface.body)
                    Spacer()
                    Button("Retry") { send(request) }.buttonStyle(.secondaryAction)
                    Button("Dismiss") { draft.uncertain = nil }.buttonStyle(.secondaryAction)
                }.disabled(sending)
            }
            composer
        }
        .padding(Space.xl).frame(width: 700, height: 590, alignment: .top)
        .background(Tone.deep).foregroundStyle(Tone.text).interactiveDismissDisabled(sending)
        .task { await observe() }
        .onDisappear { model.remember(draft, key: snapshot.key, run: run.id) }
    }

    private var subject: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Label(run.stateText, systemImage: run.symbol).labelStyle(CompactLabelStyle())
                    .font(Typeface.headline).foregroundStyle(run.tint)
                Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(Typeface.body).foregroundStyle(Tone.muted)
            }
            if let brief = snapshot.displayedBrief(run.id) {
                Text(verbatim: brief).font(Typeface.body).lineLimit(2).help(brief).textSelection(.enabled)
            }
        }.padding(Space.m).frame(maxWidth: .infinity, alignment: .leading)
            .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    @ViewBuilder private var messages: some View {
        if snapshot.questions.isEmpty {
            EmptyMessage(symbol: "bubble.left.and.bubble.right", title: "Ask about run #\(run.id)",
                         detail: "Ask what changed, why a check failed or what to verify next. Your goal, saved notes and timer stay as they are.")
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity).padding(.vertical, Space.l)
        } else {
            ScrollViewReader { proxy in
                FittedScroll {
                    VStack(alignment: .leading, spacing: Space.l) {
                        ForEach(snapshot.questions) { question in exchange(question) }
                        Color.clear.frame(height: Size.hairline).id("end")
                    }.padding(.trailing, Space.s).frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollGeometryChange(for: Bool.self) {
                    $0.visibleRect.maxY >= $0.contentSize.height - Space.xl
                } action: { _, near in atEnd = near }
                .onChange(of: snapshot.discussion?.last?.id) { _, _ in
                    if atEnd || sending { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: snapshot.openQuestion?.state) { _, state in
                    if state == nil && atEnd { proxy.scrollTo("end", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !atEnd {
                        Button("Jump to latest") { proxy.scrollTo("end", anchor: .bottom) }
                            .buttonStyle(.secondaryAction).padding(Space.s)
                    }
                }
            }
        }
    }

    private func exchange(_ question: AutomationThread.Event) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    Text("You").font(Typeface.headline)
                    Spacer()
                    Text(question.created.formatted(date: .omitted, time: .shortened))
                        .font(Typeface.caption).foregroundStyle(Tone.muted)
                }
                Text(verbatim: question.text).font(Typeface.body).textSelection(.enabled)
                ForEach(snapshot.clarifications(question.id)) { detail in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Tag(text: detail.status, tint: ["rejected", "unconfirmed"].contains(detail.state) ? Palette.failed : Tone.muted)
                        Text(verbatim: detail.text).font(Typeface.body).textSelection(.enabled)
                    }
                }
            }.padding(Space.m).background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            if question.state == "answered" {
                Text("Codex").font(Typeface.headline).foregroundStyle(Palette.working)
                Text(verbatim: question.detail).font(Typeface.body).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: Space.s) {
                    if question.id == snapshot.openQuestion?.id { ProgressView().controlSize(.mini) }
                    Text(question.status).font(Typeface.headline)
                    if !question.detail.isEmpty { Text(verbatim: question.detail).font(Typeface.body) }
                }.foregroundStyle(question.state == "failed" ? Palette.failed : Tone.muted)
            }
        }
    }

    private var composer: some View {
        let open = snapshot.openQuestion
        let request = draft.request(snapshot, run: run.id)
        let text = Binding(get: { draft.text }, set: { new in
            if draft.text.isEmpty { draft.bind(snapshot) }
            draft.text = new
        })
        return VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .bottom, spacing: Space.s) {
                TextField(open == nil ? "Ask about the result…" : "Add detail to this question…", text: text, axis: .vertical)
                    .font(Typeface.body).textFieldStyle(.plain).lineLimit(1...5)
                    .padding(Space.m).fieldWell(focused: typing)
                    .accessibilityLabel("Question about run \(run.id)").focused($typing)
                    .onSubmit { if let request { send(request) } }
                Button(open == nil ? "Ask" : "Send") { if let request { send(request) } }
                    .buttonStyle(.primaryAction).disabled(request == nil || error != nil)
            }
            HStack(spacing: Space.s) {
                Text(draft.issue(snapshot) ?? (open == nil
                     ? "Codex answers from this report and the recent answers. It changes nothing and uses your account."
                     : "Adds to the question being answered. It can use more of your account’s limit."))
                    .font(Typeface.callout).foregroundStyle(draft.issue(snapshot) == nil ? Tone.muted : Palette.attention)
                Spacer(minLength: Space.xs)
                if draft.moved(snapshot) {
                    Button(open == nil ? "Use as new question" : "Use as follow-up") { draft.bind(snapshot) }
                        .buttonStyle(.secondaryAction)
                }
                if let open, open.state != "stopping" {
                    Button(open.state == "waiting" ? "Cancel question" : "Stop answer") {
                        send(AutomationRequest(snapshot, scope: .cancelQuestion, text: "", discussing: run.id))
                    }.buttonStyle(.destructiveAction).disabled(error != nil)
                }
            }
        }.disabled(sending || draft.uncertain != nil)
    }

    private func send(_ request: AutomationRequest) {
        guard !sending, request.key == snapshot.key, request.runId == run.id,
              error == nil || draft.uncertain == request else { return }
        generation += 1
        sending = true
        Task { @MainActor in
            defer { sending = false }
            do {
                let delivery = try await model.direct(name, request)
                draft.uncertain = nil
                if request.scope != .cancelQuestion && request.text == draft.text { draft = DiscussionDraft() }
                if let fresh = delivery.thread { receive(fresh) }
                else { await refresh() }
                typing = true
                if request.scope != .clarify { Task { await model.reload() } }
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
        if let saved = model.discussion(key: snapshot.key, run: run.id) { draft = saved }
        typing = true
        await refresh()
        var idle = 0
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            idle += 1
            if !sending && error == nil && (snapshot.openQuestion != nil || idle >= 5) {
                idle = 0
                await refresh()
            }
        }
    }

    private func refresh() async {
        generation += 1
        let token = generation
        do {
            let fresh = try await model.thread(name, run: run.id)
            guard token == generation, !Task.isCancelled else { return }
            receive(fresh)
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            self.error = "\(error)"
        }
    }

    private func receive(_ fresh: AutomationThread) {
        guard fresh.key == snapshot.key, fresh.discussion != nil, fresh.run(run.id)?.state == run.state else {
            error = "This run is gone. Go back and open the conversation again."
            return
        }
        snapshot = fresh
        error = nil
    }
}
