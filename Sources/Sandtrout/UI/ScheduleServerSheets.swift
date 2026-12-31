import AppKit
import SwiftUI

/// What the last run said at its end.
struct ScheduleResultView: View {
    let schedule: ServerSchedule
    let model: ServerSchedulesModel
    let onDone: () -> Void
    @State private var result: ServerSchedulesModel.RunResult?
    @State private var problem: String?
    @State private var isLoading = false

    private var isRunning: Bool { result?.run?.state == .running }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text(schedule.title).font(Typeface.title).lineLimit(1)
                if let run = result?.run {
                    StatePill(text: run.stateText, tint: run.state.tint)
                    Text(run.ageText(now: Date())).font(Typeface.callout).foregroundStyle(Tone.muted)
                }
                Spacer(minLength: Space.m)
                if isLoading { ProgressView().controlSize(.small) }
            }
            ScrollView {
                Text(verbatim: text).font(Typeface.body).foregroundStyle(result?.text.isEmpty == false ? Tone.text : Tone.muted)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(Space.m)
            }
            .well()
            if let problem { ScheduleProblem(text: problem) }
            HStack(spacing: Space.s) {
                Spacer()
                Button("Refresh") { Task { await load() } }.buttonStyle(.secondaryAction).disabled(isLoading).keyboardShortcut("r")
                Button("Done", action: onDone).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl).frame(width: 620, height: 420).background(Tone.deep).foregroundStyle(Tone.text)
        .onExitCommand(perform: onDone)
        .task { await load() }
        .task(id: isRunning) {
            while isRunning, problem == nil {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await load()
            }
        }
    }

    private var text: String {
        guard let result else { return isLoading ? "Asking your server…" : "" }
        if !result.text.isEmpty { return result.text }
        guard let run = result.run else { return "It hasn’t run yet, so there is no result." }
        return run.state == .running ? "It is running now. What it says shows here when it ends." : "This run said nothing."
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do { (result, problem) = (try await model.result(of: schedule), nil) } catch { problem = ServerSchedulesModel.sentence(error) }
    }
}

/// Changes a task: what it does and when, each in its own words.
struct ScheduleEditView: View {
    let schedule: ServerSchedule
    let model: ServerSchedulesModel
    let onDone: () -> Void
    @State private var brief: String
    @State private var when: String
    @State private var kind: SessionKind
    @State private var stopAfter: Int
    @State private var isSaving = false
    @State private var problem: String?

    init(schedule: ServerSchedule, model: ServerSchedulesModel, onDone: @escaping () -> Void) {
        (self.schedule, self.model, self.onDone) = (schedule, model, onDone)
        _brief = State(initialValue: schedule.brief ?? "")
        _when = State(initialValue: schedule.when.words)
        _kind = State(initialValue: schedule.kind ?? .claude)
        _stopAfter = State(initialValue: schedule.stopAfter)
    }

    var body: some View {
        let read = Self.time(when, now: schedule.when)
        return VStack(alignment: .leading, spacing: Space.m) {
            Text("Edit \(schedule.title)").font(Typeface.title).lineLimit(1)
            ScheduleField(title: "What should it do?", text: $brief, lines: 3...10)
            ScheduleField(title: "When", text: $when, prompt: "every morning at 9")
            Text(read.when?.text() ?? read.problem).font(Typeface.callout).foregroundStyle(read.when == nil ? Palette.attention : Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.l) {
                HStack(spacing: Space.s) {
                    Text("Maker").font(Typeface.body)
                    GlowChoice("Maker", selection: $kind, options: [SessionKind.claude, .codex].map { .init($0, $0.displayName) }).fixedSize()
                }
                HStack(spacing: Space.s) {
                    Text("Stop after").font(Typeface.body)
                    GlowChoice("Stop after", selection: $stopAfter,
                               options: Set([5, 10, 20, 30, 60, schedule.stopAfter]).sorted().map { .init($0, "\($0) min") }).fixedSize()
                }
            }
            if let problem { ScheduleProblem(text: problem) }
            HStack(spacing: Space.s) {
                if isSaving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: onDone).buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Button("Save") { save(read.when) }.buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
                    .disabled(read.when == nil || brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || brief.count > ScheduleRequest.mostBrief)
            }
        }
        .padding(Space.xl).frame(width: 520).background(Tone.deep).foregroundStyle(Tone.text)
        .disabled(isSaving).interactiveDismissDisabled(isSaving)
    }

    /// Words left as they were keep the time exactly, also one in another time zone.
    static func time(_ words: String, now: ScheduleWhen, zone: String = ScheduleClock.zoneHere) -> (when: ScheduleWhen?, problem: String) {
        if words.trimmingCharacters(in: .whitespaces) == now.words { return (now, "") }
        let read = ScheduleWords(words, zone: zone)
        if let problem = read.problem { return (nil, problem) }
        guard let when = read.when, read.brief.isEmpty else { return (nil, "Write only when it runs, like “every morning at 9” or “every 2 hours”.") }
        return (when, "")
    }

    private func save(_ when: ScheduleWhen?) {
        guard let when, !isSaving else { return }
        isSaving = true
        Task {
            problem = await model.save(schedule, brief: brief, when: when, kind: kind, stopAfter: stopAfter)
            isSaving = false
            if problem == nil { onDone() }
        }
    }
}

/// An agent that isn't signed in on the server, and the one command that helps.
struct ScheduleSignInView: View {
    let kind: SessionKind
    let model: ServerSchedulesModel
    let onDone: () -> Void

    private var command: String { kind == .codex ? "codex login --device-auth" : "claude auth login" }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Sign in to \(kind.displayName) on your server").font(Typeface.title)
            Text("Its scheduled tasks fail until you do. Open a shell on your server and run this. It shows a link to open here.")
                .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(command).font(Typeface.codeSmall).textSelection(.enabled)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .buttonStyle(.secondaryAction)
            }
            .padding(.leading, Space.m).padding([.vertical, .trailing], Space.xs + Space.xxs).well()
            HStack {
                Spacer()
                Button("Done") { Task { await model.reload() }; onDone() }.buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl).frame(width: 460).background(Tone.deep).foregroundStyle(Tone.text)
        .onExitCommand(perform: onDone)
    }
}

private struct ScheduleProblem: View {
    let text: String
    var body: some View {
        Text(text).font(Typeface.callout).foregroundStyle(Palette.failed).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}
