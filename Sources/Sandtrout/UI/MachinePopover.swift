import SwiftUI

/// The footer's machine button: a quiet chip icon, or Sandtrout's size in gold once Sandtrout itself has
/// grown past the point where a restart is worth it. Either way it opens the machine popover.
/// The queue count changes on admission and release. Job ages refresh inside the popover.
struct MachineButton: View {
    @ObservedObject var steward: Steward
    let store: SessionStore
    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        let heavy = steward.takoBytes >= SandtroutFootprint.warnBytes
        let disk = steward.diskWarning
        Button { showing.toggle() } label: {
            Group {
                if !steward.launches.isEmpty {
                    Tag(text: "\(steward.launches.count) waiting", tint: Palette.attention)
                } else if let disk, disk.kind == .diskCritical || !heavy {
                    Tag(text: DiskWatch.size(disk.footprintBytes) + " free", tint: Self.diskTint(disk))
                } else if heavy {
                    Tag(text: "Sandtrout " + ByteCountFormatter.string(fromByteCount: Int64(steward.takoBytes), countStyle: .memory),
                        tint: Palette.attention)
                } else if steward.jobsInLine > 0 {
                    Tag(text: "\(steward.jobsInLine) in line", tint: Palette.working)
                } else {
                    Image(systemName: "memorychip")
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(hovering ? Tone.text : Tone.muted)
                        .frame(width: Size.iconButton, height: Size.iconButton)
                        .background(hovering ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(!steward.launches.isEmpty ? "Makers are waiting to start. Click to see why, or to start them now." : disk.map { $0.message + " Click for the machine." } ?? (heavy ? "Sandtrout itself is using a lot of memory. Restart it when nothing is mid-task; makers pick up where they left off. Click for the machine."
                    : steward.jobsInLine > 0 ? "See which local jobs are running and which are waiting."
                    : "Machine: Sandtrout's memory, the browser, makers, MCP helpers and stray processes"))
        .accessibilityLabel("Machine")
        .accessibilityValue(!steward.launches.isEmpty ? "\(steward.launches.count) waiting to start" : disk?.message ??
                            (heavy ? "Sandtrout is using a lot of memory" : steward.jobsInLine > 0 ? "\(steward.jobsInLine) local jobs waiting" : ""))
        .popover(isPresented: $showing, arrowEdge: .top) {
            MachinePopover(store: store)
        }
    }

    static func diskTint(_ warning: Escalation) -> Color { warning.kind == .diskCritical ? Palette.failed : Palette.attention }
}

/// The agents waiting to start and why, each with a way to start it anyway.
private struct WaitingLaunches: View {
    @ObservedObject var steward: Steward

    var body: some View {
        if !steward.launches.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                SectionHeader("Waiting to start")
                Text("They start by themselves when there's room" + (steward.launchBlocker().map { ": \($0)." } ?? "."))
                    .font(Typeface.caption).foregroundStyle(Tone.faint)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(steward.launches) { launch in
                    HStack(spacing: Space.s) {
                        Text(launch.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: Space.xs)
                        Button("Start now") { steward.startNow(launch.id) }
                            .buttonStyle(.secondaryAction)
                            .accessibilityLabel("Start \(launch.name) now")
                    }
                }
            }
        }
    }
}

/// Read the leases only while the panel is visible. This never asks the process
/// inspector for arguments or changes the scheduling of a build.
private struct LocalJobs: View {
    let store: SessionStore
    let sample: HeavyQueue.Board?
    @State private var expanded = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let board = sample ?? Steward.shared.jobBoard
            if !board.entries.isEmpty {
                content(board, now: context.date)
            }
        }
    }

    private func content(_ board: HeavyQueue.Board, now: Date) -> some View {
        let shown = expanded ? board.entries : Array(board.entries.prefix(max(4, board.running + 1)))
        return VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Local jobs") {
                Text("\(board.running) running · \(board.waiting) waiting").monospacedDigit()
            }
            ForEach(shown) { job in
                let agent = store.sessions.first { $0.id == job.session }
                if let agent {
                    Button {
                        guard store.sessions.contains(where: { $0.id == agent.id }) else { return }
                        dismiss()
                        store.select(agent)
                    } label: { row(job, agent: agent.label, now: now) }
                    .buttonStyle(.plain)
                    .help("Go to @\(agent.label)")
                    .accessibilityHint("Go to this terminal")
                } else {
                    row(job, agent: nil, now: now)
                }
            }
            if board.entries.count > max(4, board.running + 1) {
                Button(expanded ? "Show less" : "Show All \(board.entries.count) Jobs") { expanded.toggle() }
                    .buttonStyle(.secondaryAction)
            }
            Text(board.note).font(Typeface.caption).foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ job: HeavyQueue.Board.Entry, agent: String?, now: Date) -> some View {
        let name = (agent ?? job.label).map { "@" + $0 } ?? "Local job"
        let estimate = job.estimate?.remaining(at: now).map { "Maker estimate · " + $0 }
        return VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.s) {
                Text(job.status).font(Typeface.caption.weight(.medium))
                    .foregroundStyle(job.position == nil ? Palette.working : Palette.attention)
                    .frame(width: 54, alignment: .leading)
                Text(name).lineLimit(1).truncationMode(.middle)
                Text(job.program).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1)
                Spacer(minLength: 0)
                Text(job.age(now)).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted).fixedSize()
                Image(systemName: "chevron.right").font(Typeface.caption).foregroundStyle(Tone.faint)
                    .opacity(agent == nil ? 0 : 1).accessibilityHidden(true)
            }
            if let estimate {
                Text(estimate).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted)
                    .padding(.leading, 54 + Space.s)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([name, job.program, job.status, job.age(now), estimate].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The owner's server, from the poll that runs anyway while an agent is on it.
private struct ServerSection: View {
    @ObservedObject var monitor: ServerMonitor
    let preview: ServerStats?

    var body: some View {
        if let stats = preview ?? monitor.stats {
            // Its age counts on while no news comes.
            TimelineView(.periodic(from: .now, by: 15)) { context in
                content(stats, now: context.date)
            }
        }
    }

    private func content(_ stats: ServerStats, now: Date) -> some View {
        let isFresh = stats.isFresh(now: now)
        return VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Your server") {
                Text(isFresh ? "\(stats.agents) maker\(stats.agents == 1 ? "" : "s")" : Silence(lastHeard: stats.at, reason: "").age(now: now)).monospacedDigit()
            }
            if let problem = stats.problem {
                Text("No link: " + problem).font(Typeface.caption).foregroundStyle(Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let cpu = stats.cpuPercent {
                row("Processor", String(format: "%.0f%%", cpu), detail: stats.cores.map { "of \($0) cores" }, fraction: cpu / 100, isFresh: isFresh, warns: cpu >= 95)
            }
            if let memory = stats.memory {
                row("Memory", gigabytes(memory.totalMB - memory.availableMB) + " used", detail: "of " + gigabytes(memory.totalMB),
                    fraction: Double(memory.totalMB - memory.availableMB) / Double(max(1, memory.totalMB)), isFresh: isFresh, warns: memory.isShort(was: false))
            }
            if let disk = stats.disk {
                row("Disk", gigabytes(disk.freeMB) + " free", detail: "of " + gigabytes(disk.totalMB),
                    fraction: Double(disk.totalMB - disk.freeMB) / Double(max(1, disk.totalMB)), isFresh: isFresh, warns: disk.isShort(was: false))
            }
        }
    }

    private func gigabytes(_ megabytes: Int) -> String {
        let value = Double(max(0, megabytes)) / 1024
        return value < 10 ? String(format: "%.1f GB", value) : String(format: "%.0f GB", value)
    }

    private func row(_ label: String, _ value: String, detail: String?, fraction: Double, isFresh: Bool, warns: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(label).foregroundStyle(Tone.muted).frame(width: 84, alignment: .leading)
            Text(value).monospacedDigit().foregroundStyle(!isFresh ? Tone.faint : warns ? Palette.attention : Tone.text)
            if let detail { Text(detail).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1) }
            Spacer(minLength: Space.s)
            Meter(fraction: fraction, warning: warns ? 0 : 2).frame(width: 64).opacity(isFresh ? 1 : 0.5)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + Space.xxs }
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Memory is read once on open. Local jobs update as the queue moves.
struct MachinePopover: View {
    let store: SessionStore
    /// Given for snapshots; otherwise read from the steward on open.
    var preview: (readout: MachineReadout, trend: MachineReadout.Trend?, orphans: [OrphanProcess]?)? = nil
    var previewJobs: HeavyQueue.Board?
    var previewServer: ServerStats?
    @State private var readout: MachineReadout?
    @State private var trend: MachineReadout.Trend?
    @State private var doctor: String?
    @State private var runningDoctor = false

    static let width: CGFloat = 360

    var body: some View {
        let shown = readout ?? preview?.readout ?? MachineReadout()
        let trend = self.trend ?? preview?.trend
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                header(shown)
                if preview == nil { WaitingLaunches(steward: .shared) }
                ServerSection(monitor: .shared, preview: previewServer)
                if let disk = shown.diskWarning { diskSection(shown, disk) }
                if preview == nil || previewJobs != nil { LocalJobs(store: store, sample: previewJobs) }
                VStack(alignment: .leading, spacing: Space.s) {
                    SectionHeader("This Mac")
                    sandtroutSection(shown, trend: trend)
                    browserSection(shown)
                    agentsSection(shown)
                    if !shown.helpers.isEmpty { helpersSection(shown) }
                }
                VStack(alignment: .leading, spacing: Space.s) {
                    SectionHeader("Stray processes")
                    StrayProcessesView(store: store, initial: preview?.orphans)
                }
                doctorSection
            }
            .padding(Space.l)
            .font(Typeface.callout)
        }
        .scrollIndicators(.never)
        .frame(width: Self.width)
        .frame(maxHeight: 620)
        .fixedSize(horizontal: false, vertical: doctor == nil)
        .foregroundStyle(Tone.text)
        .onAppear(perform: load)
    }

    private func load() {
        guard preview == nil else { return }
        let current = store.machineReadout()
        readout = current
        store.loadFootprintTrend(now: current.takoBytes) { trend = $0 }
    }

    private func header(_ shown: MachineReadout) -> some View {
        HStack(spacing: Space.s) {
            Text("Machine").font(Typeface.title).accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.s)
            StatePill(text: pressureText(shown.pressure), tint: pressureTint(shown.pressure))
                .help("How hard macOS is squeezing memory")
            if shown.totalBytes > 0 {
                Text("\(size(shown.freeBytes)) free of \(size(shown.totalBytes))")
                    .font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.faint)
            }
        }
    }

    private func sandtroutSection(_ shown: MachineReadout, trend: MachineReadout.Trend?) -> some View {
        let heavy = shown.takoBytes >= SandtroutFootprint.warnBytes
        return VStack(alignment: .leading, spacing: Space.xs) {
            row("Sandtrout", size(shown.takoBytes), tint: heavy ? Palette.attention : Tone.text,
                detail: shown.uptime > 0 ? "up " + SessionStore.duration(shown.uptime) : nil)
            if let trend {
                Text("24 h: \(size(trend.start)) → \(size(shown.takoBytes)), peak \(size(trend.peak))" + (trend.growing ? " · growing" : ""))
                    .font(Typeface.caption.monospacedDigit())
                    .foregroundStyle(trend.growing ? Palette.attention : Tone.faint)
                    .padding(.leading, Self.labelWidth + Space.s)
            }
            if heavy {
                Text("Restart Sandtrout when nothing is mid-task; makers pick up where they left off.")
                    .font(Typeface.caption).foregroundStyle(Palette.attention)
                    .padding(.leading, Self.labelWidth + Space.s)
            }
        }
    }

    private func diskSection(_ shown: MachineReadout, _ warning: Escalation) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            row("Disk", DiskWatch.size(shown.diskFree) + " free", tint: MachineButton.diskTint(warning), detail: "of " + DiskWatch.size(shown.diskTotal))
            Text(warning.message)
                .font(Typeface.caption).foregroundStyle(MachineButton.diskTint(warning))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Self.labelWidth + Space.s)
        }
    }

    private func browserSection(_ shown: MachineReadout) -> some View {
        row("Browser", shown.browser.running ? size(shown.browser.bytes) : "not started",
            tint: shown.browser.running ? Tone.text : Tone.faint,
            detail: shown.browser.running ? "\(shown.browser.processes) process\(shown.browser.processes == 1 ? "" : "es") (CEF)" : nil)
    }

    private func agentsSection(_ shown: MachineReadout) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            row("Makers", shown.agentCount == 0 ? "none" : size(shown.agentBytes), tint: shown.agentCount == 0 ? Tone.faint : Tone.text,
                detail: shown.agentCount == 0 ? nil : "\(shown.agentCount) live")
            ForEach(Array(shown.topAgents.enumerated()), id: \.offset) { _, agent in
                HStack(spacing: Space.s) {
                    Text("@" + agent.label).lineLimit(1).truncationMode(.middle).foregroundStyle(Tone.muted)
                    Spacer(minLength: Space.xs)
                    Text(size(agent.bytes)).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.faint)
                }
                .padding(.leading, Self.labelWidth + Space.s)
            }
        }
    }

    private func helpersSection(_ shown: MachineReadout) -> some View {
        let over = shown.helpers.contains { $0.count > Doctor.helperLimit }
        return VStack(alignment: .leading, spacing: Space.xs) {
            row("MCP helpers", "\(shown.helpers.map(\.count).reduce(0, +))", tint: over ? Palette.attention : Tone.text,
                detail: over ? "over \(Doctor.helperLimit) in one maker is a leak" : "per maker")
            FlowLayout(spacing: Space.xs) {
                ForEach(Array(shown.helpers.prefix(8).enumerated()), id: \.offset) { _, helper in
                    Tag(text: "@\(helper.label) \(helper.count)", tint: helper.count > Doctor.helperLimit ? Palette.attention : Tone.muted)
                }
            }
            .padding(.leading, Self.labelWidth + Space.s)
        }
        .help("Sandtrout's MCP servers (ht mcp, ht mcp-lazy, trout browser-mcp) running in each maker's process tree")
    }

    private var doctorSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Health checks") { Text("last 24 h") }
            Text("Whether hooks, messages, launches and cleanup have been working.")
                .font(Typeface.caption)
                .foregroundStyle(Tone.faint)
                .fixedSize(horizontal: false, vertical: true)
            if let doctor {
                Text(doctor)
                    .font(Typeface.codeSmall)
                    .foregroundStyle(Tone.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ActionRow(symbol: "stethoscope", title: runningDoctor ? "Checking…" : "Run Health Checks",
                          detail: "trout doctor") { runDoctor() }
                    .help("Sandtrout's health over the last day: hooks, messages, launches, gc, footprint, helpers, channels")
                    .disabled(runningDoctor)
                    .padding(.horizontal, -Space.s)
            }
        }
    }

    private func runDoctor() {
        runningDoctor = true
        store.doctor { report in
            runningDoctor = false
            doctor = report
        }
    }

    private static let labelWidth: CGFloat = 84

    private func row(_ label: String, _ value: String, tint: Color, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Text(label).foregroundStyle(Tone.muted).frame(width: Self.labelWidth, alignment: .leading)
            Text(value).monospacedDigit().foregroundStyle(tint)
            if let detail { Text(detail).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1) }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) }

    private func pressureText(_ pressure: MemoryPressure) -> String {
        switch pressure {
        case .normal: return "Memory normal"
        case .warning: return "Memory tight"
        case .critical: return "Memory critical"
        }
    }

    private func pressureTint(_ pressure: MemoryPressure) -> Color {
        switch pressure {
        case .normal: return Palette.running
        case .warning: return Palette.attention
        case .critical: return Palette.failed
        }
    }
}
