import SwiftUI

/// One line, or a few, to type in, with its name above it.
struct ScheduleField: View {
    let title: String
    @Binding var text: String
    var prompt = ""
    /// What the number counts, at the end of the field.
    var unit: String? = nil
    var isCode = false
    var lines: ClosedRange<Int>? = nil
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
            Text(title).font(Typeface.callout.weight(.medium)).accessibilityHidden(true)
            HStack(spacing: Space.s) {
                entry.labelsHidden().textFieldStyle(.plain).focused($focused)
                    .font(isCode ? Typeface.code : Typeface.body)
                    .accessibilityLabel(title)
                if let unit { Text(unit).font(Typeface.callout).foregroundStyle(Tone.muted) }
            }
            .padding(.horizontal, Space.m).padding(.vertical, Space.s)
            .frame(minHeight: Size.barHeight)
            .fieldWell(focused: focused)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var entry: some View {
        if let lines {
            TextField(title, text: $text, prompt: Text(prompt), axis: .vertical).lineLimit(lines)
        } else {
            TextField(title, text: $text, prompt: Text(prompt)).lineLimit(1)
        }
    }
}

/// When a task runs: the schedule in plain words, a few usual ones to pick, and when to stop it.
struct TaskTimingFields: View {
    @Binding var interval: String
    @Binding var limit: String
    var seconds = false
    /// The words of a schedule the interval alone can't tell, like a time of day.
    var words: String? = nil
    @State private var custom = false

    private static let presets = [("15", "15 min"), ("60", "Hourly"), ("360", "6 hours"), ("1440", "Daily"), ("10080", "Weekly")]

    private var preset: String {
        !custom && Self.presets.contains(where: { $0.0 == interval }) ? interval : "custom"
    }

    private var plainWords: String {
        if let words { return words }
        guard let minutes = Int(interval.trimmingCharacters(in: .whitespaces)), minutes > 0 else { return "How often?" }
        return ScheduleWhen.interval(minutes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(plainWords).font(Typeface.title).lineLimit(1)
            HStack(spacing: Space.xs) {
                ForEach(Self.presets, id: \.0) { entry in chip(entry.1, value: entry.0) }
                chip("Custom", value: "custom")
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Repeat")
            HStack(alignment: .top, spacing: Space.m) {
                if preset == "custom" { ScheduleField(title: "Repeat every", text: $interval, unit: "minutes") }
                ScheduleField(title: "Stop it after", text: $limit, unit: seconds ? "seconds" : "minutes")
                    .help("The time limit for the whole run")
            }
        }
        .padding(Space.l)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
    }

    private func chip(_ title: String, value: String) -> some View {
        TimingChip(title: title, words: Int(value).map(ScheduleWhen.interval) ?? "Custom interval", selected: value == preset) {
            custom = value == "custom"
            if !custom { interval = value }
        }
    }
}

private struct TimingChip: View {
    let title: String
    /// The whole of it, for the tooltip and VoiceOver.
    let words: String
    let selected: Bool
    let choose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            Text(title).font(Typeface.callout.weight(.medium)).lineLimit(1).fixedSize()
                .foregroundStyle(selected || hovering ? Tone.text : Tone.muted)
                .padding(.horizontal, Space.s).frame(maxWidth: .infinity, minHeight: Size.button)
                .background(selected || hovering ? Tone.raised : Tone.surface, in: Capsule())
                .overlay(CapsuleEdge().ink(selected ? Tone.focus : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(words)
        .accessibilityLabel(words)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct GoalAttempts: View {
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text("At most this many attempts").font(Typeface.callout.weight(.medium))
                Spacer()
                if let turns = ScheduleDraft.maxGoalTurns(selection) {
                    Text("Up to \(turns) Codex turns per run")
                        .font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
                        .help("Uses your account for planning, editing and review. A turn can make multiple model requests.")
                }
            }
            SegmentedTabs(options: ScheduleDraft.goalAttempts.map { (String($0), String($0)) }, selection: $selection)
                .accessibilityLabel("Maximum attempts per run")
        }
    }
}

struct ScheduleTimingView: View {
    let task: ScheduledTask
    let model: ScheduledTasksModel
    let onDone: () -> Void
    @State private var timing: ScheduleTiming
    @State private var saving = false
    @State private var error: String?

    init(task: ScheduledTask, model: ScheduledTasksModel, onDone: @escaping () -> Void) {
        self.task = task
        self.model = model
        self.onDone = onDone
        _timing = State(initialValue: ScheduleTiming(task))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(spacing: Space.s) {
                Text("Schedule of \(task.name)").font(Typeface.title).lineLimit(1).truncationMode(.middle)
                Spacer()
                StatePill(text: task.enabled ? "On" : "Paused", tint: task.enabled ? Palette.running : Tone.muted)
            }
            TaskTimingFields(interval: $timing.everyMinutes, limit: $timing.timeout, seconds: timing.usesSeconds,
                             // Left as it is, it keeps its time of day.
                             words: Int(timing.everyMinutes) == task.everyMinutes ? task.intervalText : nil)
            if task.mode == "goal" {
                GoalAttempts(selection: Binding(get: { timing.attempts ?? "" }, set: { timing.attempts = $0 }))
            }
            Text(effect).font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(Typeface.callout).foregroundStyle(Palette.failed).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel", action: onDone).buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save schedule", action: save)
                    .buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
                    .disabled(timing == ScheduleTiming(task))
            }
        }.padding(Space.xl).frame(width: 470).background(Tone.deep).foregroundStyle(Tone.text)
            .disabled(saving).interactiveDismissDisabled(saving)
    }

    private var effect: String {
        if !task.enabled { return "The timer stays paused. You can still run it yourself." }
        if Int(timing.everyMinutes) != task.everyMinutes { return "The new schedule starts when you save." }
        return "The next run stays at its scheduled time."
    }

    private func save() {
        guard !saving else { return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await model.adjust(task, timing: timing)
                onDone()
            } catch {
                self.error = (error as? ScheduleDraft.Problem)?.message ?? "\(error)"
            }
        }
    }
}
