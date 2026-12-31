import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// As high as what is in it, so what follows sits right under a short text. A long one scrolls.
struct FittedScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var height: CGFloat?

    var body: some View {
        ScrollView {
            content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(maxHeight: height ?? .infinity)
    }
}

/// Only the first run needs an introduction. The timer and the one-off action
/// stay separate, even when the owner saves a direction before starting.
struct FirstRunView: View {
    let task: ScheduledTask
    let snapshot: AutomationThread
    let hasDraft: Bool
    let locked: Bool
    let start: () -> Void

    private var status: String {
        if task.queued { return "First run queued" }
        return snapshot.online ? "Try one run" : "The VM’s scheduler is offline"
    }

    private var guidance: String {
        if task.queued { return "You can close this window. What it does shows here as soon as it starts." }
        if !snapshot.online { return "Nothing can start until it is back. Then press Refresh. Opening this window starts nothing." }
        if hasDraft { return "Save or clear your draft first. To start with a new instruction, choose Run with note." }
        let saved = snapshot.pendingNotes?.isEmpty == false ? " Includes your saved notes." : ""
        return "Uses your account for one run. " + (task.enabled ? "The timer stays on." : "The timer stays paused.") + saved
    }

    var body: some View {
        FittedScroll {
            VStack(alignment: .leading, spacing: Space.l) {
                HStack {
                    Label(status, systemImage: task.queued ? "clock" : "play.circle")
                        .labelStyle(CompactLabelStyle()).font(Typeface.title)
                    Spacer()
                    StatePill(text: task.enabled ? "Timer on" : "Timer paused", tint: task.enabled ? Palette.running : Tone.muted)
                }
                VStack(alignment: .leading, spacing: Space.m) {
                    field("VM folder", "~/" + task.cwd)
                    if task.mobile == true { field("Browser", "Offline build and six mobile pages") }
                    field("Repeat", task.intervalText + (task.enabled ? "" : " when enabled"))
                    field("Whole run", task.timeoutSeconds % 60 == 0 ? "\(task.timeoutSeconds / 60) min" : "\(task.timeoutSeconds) s")
                    if let count = task.attempts, let turns = ScheduleDraft.maxGoalTurns(String(count)) {
                        field("Goal", "\(count) attempt\(count == 1 ? "" : "s") · up to \(turns) Codex turns")
                    }
                }
                .padding(Space.l).frame(maxWidth: .infinity, alignment: .leading)
                .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                HStack(spacing: Space.l) {
                    Text(guidance).font(Typeface.body).foregroundStyle(Tone.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !task.queued {
                        Button("Run now", action: start).buttonStyle(.primaryAction)
                            .disabled(locked || hasDraft || !snapshot.canStartFirst(task))
                            .accessibilityHint("Starts one run using your account. The timer is unchanged.")
                    }
                }
            }
            .padding(.vertical, Space.s).padding(.trailing, Space.s)
        }.frame(maxWidth: .infinity)
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text(label).font(Typeface.body).foregroundStyle(Tone.muted).frame(width: 92, alignment: .leading)
            Text(verbatim: value).font(Typeface.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A run keeps its own plan, activity and exact patch. Reading the result never scrolls
/// through a long command log, and inspecting an old run never exposes the live composer.
struct AutomationRunView: View {
    enum Page { case result, activity, plan, patch }
    let name: String
    let snapshot: AutomationThread
    let run: ScheduledTask.Run?
    let mode: String?
    let selected: Int?
    let comment: ((String) -> Void)?
    @State var page: Page? = nil
    @State private var copied = false
    @State private var exporting = false
    @State private var exportError = false

    private var patch: String? { snapshot.reviewPatch(mode: mode, run: run) }
    private var options: [(Page, String)] {
        var choices: [(Page, String)] = []
        if !snapshot.result.isEmpty { choices.append((.result, "Result")) }
        if patch != nil { choices.append((.patch, "Changes")) }
        if snapshot.evidence != nil { choices.append((.plan, "Plan")) }
        choices.append((.activity, "Activity"))
        return choices
    }

    private var shown: Page {
        if let page, options.contains(where: { $0.0 == page }) { return page }
        return snapshot.result.isEmpty ? .activity : .result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                if let run {
                    Label(run.stateText, systemImage: run.symbol)
                        .labelStyle(CompactLabelStyle()).font(Typeface.headline).foregroundStyle(run.tint)
                    time(run)
                }
                Spacer(minLength: 0)
                if options.count > 1 {
                    SegmentedTabs(options: options, selection: Binding(get: { shown }, set: { page = $0 }), style: .underline)
                }
            }
            switch shown {
            case .result: report
            case .plan: if let evidence = snapshot.evidence { plan(evidence) }
            case .patch: if let patch { changes(patch) }
            case .activity: RunActivity(snapshot: snapshot, run: run, mode: mode, live: selected == nil)
            }
        }
        // Only the changes fill the window; what is short ends where it ends.
        .frame(maxWidth: .infinity, maxHeight: shown == .patch ? .infinity : nil, alignment: .topLeading)
        .onChange(of: run?.state) { old, new in
            if old == .running && new != .running && page != .activity { page = nil }
        }
    }

    private func time(_ run: ScheduledTask.Run) -> some View {
        TimelineView(ElapsedSchedule(since: run.finishedAt == nil ? run.startedAt : nil, step: 5)) { tick in
            let duration = elapsed(since: run.startedAt, now: run.finishedAt ?? tick.date)
            let limit = snapshot.timeoutSeconds.map { " · \($0 / 60)m limit" } ?? ""
            Text(run.finishedAt == nil ? "\(duration) elapsed\(limit)" : "\(duration) total")
                .foregroundStyle(Tone.muted).font(Typeface.body).monospacedDigit()
                .help("Run #\(run.id) started \(run.startedAt.formatted())")
        }
    }

    private var report: some View {
        FittedScroll {
            VStack(alignment: .leading, spacing: Space.m) {
                if let evidence = snapshot.evidence, run?.goalPhase == "review" || run?.goalPhase == "unchanged" {
                    HStack(spacing: Space.s) {
                        StatePill(text: evidence.source, tint: Palette.working)
                        Text("Nothing applied").font(Typeface.body).foregroundStyle(Tone.muted)
                        Spacer()
                        if let patch { patchActions(patch) }
                    }
                    Text(verbatim: evidence.metric).font(Typeface.headline)
                    if patch != nil, evidence.method == "mobile_lcp",
                       let sample = evidence.mobileChange, let gain = sample.confirmedGain {
                        mobileMeasurement(sample, gain: gain)
                    } else if patch != nil, let saving = evidence.measuredSaving {
                        measurement(saving, compressed: evidence.method == "gzip")
                    } else {
                        Text(verbatim: evidence.baseline).font(Typeface.body).foregroundStyle(Tone.muted)
                    }
                    ForEach(evidence.notes.indices.reversed(), id: \.self) { index in
                        Text(verbatim: evidence.notes[index]).font(Typeface.body).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    if let patch {
                        HStack {
                            Text("Nothing was applied. It is yours to review.").font(Typeface.body).foregroundStyle(Tone.muted)
                            Spacer()
                            patchActions(patch)
                        }
                    }
                    Text(verbatim: summary).font(Typeface.body).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Space.xs).padding(.trailing, Space.s)
            .textSelection(.enabled)
        }
    }

    private func measurement(_ change: AutomationThread.Evidence.SizeChange, compressed: Bool) -> some View {
        let fraction = change.reduction
        let percent = fraction < 0.001 ? "<0.1%" : fraction.formatted(.percent.precision(.fractionLength(0...1)))
        return HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("\(change.before.formatted()) → \(change.after.formatted())")
                    .font(Typeface.title.monospacedDigit())
                Text(compressed ? "Gzip bytes across the selected files" : "Bytes across the selected files")
                    .font(Typeface.body).foregroundStyle(Tone.muted)
            }
            Spacer(minLength: Space.s)
            Text("\(percent) smaller").font(Typeface.title.monospacedDigit()).foregroundStyle(Palette.running)
        }
        .padding(Space.m)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func mobileMeasurement(_ sample: AutomationThread.Evidence.MobileChange, gain: Double) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                Text("Three reserved pages").font(Typeface.headline)
                Spacer()
                Text("\(gain.formatted(.percent.precision(.fractionLength(1)))) lower LCP")
                    .font(Typeface.title.monospacedDigit()).foregroundStyle(Palette.running)
            }
            ForEach(0..<3, id: \.self) { index in
                HStack(spacing: Space.m) {
                    let before = sample.before[index], after = sample.after[index]
                    Text(verbatim: sample.page(index)).lineLimit(1).truncationMode(.middle)
                        .font(Typeface.codeSmall).help(sample.page(index))
                    Spacer(minLength: Space.s)
                    Text("\(ms(before)) → \(ms(after)) ms").font(Typeface.callout.monospacedDigit())
                    Text((1 - after / before).formatted(.percent.precision(.fractionLength(1))))
                        .font(Typeface.callout.monospacedDigit()).foregroundStyle(Palette.running)
                        .frame(minWidth: 52, alignment: .trailing)
                        .accessibilityLabel("Improvement \((1 - after / before).formatted(.percent))")
                }.accessibilityElement(children: .combine)
            }
            Text("Median reduction in largest contentful paint. Real visitor speed and search traffic still need live data.")
                .font(Typeface.callout).foregroundStyle(Tone.muted)
        }
        .padding(Space.m)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    private func ms(_ duration: Double) -> String {
        duration.formatted(.number.precision(.fractionLength(0...1)))
    }

    private var summary: String {
        guard patch != nil, let marker = snapshot.result.range(of: "\n--- patch ---\n") else { return snapshot.result }
        return String(snapshot.result[..<marker.lowerBound])
    }

    private func plan(_ evidence: AutomationThread.Evidence) -> some View {
        FittedScroll {
            VStack(alignment: .leading, spacing: Space.m) {
                HStack {
                    StatePill(text: evidence.source, tint: Palette.working)
                    Text("Base \(String(evidence.base.prefix(10)))").font(Typeface.codeSmall)
                        .foregroundStyle(Tone.muted).help(evidence.base)
                }
                field("Measure", evidence.metric)
                field("Baseline", evidence.baseline)
                field("Keep intact", evidence.checks.joined(separator: "\n"))
                field("Allowed files", evidence.paths.joined(separator: "\n"))
                field("First check", evidence.search)
                field("Fresh case", evidence.holdout)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Space.xs).padding(.trailing, Space.s)
            .textSelection(.enabled)
        }
    }

    private func field(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            Text(title).font(Typeface.body).foregroundStyle(Tone.muted).frame(width: 92, alignment: .leading)
            Text(verbatim: detail).font(Typeface.body).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func changes(_ patch: String) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                Text(comment == nil ? "Nothing was applied. This is only for review." : "Double-click a new line to draft feedback for the next run.")
                    .font(Typeface.callout).foregroundStyle(Tone.muted)
                Spacer()
                patchActions(patch)
            }
            if patch.contains("\nGIT binary patch\n") {
                ScrollView { Text(verbatim: patch).font(Typeface.code).textSelection(.enabled) }
            } else {
                AutomationDiff(patch: patch, runID: run?.id ?? 0, comment: comment)
                    .id(patch)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            }
        }
    }

    private func patchActions(_ patch: String) -> some View {
        HStack(spacing: Space.s) {
            Button(copied ? "Copied" : "Copy patch") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(patch, forType: .string)
            }
            .buttonStyle(.secondaryAction)
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                copied = false
            }
            if let run {
                IconButton(symbol: "square.and.arrow.down", help: "Save patch…") { exporting = true }
                    .fileExporter(isPresented: $exporting, document: ReviewPatchDocument(patch),
                                  contentType: ReviewPatchDocument.type,
                                  defaultFilename: ReviewPatchDocument.filename(task: name, run: run.id)) { result in
                        if case .failure = result { exportError = true }
                    }
                    .alert("Couldn’t save the patch", isPresented: $exportError) {
                        Button("OK") {}
                    } message: {
                        Text("Try again with a folder you may write to and that has enough free space.")
                    }
            }
        }
        .fixedSize()
    }
}

/// Use the worker's complete Git diff. The displayed lines omit some headers
/// and cannot round-trip trailing spaces or a missing final newline.
struct ReviewPatchDocument: FileDocument {
    static let type = UTType(filenameExtension: "patch") ?? .data
    static var readableContentTypes: [UTType] { [type] }
    let bytes: Data

    static func filename(task: String, run: Int) -> String {
        let stem = ScheduleCommand.isValidName(task) ? task : "sandtrout"
        return "\(stem)-run-\(run).patch"
    }

    init(_ patch: String) { bytes = Data(patch.utf8) }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

private struct AutomationDiff: View {
    let patch: String
    let runID: Int
    let comment: ((String) -> Void)?
    @State private var lines: [PatchLine]?

    init(patch: String, runID: Int, comment: ((String) -> Void)?) {
        self.patch = patch
        self.runID = runID
        self.comment = comment
        // Short reviews must be usable on first draw. Keep bigger jobs off the UI thread.
        _lines = State(initialValue: patch.utf8.count <= 8192 ? PatchLine.parse(patch, includeFileHeaders: true) : nil)
    }

    var body: some View {
        if let lines {
            DiffText(identity: "\(runID)", lines: lines, sideBySide: false, commented: [],
                     onComment: comment == nil ? nil : feedback)
        } else {
            ProgressView("Preparing changes…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: patch) {
                    let raw = patch
                    let result = await Task.detached { PatchLine.parse(raw, includeFileHeaders: true) }.value
                    guard !Task.isCancelled else { return }
                    lines = result
                }
        }
    }

    private func feedback(_ line: PatchLine) {
        guard let number = line.newNumber, let file = lines?.last(where: {
            $0.id <= line.id && $0.kind == .header && $0.text.hasPrefix("diff --git ")
        }) else { return }
        let filePair = String(file.text.dropFirst(11))
        let path = filePair.range(of: " b/").map { String(filePair[$0.upperBound...]) } ?? filePair
        comment?("Run #\(runID), \(path), line \(number) — ")
    }
}

/// Live updates follow the tail until the reader scrolls up. A new phase is always visible
/// above the scroll area, even when someone is reading a much older message.
private struct RunActivity: View {
    let snapshot: AutomationThread
    let run: ScheduledTask.Run?
    let mode: String?
    let live: Bool
    @State private var atEnd = true

    private var entries: [AutomationThread.Event] {
        snapshot.events.filter {
            $0.scope != "brief" || $0.text != snapshot.displayedBrief(live ? nil : run?.id)
        }
    }

    var body: some View {
        if entries.isEmpty {
            EmptyMessage(symbol: run == nil ? "bubble.left.and.bubble.right" : "clock",
                         title: run == nil ? "No runs yet" : "Waiting for activity",
                         detail: snapshot.queued ? "It waits its turn on the VM." :
                            "Choose Run with note to start now, or save a note for the next run.")
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity).padding(.vertical, Space.l)
        } else {
            ScrollViewReader { proxy in
                FittedScroll {
                    VStack(alignment: .leading, spacing: Space.m) {
                        if snapshot.truncated { Text("Showing recent activity").font(Typeface.callout).foregroundStyle(Tone.muted) }
                        ForEach(entries) { event in line(event) }
                        Color.clear.frame(height: Size.hairline).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, Space.s)
                }
                .defaultScrollAnchor(live ? .bottom : .top, for: .initialOffset)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY >= geometry.contentSize.height - Space.xl
                } action: { _, near in atEnd = near }
                .onChange(of: entries.last?.id) { _, _ in
                    if live && atEnd { proxy.scrollTo("end", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if live && !atEnd {
                        Button("Jump to latest") { proxy.scrollTo("end", anchor: .bottom) }
                            .buttonStyle(.secondaryAction).padding(Space.s)
                    }
                }
            }
        }
    }

    @ViewBuilder private func line(_ event: AutomationThread.Event) -> some View {
        if event.scope == "progress" || event.scope == "phase" {
            let stage = event.scope == "phase"
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Image(systemName: stage ? "circle.inset.filled" : "circle")
                    .font(Typeface.micro).foregroundStyle(stage ? Palette.working : Tone.faint)
                    .accessibilityHidden(true)
                Text(verbatim: event.text).font(stage ? Typeface.headline : Typeface.body).textSelection(.enabled)
                Spacer(minLength: Space.xs)
                time(event)
            }
        } else {
            let noun = mode == "goal" ? "Goal" : "Brief"
            let title = ["now": "You · This run", "next": event.state == "claimed" ? "You · At start" : "You · Next run",
                         "always": "\(noun) updated", "brief": "\(noun) for this run", "stop": "You", "withdraw": "You"]
            let failed = event.state == "unconfirmed" || event.state == "rejected"
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    Text(title[event.scope] ?? "Activity").font(Typeface.headline)
                    Tag(text: event.status, tint: failed ? Palette.failed : Palette.working)
                    Spacer()
                    time(event)
                }
                Text(verbatim: event.text).font(Typeface.body).textSelection(.enabled)
                if failed && !event.detail.isEmpty {
                    Text(verbatim: event.detail).font(Typeface.body).foregroundStyle(Tone.muted)
                }
            }
            .padding(Space.m).background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        }
    }

    private func time(_ event: AutomationThread.Event) -> some View {
        Text(event.created.formatted(date: .omitted, time: .shortened)).font(Typeface.caption)
            .foregroundStyle(Tone.muted).fixedSize().help(event.created.formatted())
    }
}
