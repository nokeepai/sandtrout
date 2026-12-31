import AppKit
import SwiftUI

/// The tasks on the owner's server: one sentence makes a new one, and each row says how the last run
/// went and when the next one is.
struct ServerSchedulesView: View {
    @ObservedObject var model: ServerSchedulesModel
    @State private var deleting: ServerSchedule?
    @FocusState private var isWriting: Bool
    /// The clock of the rows starts here once, so typing a new task doesn't move it.
    @State private var opened = Date()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                header
                if model.readAt == nil {
                    if let problem = model.problem { unreachable(problem) } else { waiting }
                } else {
                    if let problem = model.problem { ScheduleNotice(title: "No news from your server. Sandtrout keeps asking.", detail: problem) }
                    if !model.workerIsOnline {
                        ScheduleNotice(title: "Nothing starts: the scheduler on your server isn’t running.", detail: "Run this on the server:",
                                       command: "systemctl --user enable --now tako-schedule")
                    }
                    ScheduleComposer(model: model, isWriting: $isWriting)
                    tasks
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Tone.deep)
        .foregroundStyle(Tone.text)
        .task { await model.loadProjects() }
        .task { await model.keepFresh() }
        .sheet(item: $model.panel) { panel in
            switch panel {
            case .result(let schedule): ScheduleResultView(schedule: schedule, model: model) { model.panel = nil }
            case .edit(let schedule): ScheduleEditView(schedule: schedule, model: model) { model.panel = nil }
            case .signIn(let kind): ScheduleSignInView(kind: kind, model: model) { model.panel = nil }
            }
        }
        .confirmationDialog("Delete this task?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { schedule in
            Button("Delete \(schedule.title)", role: .destructive) { Task { await model.delete(schedule) } }
        } message: { _ in
            Text("Its schedule and its results are deleted. What it already changed in the project stays.")
        }
    }

    private var header: some View {
        // Amber moves on to Turn on as soon as something is written.
        let isBlank = model.request.words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return PlaceHeader(title: "Scheduled tasks", detail: news + "They run on your server, even while your Mac sleeps.") {
            if model.isLoading, model.readAt != nil { ProgressView().controlSize(.small) }
            Button("Refresh") { Task { await model.reload() } }
                .buttonStyle(.secondaryAction).disabled(model.isLoading).keyboardShortcut("r")
            Button { isWriting = true } label: {
                Label("New task", systemImage: "plus").labelStyle(CompactLabelStyle())
            }
            .buttonStyle(PanelButtonStyle(role: isBlank ? .primary : .secondary))
            .disabled(model.readAt == nil).keyboardShortcut("n")
        }
    }

    private var waiting: some View {
        HStack(spacing: Space.s) {
            ProgressView().controlSize(.small)
            Text("Asking your server…").font(Typeface.callout).foregroundStyle(Tone.muted)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    private func unreachable(_ problem: String) -> some View {
        VStack(spacing: Space.m) {
            EmptyMessage(symbol: "bolt.horizontal.circle", title: "Sandtrout can’t show your scheduled tasks right now", detail: problem + " Tasks that are on keep running on the server.")
                .textSelection(.enabled)
            HStack(spacing: Space.s) {
                Button("Server settings…") { AccountsController.shared.show(.cloud) }.buttonStyle(.secondaryAction)
                Button("Try again") { Task { await model.reload() } }.buttonStyle(.secondaryAction).disabled(model.isLoading)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var tasks: some View {
        if let notice = model.notice { note(notice, tint: Palette.failed) }
        if model.schedules.isEmpty {
            empty
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ServerScheduleColumns()
                // The words count on while no news comes, but only as far as the news goes.
                TimelineView(.periodic(from: opened, by: 15)) { context in
                    LazyVStack(spacing: 0) {
                        ForEach(model.schedules) { schedule in
                            row(schedule, now: model.problem == nil ? context.date : model.readAt ?? context.date)
                            if schedule.id != model.schedules.last?.id { Hairline() }
                        }
                    }
                }
            }
            .opacity(model.problem == nil ? 1 : 0.6)
            ScheduleTimeline(items: model.schedules.map { .init(title: BrainWords.clean($0.title), task: $0.task) }, readAt: model.readAt ?? .now)
                .equatable()
                .opacity(model.problem == nil ? 1 : 0.6)
            footer
        }
    }

    /// The answer first: what went wrong, else what runs, else what comes next.
    private var news: String {
        // Old news isn't said as if it were true now.
        guard model.readAt != nil, model.problem == nil else { return "" }
        let tones = model.schedules.map(\.tone)
        let waiting = tones.filter { $0 == .needsYou }.count, bad = tones.filter { $0 == .bad }.count
        let trouble = [waiting > 0 ? "\(waiting) need\(waiting == 1 ? "s" : "") you" : nil, bad > 0 ? "\(bad) went wrong" : nil].compactMap { $0 }
        if !trouble.isEmpty { return trouble.joined(separator: ", ") + ". " }
        if model.schedules.contains(where: { $0.task.lastRun?.state == .running }) { return "One is running now. " }
        guard model.workerIsOnline, let next = model.schedules.filter(\.task.enabled).compactMap(\.task.nextAt).min(), next > .now else { return "" }
        return "Next run \(ServerSchedule.day(next, now: .now, calendar: .current, locale: .current)). "
    }

    private func row(_ schedule: ServerSchedule, now: Date) -> some View {
        ServerScheduleRow(facts: .init(schedule: schedule, now: now, isBusy: model.busy.contains(schedule.id), canChange: model.canChange)) { act in
            switch act {
            case .turn(let on): Task { await model.setOn(on, schedule) }
            case .run: Task { await model.runNow(schedule) }
            case .show(let panel): model.panel = panel
            case .delete: deleting = schedule
            }
        }
        .equatable()
    }

    private static let examples = ["Read the error log every morning at 9 and tell me what is new",
                                   "Update the packages every Monday at 8 and run the tests",
                                   "Check the docs against the code every Friday at 16:00"]

    /// The next step is a click: an example goes into the field, and nothing is made before Turn on.
    private var empty: some View {
        VStack(spacing: Space.l) {
            EmptyMessage(symbol: "clock", title: "No scheduled tasks yet", detail: "Write one above, or start from one of these.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: Space.s) {
                ForEach(Self.examples, id: \.self) { example in
                    Button(example) {
                        model.request.words = example
                        isWriting = true
                    }
                    .buttonStyle(.secondaryAction)
                    // What is being written is never replaced.
                    .disabled(!model.request.words.isEmpty || model.making != nil)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        let on = model.schedules.filter(\.task.enabled).count
        return HStack {
            Text("\(on) on a timer, \(model.schedules.count - on) paused")
            Spacer()
            if let stamp = model.readAt { Text("Checked at \(stamp.formatted(date: .omitted, time: .shortened))") }
        }
        .font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
    }

    private func note(_ text: String, tint: Color) -> some View {
        Text(text).font(Typeface.callout).foregroundStyle(tint).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

/// The titles over the rows. Both take their widths from here, so they line up.
private struct ServerScheduleColumns: View {
    static let schedule: CGFloat = 140
    static let run: CGFloat = 168
    static let timer: CGFloat = 40
    static let actions: CGFloat = 150

    var body: some View {
        HStack(spacing: Space.m) {
            Text("Task").frame(maxWidth: .infinity, alignment: .leading)
            Text("Schedule").frame(width: Self.schedule, alignment: .leading)
            Text("Latest run").frame(width: Self.run, alignment: .leading)
            Text("Timer").frame(width: Self.timer, alignment: .leading)
            Color.clear.frame(width: Self.actions, height: 0)
        }
        .font(Typeface.caption).foregroundStyle(Tone.muted)
        .padding(.horizontal, Space.s)
        .frame(height: Size.barHeight)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

/// One task. It gets facts and not the model, so writing a new task draws no row again.
private struct ServerScheduleRow: View, Equatable {
    struct Facts: Equatable {
        let schedule: ServerSchedule
        let now: Date
        let isBusy: Bool
        let canChange: Bool
    }

    enum Act { case turn(Bool), run, show(ServerSchedulesModel.Panel), delete }

    let facts: Facts
    let act: (Act) -> Void
    @State private var hovering = false

    nonisolated static func == (a: ServerScheduleRow, b: ServerScheduleRow) -> Bool { a.facts == b.facts }

    private var schedule: ServerSchedule { facts.schedule }
    private var canChange: Bool { facts.canChange && schedule.isOurs && !facts.isBusy }

    private var advice: String? {
        if schedule.needsSignIn, !schedule.task.isBusy { return "Fix shows the one command that signs it in." }
        // A task that is off and only once went wrong waits for nobody.
        guard schedule.isOurs, schedule.task.enabled || schedule.task.isBusy || schedule.tone == .needsYou else { return nil }
        return ScheduleAdvice.text(for: schedule.task, now: facts.now, result: "Result")
    }

    var body: some View {
        let advice = self.advice, isLit = advice != nil || schedule.tone == .needsYou
        return VStack(alignment: .leading, spacing: Space.s) {
            cells
            if let advice { ScheduleAdviceLine(text: advice) }
        }
        .font(Typeface.callout)
        .padding(.vertical, Space.m).padding(.horizontal, Space.s)
        .background(hovering && !isLit ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .needsYou(isLit)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var cells: some View {
        HStack(spacing: Space.m) {
            about
            Toggle("Run \(schedule.title) on its schedule", isOn: Binding(get: { schedule.task.enabled }, set: { act(.turn($0)) }))
                .labelsHidden().toggleStyle(.inkSwitch)
                // A running task can be paused, but not turned on again before it is done.
                .disabled(!canChange || !schedule.task.enabled && schedule.task.isBusy)
                .opacity(schedule.isOurs ? 1 : 0).accessibilityHidden(!schedule.isOurs)
                .frame(width: ServerScheduleColumns.timer, alignment: .leading)
            actions.frame(width: ServerScheduleColumns.actions, alignment: .trailing)
        }
    }

    private var about: some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(BrainWords.clean(schedule.title)).font(Typeface.headline)
                Text(worker).foregroundStyle(Tone.muted).truncationMode(.middle)
            }
            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(schedule.when.text()).foregroundStyle(schedule.task.enabled ? Tone.text : Tone.muted).lineLimit(2)
                Text("Stops after \(schedule.stopAfter) min").foregroundStyle(Tone.muted).lineLimit(1)
            }
            .frame(width: ServerScheduleColumns.schedule, alignment: .leading)
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Circle().fill(schedule.tone.color).frame(width: Size.statusDot, height: Size.statusDot).accessibilityHidden(true)
                Text(schedule.statusText(now: facts.now)).foregroundStyle(statusTint).fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: ServerScheduleColumns.run, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .help(BrainWords.clean(schedule.brief ?? "It wasn’t made in Sandtrout, so you can only look at it here."))
    }

    /// Only what goes on or went wrong has a colour. The words say the same.
    private var statusTint: Color {
        switch schedule.tone {
        case .busy, .bad, .needsYou: return schedule.tone.color
        case .good, .quiet: return Tone.muted
        }
    }

    private var worker: String {
        let project = schedule.project.map { BrainWords.clean(($0 as NSString).lastPathComponent) }
        return [schedule.kind?.displayName, project].compactMap { $0 }.joined(separator: " in ")
    }

    private var actions: some View {
        HStack(spacing: Space.s) {
            if facts.isBusy { ProgressView().controlSize(.mini) }
            if schedule.isOurs {
                if schedule.needsSignIn, let kind = schedule.kind {
                    Button("Fix") { act(.show(.signIn(kind))) }.buttonStyle(.secondaryAction)
                        .accessibilityLabel("Sign in for \(schedule.title)")
                }
                Button("Result") { act(.show(.result(schedule))) }.buttonStyle(.secondaryAction)
                    .disabled(schedule.task.lastRun == nil || !facts.canChange).accessibilityLabel("Show the last result of \(schedule.title)")
                more
            } else {
                Text("Look only").foregroundStyle(Tone.muted)
            }
        }
    }

    private var more: some View {
        Menu {
            Button("Run now") { act(.run) }
            Button("Edit…") { act(.show(.edit(schedule))) }
            Divider()
            Button("Delete…", role: .destructive) { act(.delete) }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(!canChange || schedule.task.isBusy)
        .accessibilityLabel("More for \(schedule.title)")
    }
}

extension ServerSchedule.Tone {
    var color: Color {
        switch self {
        case .good: return Palette.running
        case .busy: return Palette.working
        case .bad: return Palette.failed
        case .needsYou: return Palette.attention
        case .quiet: return Palette.idle
        }
    }
}

/// Something is wrong with the server: what, and the command that helps, ready to copy.
private struct ScheduleNotice: View {
    let title: String
    let detail: String
    var command: String? = nil
    @State private var isCopied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.attention).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(title).font(Typeface.headline)
                Text(detail).foregroundStyle(Tone.muted)
                if let command {
                    HStack(spacing: Space.s) {
                        Text(command).font(Typeface.codeSmall)
                        Button(isCopied ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            isCopied = NSPasteboard.general.setString(command, forType: .string)
                        }
                        .buttonStyle(.secondaryAction).accessibilityLabel("Copy the command")
                    }
                }
            }
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(Typeface.callout).padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .needsYou(true)
    }
}

/// One line until something is written. Then what Sandtrout understood stands under it, before anything is made.
struct ScheduleComposer: View {
    @ObservedObject var model: ServerSchedulesModel
    var isWriting: FocusState<Bool>.Binding

    private var isBlank: Bool { model.request.words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let reading = model.reading
        return VStack(alignment: .leading, spacing: Space.m) {
            TextField("What should run, and when? For example: check harbor’s checkout every morning at 9", text: $model.request.words, axis: .vertical)
                .textFieldStyle(.plain).font(Typeface.body).lineLimit(1...8).focused(isWriting)
                .onSubmit { Task { await model.make() } }
                .accessibilityLabel("What should run, and when?")
                .padding(Space.m)
                .fieldWell(focused: isWriting.wrappedValue)
            if !isBlank {
                VStack(alignment: .leading, spacing: Space.m) {
                    understood(reading)
                    if let text = model.makingProblem { line(text, Palette.failed) } else if let missing = reading.missing { line(missing, Palette.attention) }
                    buttons(reading)
                }
                .padding(.horizontal, Space.m)
            }
        }
        .disabled(model.making != nil)
        .onChange(of: model.request) { model.makingProblem = nil }
    }

    private func line(_ text: String, _ tint: Color) -> some View {
        Text(text).font(Typeface.callout).foregroundStyle(tint).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private func understood(_ reading: ScheduleRequest.Reading) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                if let when = reading.words.when {
                    Text(when.text()).font(Typeface.title).lineLimit(1)
                        .help(reading.words.isTimeAssumed ? "You named no time, so Sandtrout chose this one. Write “at 7” to change it." : "To change this, change the sentence.")
                }
                Spacer(minLength: Space.s)
                projectMenu(reading)
                agentMenu(reading)
                limitMenu(reading)
            }
            .menuStyle(.button).buttonStyle(.secondaryAction)
            if reading.words.isTimeAssumed, reading.words.problem == nil { line("You named no time, so Sandtrout chose this one. Write “at 7” to change it.", Tone.muted) }
        }
    }

    private func projectMenu(_ reading: ScheduleRequest.Reading) -> some View {
        Menu(reading.project.map { "Project: \($0.name)" } ?? "Choose a project") {
            ForEach(model.projects) { project in Button(project.name) { model.request.project = project } }
            if !model.projects.isEmpty { Divider() }
            Button("No project") { model.request.project = .home }
        }
        .fixedSize()
    }

    private func agentMenu(_ reading: ScheduleRequest.Reading) -> some View {
        Menu(reading.kind.displayName) {
            ForEach([SessionKind.claude, .codex]) { kind in Button(kind.displayName) { model.request.kind = kind } }
        }
        .fixedSize().accessibilityLabel("Maker: \(reading.kind.displayName)")
    }

    private func limitMenu(_ reading: ScheduleRequest.Reading) -> some View {
        Menu("Stop after \(reading.stopAfter) min") {
            ForEach([5, 10, 20, 30, 60], id: \.self) { minutes in Button("\(minutes) minutes") { model.request.stopAfter = minutes } }
        }
        .fixedSize()
    }

    private func buttons(_ reading: ScheduleRequest.Reading) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            if let making = model.making {
                ProgressView().controlSize(.small)
                Text(making).font(Typeface.callout).foregroundStyle(Tone.muted)
            } else if reading.words.when != nil, !reading.words.brief.isEmpty {
                line("The maker is told: " + reading.words.brief, Tone.muted).lineLimit(4)
            }
            Spacer(minLength: Space.s)
            Button("Clear") { model.request = ScheduleRequest() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
            Button("Turn on") { Task { await model.make() } }
                .buttonStyle(.primaryAction).keyboardShortcut(.defaultAction).disabled(reading.plan == nil || !model.canChange)
        }
    }
}
