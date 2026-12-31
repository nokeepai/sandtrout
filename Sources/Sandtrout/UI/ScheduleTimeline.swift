import SwiftUI

/// When a task runs in the next 24 hours, worked out from nothing but its own schedule.
enum ScheduleForecast {
    struct Run: Equatable {
        let start: Date
        /// As long as the last finished run took. 0 when no run finished yet.
        let length: TimeInterval
    }

    static let reach: TimeInterval = 86_400

    static func runs(of task: ScheduledTask, from now: Date) -> [Run] {
        var usual: TimeInterval = 0
        if let last = task.lastRun, let end = last.finishedAt { usual = max(0, end.timeIntervalSince(last.startedAt)) }
        let isOn = task.queued || task.lastRun?.state == .running
        let later = starts(of: task, from: now).map { Run(start: $0, length: usual) }
        return (isOn ? [Run(start: now, length: 0)] : []) + later
    }

    /// The scheduler's own next time comes first; the ones after it follow from the schedule.
    private static func starts(of task: ScheduledTask, from now: Date) -> [Date] {
        guard task.enabled, let next = task.nextAt else { return [] }
        let first = max(next, now), end = now.addingTimeInterval(reach)
        guard first < end else { return [] }
        if let clock = task.when { return [first] + times(of: clock, after: first, before: end) }
        let step = TimeInterval(max(1, task.everyMinutes) * 60)
        // An interval keeps its beat, also after a run that was missed.
        let beat = next.addingTimeInterval((floor(first.timeIntervalSince(next) / step) + 1) * step)
        return [first] + stride(from: beat.timeIntervalSinceReferenceDate, to: end.timeIntervalSinceReferenceDate, by: step)
            .map(Date.init(timeIntervalSinceReferenceDate:))
    }

    private static func times(of clock: ScheduleClock, after first: Date, before end: Date) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: clock.zone) ?? .current
        let today = calendar.startOfDay(for: first)
        // A day and a bit can touch three dates in the task's own time zone.
        return (0..<3).compactMap { offset -> Date? in
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  clock.days.contains(ScheduleClock.week[(calendar.component(.weekday, from: day) + 5) % 7]),
                  let time = calendar.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: day),
                  time > first, time < end else { return nil }
            return time
        }
    }
}

/// The next 24 hours, one lane for each task that runs in them. It is drawn again only when the
/// list or the minute it starts at changes, never on a clock of its own: use it with `.equatable()`.
struct ScheduleTimeline: View, Equatable {
    struct Item: Equatable {
        let title: String
        let task: ScheduledTask
    }

    private struct Lane {
        let title: String
        let runs: [ScheduleForecast.Run]
    }

    let items: [Item]
    let start: Date

    nonisolated static func == (a: ScheduleTimeline, b: ScheduleTimeline) -> Bool { a.start == b.start && a.items == b.items }

    /// `readAt` to the minute, so that reading the same list again draws nothing.
    init(items: [Item], readAt: Date) {
        self.items = items
        start = Date(timeIntervalSinceReferenceDate: floor(readAt.timeIntervalSinceReferenceDate / 60) * 60)
    }

    @State private var showsAll = false
    private static let most = 6
    private static let laneHeight: CGFloat = 20
    private static let mark: CGFloat = 10

    var body: some View {
        let all = items.map { Lane(title: $0.title, runs: ScheduleForecast.runs(of: $0.task, from: start)) }.filter { !$0.runs.isEmpty }
        let lanes = showsAll ? all : soonest(all)
        VStack(alignment: .leading, spacing: Space.s) {
            if lanes.isEmpty {
                Text("Nothing runs in the next 24 hours.").font(Typeface.callout).foregroundStyle(Tone.muted)
            } else {
                chart(lanes)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Next 24 hours")
                    .accessibilityValue(lanes.map(spoken).joined(separator: ". "))
            }
            if all.count > Self.most {
                Button(showsAll ? "Show fewer" : "Show all \(all.count)") { showsAll.toggle() }.buttonStyle(.secondaryAction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.l)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
    }

    /// With many tasks: those that run next, still in the order of the list below.
    private func soonest(_ all: [Lane]) -> [Lane] {
        guard all.count > Self.most else { return all }
        let next = all.indices.sorted { (all[$0].runs[0].start, $0) < (all[$1].runs[0].start, $1) }.prefix(Self.most)
        return next.sorted().map { all[$0] }
    }

    private func chart(_ lanes: [Lane]) -> some View {
        HStack(alignment: .top, spacing: Space.l) {
            names(lanes).frame(width: 132, alignment: .leading)
            Canvas { context, size in draw(lanes, in: &context, size: size) }
                .frame(height: CGFloat(lanes.count + 1) * (Self.laneHeight + Space.s) - Space.s)
        }
    }

    private func names(_ lanes: [Lane]) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Next 24 hours").foregroundStyle(Tone.muted).frame(height: Self.laneHeight)
            ForEach(Array(lanes.enumerated()), id: \.offset) { _, lane in
                Text(lane.title).foregroundStyle(Tone.text).truncationMode(.middle).frame(height: Self.laneHeight)
            }
        }
        .font(Typeface.caption).lineLimit(1)
    }

    private func spoken(_ lane: Lane) -> String {
        let times = lane.runs.prefix(3).map { $0.start <= start ? "now" : Self.time($0.start) }
        let rest = lane.runs.count - times.count
        return "\(lane.title): \(times.joined(separator: ", "))" + (rest > 0 ? " and \(rest) more" : "")
    }

    private static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    private func draw(_ lanes: [Lane], in context: inout GraphicsContext, size: CGSize) {
        drawHours(in: &context, width: size.width)
        for (index, lane) in lanes.enumerated() {
            let track = CGRect(x: 0, y: CGFloat(index + 1) * (Self.laneHeight + Space.s), width: size.width, height: Self.laneHeight)
            context.fill(Capsule().path(in: track), with: .color(Tone.well))
            for mark in marks(lane.runs, in: track) {
                context.fill(Capsule().path(in: mark), with: .color(Spectrum.part(index)))
            }
        }
    }

    private func drawHours(in context: inout GraphicsContext, width: CGFloat) {
        func label(_ text: String) -> Text { Text(text).font(Typeface.caption.monospacedDigit()).foregroundStyle(Tone.muted) }
        let middle = Self.laneHeight / 2
        let now = context.resolve(label("Now, \(Self.time(start))"))
        let taken = now.measure(in: CGSize(width: width, height: Self.laneHeight)).width + Space.l
        context.draw(now, at: CGPoint(x: 0, y: middle), anchor: .leading)
        let calendar = Calendar.current
        for hours in 1...24 {
            guard let whole = calendar.dateInterval(of: .hour, for: start)?.start.addingTimeInterval(TimeInterval(hours) * 3600),
                  calendar.component(.hour, from: whole) % 6 == 0 else { continue }
            let text = context.resolve(label(Self.time(whole)))
            let half = text.measure(in: CGSize(width: width, height: Self.laneHeight)).width / 2
            let x = place(whole, width: width)
            guard x - half > taken, x + half < width else { continue }
            context.draw(text, at: CGPoint(x: x, y: middle))
        }
    }

    private func place(_ date: Date, width: CGFloat) -> CGFloat {
        width * date.timeIntervalSince(start) / ScheduleForecast.reach
    }

    /// Runs so close that their marks would touch become one band: a task of every minute is a line.
    private func marks(_ runs: [ScheduleForecast.Run], in track: CGRect) -> [CGRect] {
        let line = track.insetBy(dx: (track.height - Self.mark) / 2, dy: (track.height - Self.mark) / 2)
        var found: [CGRect] = []
        for run in runs {
            let wide = max(Self.mark, line.width * run.length / ScheduleForecast.reach)
            let x = min(line.minX + place(run.start, width: line.width), line.maxX - Self.mark)
            let mark = CGRect(x: x, y: line.minY, width: min(wide, line.maxX - x), height: Self.mark)
            if let last = found.last, mark.minX <= last.maxX + 1 { found[found.count - 1] = last.union(mark) } else { found.append(mark) }
        }
        return found
    }
}
