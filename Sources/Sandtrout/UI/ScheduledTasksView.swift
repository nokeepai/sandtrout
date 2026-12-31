import AppKit
import SwiftUI

/// The tasks the automation host runs on a timer: when each runs next, how the last run went, and
/// Run now, on or off, and its log.
struct ScheduledTasksView: View {
    @ObservedObject var model: ScheduledTasksModel
    @State private var cancelling: ScheduledTask?
    @State private var stopping: ScheduledTask?
    @State private var query = ""
    @State private var filter = Filter.all
    @FocusState private var finding: Bool
    /// The clock of the rows starts here once, so typing in the search doesn't move it.
    @State private var opened = Date()

    private enum Filter { case all, active, attention }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            header
            if model.readAt == nil {
                connection
            } else {
                if let problem = model.message { warning(problem) }
                content
            }
        }
        .padding(Space.xl)
        // Wider than this the buttons are too far from the name they belong to.
        .frame(maxWidth: 1240)
        .frame(minWidth: 760, maxWidth: .infinity, minHeight: 380)
        .background(Tone.deep)
        .foregroundStyle(Tone.text)
        .task { await model.keepFresh() }
        .sheet(item: $model.panel, onDismiss: model.panelDismissed) { sheet in
            switch sheet {
            case .newTask(let seed):
                NewScheduledTaskView(model: model, fromActivity: seed, onCreated: { name in
                    resetFilters()
                    if !model.tasks.contains(where: { $0.name == name && $0.isAutomation }) {
                        query = name
                    }
                }, onDone: { model.panel = nil })
            case .log(let name): ScheduleLogView(name: name, model: model) { model.panel = nil }
            case .automation(let task):
                AutomationThreadView(name: task.name, model: model, mode: task.mode, onDone: { model.panel = nil },
                                     openDiscussion: task.questionRun)
            case .timing(let task):
                ScheduleTimingView(task: task, model: model) { model.panel = nil }
            }
        }
        .confirmationDialog("Cancel the queued run?", isPresented: Binding(
            get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }
        ), presenting: cancelling) { task in
            Button("Cancel queued run", role: .destructive) { Task { await model.cancelQueued(task) } }
        } message: { task in
            Text("\(task.name) won’t run now. Its timer stays as it is, and your saved notes go to its next run.")
        }
        .confirmationDialog("Stop this run?", isPresented: Binding(
            get: { stopping != nil }, set: { if !$0 { stopping = nil } }
        ), presenting: stopping) { task in
            Button("Stop run", role: .destructive) { Task { await model.stop(task) } }
        } message: { task in
            Text("\(task.name) ends now. What it already changed stays, its log is kept and its timer stays as it is.")
        }
    }

    private var header: some View {
        PlaceHeader(title: "Scheduled tasks", detail: "Runs one task at a time, even while your Mac sleeps.") {
            if model.isLoading, model.readAt != nil { ProgressView().controlSize(.small) }
            Label("Automation VM", systemImage: "server.rack").labelStyle(CompactLabelStyle())
                .font(Typeface.callout).foregroundStyle(Palette.working).fixedSize()
                .help(ScheduleClient.host)
            Button { Task { await model.reload() } } label: {
                Label("Refresh", systemImage: "arrow.clockwise").labelStyle(CompactLabelStyle())
            }
            .buttonStyle(.secondaryAction).disabled(model.isLoading || !model.busy.isEmpty).keyboardShortcut("r")
            Button { model.panel = .newTask(nil) } label: {
                Label(model.newDraft != nil ? "Continue draft" : model.canChange ? "New task" : "Draft task",
                      systemImage: model.newDraft != nil ? "pencil" : "plus").labelStyle(CompactLabelStyle())
            }.buttonStyle(.primaryAction).keyboardShortcut("n")
        }
    }

    private var connection: some View {
        VStack(spacing: Space.m) {
            if let message = model.message {
                Image(systemName: "exclamationmark.triangle").font(Typeface.title).foregroundStyle(Palette.attention)
                Text("Sandtrout can’t show your scheduled tasks right now").font(Typeface.headline)
                Text(message).font(Typeface.callout).foregroundStyle(Tone.muted)
                    .multilineTextAlignment(.center).textSelection(.enabled).frame(maxWidth: 460)
                HStack(spacing: Space.s) {
                    Button("Server settings…") { AccountsController.shared.show(.cloud) }
                        .buttonStyle(.secondaryAction)
                    Button("Try again") { Task { await model.reload() } }
                        .buttonStyle(.secondaryAction).disabled(model.isLoading)
                }
                Text("You can already write a task. It stays on this Mac as a draft until the VM is back.")
                    .font(Typeface.caption).foregroundStyle(Tone.muted)
            } else {
                ProgressView().controlSize(.small)
                Text("Asking the automation VM…").font(Typeface.callout).foregroundStyle(Tone.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func warning(_ message: String) -> some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.attention)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("This list may be out of date. Refresh to try again.").font(Typeface.headline)
                Text(message).textSelection(.enabled).lineLimit(3).help(message)
            }
        }
        .font(Typeface.callout).padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .needsYou(true)
    }

    @ViewBuilder private var content: some View {
        if model.tasks.isEmpty {
            VStack(spacing: Space.m) {
                EmptyMessage(symbol: "clock", title: "No scheduled tasks yet",
                             detail: "A task can reach a goal, look into something or run a command. It starts paused, so you can try it first.")
                    .fixedSize(horizontal: false, vertical: true)
                Button(model.newDraft == nil ? "Write the first one" : "Continue draft") { model.panel = .newTask(nil) }
                    .buttonStyle(.secondaryAction)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            VStack(spacing: Space.m) {
                filters
                TimelineView(.periodic(from: opened, by: 15)) { context in
                    table(now: model.message == nil ? context.date : model.readAt ?? context.date)
                }
                footer
            }
        }
    }

    private var filters: some View {
        HStack(spacing: Space.l) {
            SegmentedTabs(options: [
                (.all, "All \(model.tasks.count)"),
                (.active, "In progress \(model.tasks.filter(\.isBusy).count)"),
                (.attention, "Needs attention \(model.tasks.filter(\.needsAttention).count)")
            ], selection: $filter, style: .underline)
            Spacer(minLength: 0)
            HStack(spacing: Space.xs) {
                Image(systemName: "magnifyingglass").foregroundStyle(Tone.muted)
                TextField("Find task or folder", text: $query).textFieldStyle(.plain).focused($finding)
                    .accessibilityLabel("Find task or folder")
                if !query.isEmpty {
                    IconButton(symbol: "xmark.circle.fill", help: "Clear search") { query = "" }
                }
            }
            .font(Typeface.callout)
            .padding(.horizontal, Space.m)
            .frame(width: 220, height: Size.barHeight)
            .fieldWell(focused: finding)
        }
    }

    private var visible: [ScheduledTask] {
        model.tasks.filter { task in
            guard task.matches(query) else { return false }
            switch filter {
            case .all: return true
            case .active: return task.isBusy
            case .attention: return task.needsAttention
            }
        }
    }

    private var columns: some View {
        HStack(spacing: Space.m) {
            Text("Task").frame(maxWidth: .infinity, alignment: .leading)
            Text("Schedule").frame(width: ScheduledTaskColumns.schedule, alignment: .leading)
            Text("Latest run").frame(width: ScheduledTaskColumns.run, alignment: .leading)
            Text("Timer").frame(width: ScheduledTaskColumns.timer, alignment: .leading)
            Text("Actions").frame(width: ScheduledTaskColumns.actions, alignment: .leading)
        }
        .font(Typeface.caption).foregroundStyle(Tone.muted)
        .padding(.horizontal, Space.s)
        .frame(height: Size.barHeight)
        // Solid: the rows scroll under it.
        .background(Tone.deep)
        .overlay(alignment: .bottom) { Hairline() }
    }

    @ViewBuilder private func table(now: Date) -> some View {
        let shown = visible
        if shown.isEmpty {
            VStack(spacing: Space.m) {
                Text("No matching tasks").font(Typeface.headline)
                Button("Show all") { resetFilters() }.buttonStyle(.secondaryAction)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ScheduleTimeline(items: shown.map { .init(title: $0.name, task: $0) }, readAt: model.readAt ?? now)
                        .equatable()
                        .padding(.bottom, Space.s)
                    Section {
                        ForEach(shown) { task in
                            row(task, now: now)
                            if task.id != shown.last?.id { Hairline() }
                        }
                    } header: { columns }
                }
            }
        }
    }

    private var footer: some View {
        let shown = visible
        return HStack {
            if shown.count == model.tasks.count {
                let enabled = shown.filter(\.enabled).count
                Text("\(enabled) on a timer, \(shown.count - enabled) paused")
            } else {
                Text("\(shown.count) of \(model.tasks.count) tasks")
            }
            Spacer()
            if let stamp = model.readAt {
                Text("Checked at \(stamp.formatted(date: .omitted, time: .standard))")
            }
        }
        .font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
    }

    private func resetFilters() {
        query = ""
        filter = .all
    }

    private func row(_ task: ScheduledTask, now: Date) -> some View {
        ScheduledTaskRow(facts: .init(task: task, now: now, isBusy: model.busy.contains(task.name), canChange: model.canChange)) { act in
            switch act {
            case .run: Task { await model.run(task) }
            case .cancel: cancelling = task
            case .stop: stopping = task
            case .read: model.panel = task.isAutomation ? .automation(task) : .log(task.name)
            case .timing: model.panel = .timing(task)
            case .seen(let seen): Task { await model.markSeen(seen, task) }
            case .enable(let on): Task { await model.setEnabled(on, task) }
            }
        }
        .equatable()
    }
}

/// Shared by the column titles and the rows, so they line up.
private enum ScheduledTaskColumns {
    static let schedule: CGFloat = 132
    static let run: CGFloat = 132
    static let timer: CGFloat = 40
    static let actions: CGFloat = 176
}

/// One task. It gets facts and not the model, so only the rows whose facts changed are drawn again.
private struct ScheduledTaskRow: View, Equatable {
    struct Facts: Equatable {
        let task: ScheduledTask
        let now: Date
        let isBusy: Bool
        let canChange: Bool
    }

    enum Act { case run, cancel, stop, read, timing, seen(Bool), enable(Bool) }

    let facts: Facts
    let act: (Act) -> Void
    @State private var hovering = false

    nonisolated static func == (a: ScheduledTaskRow, b: ScheduledTaskRow) -> Bool { a.facts == b.facts }

    private var task: ScheduledTask { facts.task }
    private var now: Date { facts.now }

    /// A result marked as seen needs no more advice.
    private var advice: String? {
        if task.seen == true, !task.isBusy { return nil }
        return ScheduleAdvice.text(for: task, now: now, result: task.isAutomation ? "Open" : "Log")
    }

    var body: some View {
        let advice = self.advice, isLit = task.needsAttention || advice != nil
        return VStack(alignment: .leading, spacing: Space.s) {
            cells
            if let advice { ScheduleAdviceLine(text: advice) }
        }
        .padding(.vertical, Space.m).padding(.horizontal, Space.s)
        .background(hovering && !isLit ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        // What waits for a look stands out before anything is read.
        .needsYou(isLit)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var cells: some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    Text(task.name).font(Typeface.headline).truncationMode(.middle)
                    if task.isAutomation { Tag(text: task.modeName, tint: Palette.working) }
                }
                Text("~/\(task.cwd)").font(Typeface.codeSmall).foregroundStyle(Tone.muted).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help("\(task.modeName) · \(task.name) in ~/\(task.cwd)")
            timing.frame(width: ScheduledTaskColumns.schedule, alignment: .leading)
            lastRun.frame(width: ScheduledTaskColumns.run, alignment: .leading)
            Toggle("Run \(task.name) on its timer", isOn: Binding(
                get: { task.enabled }, set: { on in act(.enable(on)) }))
                .labelsHidden().toggleStyle(.inkSwitch).frame(width: ScheduledTaskColumns.timer, alignment: .leading)
                .disabled(!facts.canChange || facts.isBusy)
            actions.frame(width: ScheduledTaskColumns.actions, alignment: .leading)
        }
        .lineLimit(1).font(Typeface.callout)
    }

    private var timing: some View {
        let editable = task.controlId != nil && !task.isBusy && facts.canChange && !facts.isBusy
        return Button { act(.timing) } label: {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.xs) {
                    Text(task.intervalText).foregroundStyle(task.enabled ? Tone.text : Tone.muted)
                    if editable {
                        Image(systemName: "pencil").font(Typeface.caption).foregroundStyle(Tone.muted)
                            .accessibilityHidden(true)
                    }
                }
                Text(task.queued ? "Queued" : task.enabled ? task.nextText(now: now) : "Paused")
                    .foregroundStyle(task.queued ? Palette.working : Tone.muted)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!editable)
            .accessibilityLabel("\(task.name), \(task.intervalText), \(task.nextText(now: now))")
            .accessibilityHint(editable ? "Edit the schedule" : "Can’t be edited right now")
            .help((editable ? "Edit schedule · " : "") + "Time limit \(task.timeoutSeconds / 60)m \(task.timeoutSeconds % 60)s")
    }

    @ViewBuilder private var lastRun: some View {
        if let question = task.questionRun {
            VStack(alignment: .leading, spacing: Space.xs) {
                Label("Discussion", systemImage: "bubble.left.and.bubble.right")
                    .labelStyle(CompactLabelStyle()).fontWeight(.medium).foregroundStyle(Palette.working)
                Text("Run #\(question)").foregroundStyle(Tone.muted)
            }.help("Open the question on run #\(question)")
        } else if let run = task.lastRun {
            VStack(alignment: .leading, spacing: Space.xs) {
                Label(run.stateText, systemImage: run.symbol)
                    .labelStyle(CompactLabelStyle()).fontWeight(.medium).foregroundStyle(run.tint)
                HStack(spacing: Space.s) {
                    Text(run.ageText(now: now)).foregroundStyle(Tone.muted)
                    if task.canMarkSeen {
                        let seen = task.seen == true
                        Button(seen ? "Seen ✓" : "Mark seen") { act(.seen(!seen)) }
                        .buttonStyle(.plain).foregroundStyle(Palette.working).fixedSize()
                        .disabled(!facts.canChange || facts.isBusy)
                        .accessibilityLabel(seen ? "Return \(task.name) to Needs attention" : "Mark \(task.name) run \(run.id) as seen")
                        .help(seen ? "Show this result in Needs attention again" :
                                 "Takes this result out of Needs attention. The run and its history stay.")
                    }
                }
            }
            .help("\(run.stateText) · started \(run.startedAt.formatted(date: .abbreviated, time: .shortened))")
        } else {
            Text("Never run").foregroundStyle(Tone.muted)
        }
    }

    private var actions: some View {
        HStack(spacing: Space.s) {
            running
            reading
            if facts.isBusy { ProgressView().controlSize(.mini) }
        }
        .buttonStyle(.secondaryAction)
    }

    @ViewBuilder private var running: some View {
        if task.queued && task.controlId != nil {
            Button("Cancel") { act(.cancel) }
                .disabled(!facts.canChange || facts.isBusy)
                .accessibilityLabel("Cancel the queued run of \(task.name)")
        } else if task.canStop {
            Button("Stop") { act(.stop) }
                .buttonStyle(.destructiveAction)
                .disabled(!facts.canChange || facts.isBusy)
                .accessibilityLabel("Stop the run of \(task.name)")
        } else {
            Button("Run now") { act(.run) }
                .disabled(!facts.canChange || task.isBusy || facts.isBusy)
                .accessibilityLabel("Run \(task.name) now")
        }
    }

    @ViewBuilder private var reading: some View {
        if task.isAutomation {
            Button(task.questionRun != nil ? "Chat" : task.lastRun?.goalPhase == "review" ? "Review" : "Open") { act(.read) }
            .accessibilityLabel("Open \(task.name)")
        } else {
            Button("Log") { act(.read) }
                .disabled(task.lastRun == nil)
                .accessibilityLabel("Show the log of \(task.name)")
        }
    }
}

extension ScheduledTask.Run {
    var symbol: String {
        switch goalPhase {
        case "review": return "doc.text.magnifyingglass"
        case "blocked": return "questionmark.circle"
        case "unchanged": return "equal.circle"
        case "measuring", "comparing", "confirming": return "magnifyingglass"
        default: return state.symbol
        }
    }

    var tint: Color {
        switch goalPhase {
        case "blocked": return Palette.attention
        case "unchanged": return Tone.muted
        default: return state.tint
        }
    }
}

extension ScheduledTask.Run.State {
    var symbol: String {
        switch self {
        case .running: return "play.circle"
        case .succeeded: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .timedOut: return "timer"
        case .interrupted: return "pause.circle"
        }
    }

    var tint: Color {
        switch self {
        case .running: return Palette.working
        case .succeeded: return Palette.running
        case .failed, .timedOut: return Palette.failed
        case .interrupted: return Palette.attention
        }
    }
}

/// What the newest run printed.
private struct ScheduleLogView: View {
    let name: String
    let model: ScheduledTasksModel
    let onDone: () -> Void
    @State private var log: ScheduleLog?
    @State private var problem: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text("Last run of \(name)").font(Typeface.title).lineLimit(1)
                if let run = log?.run { StatePill(text: run.stateText, tint: run.state.tint) }
                Spacer(minLength: Space.m)
                if loading { ProgressView().controlSize(.small) }
            }
            ScrollView {
                Text(verbatim: text)
                    .font(Typeface.codeSmall).foregroundStyle(log?.log.isEmpty == false ? Tone.text : Tone.muted)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(Space.m)
            }
            .well()
            if let problem {
                Text(problem).font(Typeface.callout).foregroundStyle(Palette.failed)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Space.s) {
                Spacer()
                Button("Refresh") { Task { await load() } }.buttonStyle(.secondaryAction).disabled(loading)
                Button("Done", action: onDone).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl)
        .frame(width: 680, height: 460)
        .background(Tone.deep).foregroundStyle(Tone.text)
        .task { await load() }
        .task(id: log?.run?.state == .running && problem == nil) {
            while log?.run?.state == .running, problem == nil {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled else { return }
                await load()
            }
        }
    }

    private var text: String {
        guard let log else { return loading ? "Loading…" : "" }
        guard let run = log.run else { return "This task hasn’t run yet." }
        if !log.log.isEmpty { return log.log }
        return run.state == .running ? "The output shows here when the run ends." : "This run printed nothing."
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do { (log, problem) = (try await model.log(of: name), nil) } catch { problem = "\(error)" }
    }
}
