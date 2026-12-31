import SwiftUI

/// "Plan 3/7" in Naib's header, shown only while Naib has a plan. It opens the board.
struct NaibPlanChip: View {
    let plan: NaibPlan
    let store: SessionStore
    @State private var showsBoard = false

    var body: some View {
        if !plan.tasks.isEmpty {
            let done = plan.tasks.filter { $0.status == .done }.count
            let blocked = plan.tasks.contains { $0.status == .failed || $0.status == .blocked }
            Button { showsBoard.toggle() } label: {
                NaibChipLabel(symbol: "list.bullet.indent", text: "Plan \(done)/\(plan.tasks.count)", isLit: blocked, isOpen: showsBoard)
            }
            .buttonStyle(NaibPressStyle(radius: Size.button / 2))
            .help("Naib's plan: \(done) of \(plan.tasks.count) done" + (blocked ? ", some failed or blocked" : ""))
            .accessibilityLabel("Naib's plan, \(done) of \(plan.tasks.count) done")
            .popover(isPresented: $showsBoard, arrowEdge: .bottom) {
                NaibPlanBoard(plan: plan, select: { label in
                    showsBoard = false
                    if let session = store.sessions.first(where: { $0.label == label }) { store.select(session) }
                })
            }
        }
    }
}

/// The capsule in Naib's header that opens a popover: its plan, or Sandtrout Link.
struct NaibChipLabel: View {
    let symbol: String
    let text: String
    /// Something behind it waits for the user.
    let isLit: Bool
    let isOpen: Bool

    var body: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: symbol)
            Text(text).monospacedDigit()
        }
        .font(Typeface.caption.weight(.medium))
        .foregroundStyle(isLit ? Palette.attention : Tone.muted)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, Space.m)
        .frame(height: Size.button)
        .background(isLit ? Palette.attentionWash : isOpen ? Tone.raised : Tone.surface, in: Capsule())
        .contentShape(Capsule())
    }
}

/// Shows at once that a card, chip or row is under the pointer or pressed.
struct NaibPressStyle: ButtonStyle {
    let radius: CGFloat

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, radius: radius) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat
        @State private var hovering = false

        var body: some View {
            configuration.label
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(configuration.isPressed ? Tone.raised : hovering ? Tone.surface : .clear)
                        .allowsHitTesting(false)
                }
                .onHover { hovering = $0 }
        }
    }
}

/// Naib's task board, read-only: who does what, after what, and where each task stands. Naib
/// edits it through its `plan` tool; Sandtrout advances it on its own as owners finish.
struct NaibPlanBoard: View {
    let plan: NaibPlan
    /// An owner's label was clicked: show that agent.
    let select: (String) -> Void
    /// On Naib's page it has the room there is; in the popover its own size and ground.
    var isPage = false

    var body: some View {
        let done = plan.tasks.filter { $0.status == .done }.count
        let ready = Set(plan.ready.map(\.id))
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text(plan.goal ?? "Naib's plan").font(Typeface.title).foregroundStyle(Tone.text)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.s) {
                    Meter(fraction: plan.tasks.isEmpty ? 0 : Double(done) / Double(plan.tasks.count))
                    Text("\(done) of \(plan.tasks.count) done").font(Typeface.caption).foregroundStyle(Tone.muted)
                        .monospacedDigit().fixedSize()
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    ForEach(plan.tasks, id: \.id) { task in
                        PlanTaskRow(task: task, isReady: ready.contains(task.id),
                                    openDeps: task.deps.filter { plan.task($0)?.status != .done }, select: select)
                    }
                }
            }
            .frame(maxHeight: isPage ? .infinity : 320)
            Text("Naib keeps this plan up to date. A task starts when the ones before it are done.")
                .font(Typeface.caption).foregroundStyle(Tone.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.l)
        .frame(width: isPage ? nil : 380)
        .background(isPage ? Color.clear : Tone.deep)
    }
}

private struct PlanTaskRow: View {
    let task: PlanTask
    let isReady: Bool
    let openDeps: [String]
    let select: (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: symbol).font(Typeface.caption.weight(.semibold)).foregroundStyle(tint).frame(width: Size.mark)
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Text(task.id).font(Typeface.codeSmall).foregroundStyle(Tone.faint)
                    Text(task.title).font(Typeface.callout)
                        .foregroundStyle(task.status == .done ? Tone.faint : Tone.text)
                        .lineLimit(2)
                }
                HStack(spacing: Space.xs) {
                    if let owner = task.owner {
                        Button("@" + owner) { select(owner) }
                            .buttonStyle(.plain)
                            .font(Typeface.caption.weight(.medium))
                            .foregroundStyle(Tone.muted)
                            .help("Show @\(owner)")
                    } else if task.folder != nil {
                        Text("new maker").font(Typeface.caption).foregroundStyle(Tone.faint)
                    }
                    if !openDeps.isEmpty {
                        Text("after " + openDeps.joined(separator: ", ")).font(Typeface.caption).foregroundStyle(Tone.faint)
                    }
                    if let note = task.note {
                        Text(note).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1).truncationMode(.tail)
                            .help(note)
                    }
                }
            }
            Spacer(minLength: Space.xs)
            Text(word).font(Typeface.caption.weight(.medium)).foregroundStyle(tint).fixedSize()
        }
        .padding(.vertical, Space.xs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(task.id), \(task.title), \(word)")
    }

    private var word: String {
        if isReady { return "Ready" }
        switch task.status {
        case .todo: return "Waiting"
        case .running: return "Running"
        case .done: return "Done"
        case .failed: return "Failed"
        case .blocked: return "Blocked"
        }
    }

    private var symbol: String {
        if isReady { return "circle.dotted" }
        switch task.status {
        case .todo: return "circle"
        case .running: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .blocked: return "exclamationmark.circle"
        }
    }

    private var tint: Color {
        if isReady { return Palette.working }
        switch task.status {
        case .todo: return Tone.faint
        case .done: return Palette.running
        case .running: return Palette.working
        case .failed: return Palette.failed
        case .blocked: return Palette.attention
        }
    }
}
