import SwiftUI

/// What the Servers page knows. It asks the service while the page is on screen and never otherwise.
@MainActor
final class ServerLoadModel: ObservableObject {
    @Published private(set) var load: ServerStats?
    private let measure: @MainActor () async throws -> BrainJSON
    /// How long one answer may take: a question asked just before the link drops stays open until it is back.
    private let wait: @Sendable () async -> Void
    /// The question without an answer yet. No other is asked meanwhile: the service's link holds only so many.
    private var open: Task<Result<BrainJSON, Error>, Never>?

    init(measure: @escaping @MainActor () async throws -> BrainJSON,
         wait: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(20)) }) {
        self.measure = measure
        self.wait = wait
    }

    /// Until the page goes away.
    func keepFresh() async {
        while !Task.isCancelled {
            await look()
            try? await Task.sleep(for: .seconds(10))
        }
    }

    func look(now: () -> Date = { Date() }) async {
        let asked = open ?? Task { [measure] () -> Result<BrainJSON, Error> in
            do { return .success(try await measure()) } catch { return .failure(error) }
        }
        open = asked
        let answer = await Patience.value(of: asked, orAfter: wait)
        if answer != nil { open = nil }
        // Leaving the page is no problem of the server.
        guard !Task.isCancelled else { return }
        switch answer {
        case .success(let json):
            guard let stats = ServerStats(load: json, at: now()) else { return failed("the service's answer made no sense") }
            load = stats
        case .failure(let error): failed(error.localizedDescription)
        case nil: failed("the service didn't answer in time")
        }
    }

    /// The numbers stay, with their age.
    private func failed(_ problem: String) {
        var next = load ?? ServerStats()
        // It ends up inside a sentence.
        next.problem = problem.hasSuffix(".") ? String(problem.dropLast()) : problem
        load = next
    }

    /// The service's numbers. Without them, those of the poll that runs while an agent of the old way
    /// is on the server: these don't say which agent uses what.
    static func shown(load: ServerStats?, polled: ServerStats?, now: Date) -> ServerStats? {
        if let load, load.isFresh(now: now) { return load }
        if let polled, polled.isFresh(now: now) { return polled }
        return load ?? polled
    }

    /// Agents started the old way, which the service doesn't know: it counts their memory with everything else.
    static var oldAgents: [String] {
        (TerminalSessionFactory.store?.sessions ?? []).filter { session in
            if case .exited = session.state { return false }
            return session.spec.isCloud && !session.isOnBrain
        }.map(\.label)
    }

    /// What the list of agents leaves out, or that there are none. Nil: nothing to say.
    static func note(measured: Int, others: [String]) -> String? {
        guard !others.isEmpty else { return measured == 0 ? "No maker is running." : nil }
        let names = others.prefix(8).map { "@" + $0 }.joined(separator: ", ") + (others.count > 8 ? " and \(others.count - 8) more" : "")
        return (measured == 0 ? "None of the service's makers is running. " : "") + "Started the old way, so counted under everything else: \(names)."
    }
}

/// The page's one sentence about the server, and the line under it.
struct ServerVerdict: Equatable {
    let title: String
    var detail: String?

    /// `others` are the agents the service doesn't count.
    init(_ stats: ServerStats?, others: Int, now: Date) {
        guard let stats else { (title, detail) = ("Your server", "Asking how it is doing…"); return }
        guard stats.isFresh(now: now) else { title = "No news from your server"; return }
        let memoryIsShort = stats.memory?.isShort(was: false) == true, diskIsShort = stats.disk?.isShort(was: false) == true
        let isRoomy: Bool
        switch (memoryIsShort, diskIsShort) {
        case (true, true): (title, isRoomy) = ("Your server is short of memory and disk space", false)
        case (true, false): (title, isRoomy) = ("Your server is short of memory", false)
        case (false, true): (title, isRoomy) = ("Your server is short of disk space", false)
        case (false, false):
            if (stats.cpuPercent ?? 0) >= 80 { (title, isRoomy) = ("Your server is busy", false) }
            else if max(stats.memoryShare ?? 0, stats.diskShare ?? 0) >= 0.8 { (title, isRoomy) = ("Your server is filling up", false) }
            else if stats.memory != nil, stats.disk != nil { (title, isRoomy) = ("Your server has room to spare", true) }
            else { (title, isRoomy) = ("Your server is connected", false) }
        }
        detail = Self.detail(stats, others: others, isRoomy: isRoomy)
    }

    private static func detail(_ stats: ServerStats, others: Int, isRoomy: Bool) -> String? {
        // Only the service knows all its agents; the poll counts those of the old way alone.
        let count = stats.uses.map { $0.count + others }
        let agents = count.map { $0 == 0 ? "No maker is running" : $0 == 1 ? "1 maker is running" : "\($0) makers are running" }
        if isRoomy { return agents.map { $0 + " and nothing is short." } ?? "Nothing is short." }
        let free = [stats.memory.map { ServerStats.size($0.availableMB) + " of memory" }, stats.disk.map { ServerStats.size($0.freeMB) + " of disk space" }]
            .compactMap { $0 }.joined(separator: " and ")
        let sentences = [agents, free.isEmpty ? nil : "Free: " + free].compactMap { $0.map { $0 + "." } }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}

private extension ServerStats {
    var usedMB: Int? { memory.map { max(0, $0.totalMB - $0.availableMB) } }
    var memoryShare: Double? { memory.map { Double(max(0, $0.totalMB - $0.availableMB)) / Double(max(1, $0.totalMB)) } }
    var diskShare: Double? { disk.map { Double(max(0, $0.totalMB - $0.freeMB)) / Double(max(1, $0.totalMB)) } }
}

/// What the app itself knows of an agent in the table.
struct ServerAgent {
    let kind: SessionKind
    let isNaib: Bool
    let needsUser: Bool
    let status: String
    let open: @MainActor () -> Void

    @MainActor static func find(_ id: String) -> ServerAgent? {
        guard let store = TerminalSessionFactory.store, let session = store.brainSession(id) else { return nil }
        return ServerAgent(kind: session.kind, isNaib: session.isNaib, needsUser: session.needsUserAttention, status: session.statusWord) { [weak store, weak session] in
            if let session { store?.select(session) }
        }
    }
}

/// The owner's server: what it has left, and who uses it.
struct ServersView: View {
    /// What an agent does, by its id at the service.
    private let doing: @MainActor (String) -> String?
    private let others: @MainActor () -> [String]
    @StateObject private var model: ServerLoadModel
    @ObservedObject private var monitor: ServerMonitor

    /// `measure` gives the `load` of the service's `server.load`, or an error that says why not.
    init(measure: @escaping @MainActor () async throws -> BrainJSON,
         doing: @escaping @MainActor (String) -> String? = { BrainService.shared.session.state.agents[$0]?.note.map(BrainWords.clean) },
         others: @escaping @MainActor () -> [String] = { ServerLoadModel.oldAgents },
         monitor: ServerMonitor = .shared) {
        _model = StateObject(wrappedValue: ServerLoadModel(measure: measure))
        self.doing = doing
        self.others = others
        self.monitor = monitor
    }

    var body: some View {
        // Its age counts on while no news comes.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            ServerLoadView(stats: ServerLoadModel.shown(load: model.load, polled: monitor.stats, now: context.date), doing: doing, others: others(), now: context.date,
                           agent: ServerAgent.find, openSettings: { AccountsController.shared.show(.cloud) }, retry: { Task { await model.look() } }, showsTunnels: true)
        }
        .task { await model.keepFresh() }
    }
}

/// The page itself, from numbers alone.
struct ServerLoadView: View {
    let stats: ServerStats?
    let doing: @MainActor (String) -> String?
    var others: [String] = []
    let now: Date
    var agent: @MainActor (String) -> ServerAgent? = { _ in nil }
    var openSettings: (@MainActor () -> Void)?
    /// Asks the server now instead of at the next turn.
    var retry: (@MainActor () -> Void)?
    var showsTunnels = false
    @ObservedObject private var tunnels = TunnelList.shared

    /// What stands here before the first answer, and instead of one.
    private static let emptyHeight: CGFloat = 220
    /// One of three side by side needs this much; with less they stand below each other.
    private static let vesselWidth: CGFloat = 200
    /// Wider than this, a name and its figure are too far apart to read as one line.
    private static let widest: CGFloat = 1280

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.m) {
                header
                // Open ones come before the agents, however many there are.
                if showsTunnels, !tunnels.tunnels.isEmpty { TunnelsPane() }
                if let stats {
                    if stats.at == nil {
                        unreachable(stats)
                    } else if let problem = stats.problem {
                        note(Self.sentence(problem) + " Sandtrout keeps asking.", tint: Palette.attention).padding(.horizontal, Space.s)
                    }
                    if stats.cpuPercent != nil || stats.memory != nil || stats.disk != nil {
                        gauges(stats)
                            .opacity(stats.isFresh(now: now) ? 1 : 0.5)
                    }
                    users(stats)
                } else {
                    loading
                }
                if showsTunnels, tunnels.tunnels.isEmpty { TunnelsPane() }
            }
            .padding(Space.m)
            .frame(maxWidth: Self.widest, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(Tone.text)
    }

    private var loading: some View {
        HStack(spacing: Space.s) {
            ProgressView().controlSize(.small)
            Text("Asking your server…").font(Typeface.body).foregroundStyle(Tone.muted)
        }
        .frame(maxWidth: .infinity, minHeight: Self.emptyHeight)
        .glass(Radius.panel)
        .accessibilityElement(children: .combine)
    }

    /// Nothing was ever heard from it: why, and what to do.
    private func unreachable(_ stats: ServerStats) -> some View {
        VStack(spacing: Space.m) {
            Image(systemName: SidebarPlace.servers.symbol).font(Typeface.display).foregroundStyle(Tone.faint).accessibilityHidden(true)
            Text("Sandtrout can't show your server right now").font(Typeface.title)
            Text(stats.problem.map(Self.sentence) ?? "It hasn't answered.").font(Typeface.body).foregroundStyle(Tone.muted)
                .multilineTextAlignment(.center).textSelection(.enabled)
            HStack(spacing: Space.s) {
                if let retry { Button("Try again") { retry() }.buttonStyle(.secondaryAction) }
                if let openSettings { Button("Server settings…") { openSettings() }.buttonStyle(.secondaryAction) }
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, minHeight: Self.emptyHeight)
        .glass(Radius.panel)
    }

    /// Side by side, or below each other where the window is narrow.
    private func gauges(_ stats: ServerStats) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.m) { vessels(stats) }
                .frame(minWidth: Self.vesselWidth * 3, maxWidth: .infinity)
            VStack(spacing: Space.s) { vessels(stats) }
        }
    }

    private var header: some View {
        let verdict = ServerVerdict(stats, others: others.count, now: now)
        return PlaceHeader(title: verdict.title, detail: verdict.detail) { headerActions }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.s)
    }

    @ViewBuilder private var headerActions: some View {
        if let stats, stats.at != nil, !stats.isFresh(now: now) {
            StatePill(text: Silence(lastHeard: stats.at, reason: "").age(now: now))
        }
        if let retry, let stats, stats.at != nil, stats.problem != nil {
            Button("Try again") { retry() }.buttonStyle(.secondaryAction)
        }
        // The message below has it while nothing was heard yet.
        if let openSettings, stats == nil || stats?.at != nil {
            Button("Server settings…") { openSettings() }.buttonStyle(.secondaryAction)
        }
    }

    @ViewBuilder private func vessels(_ stats: ServerStats) -> some View {
        if let percent = stats.cpuPercent {
            Vessel(title: "Processor", value: String(format: "%.0f", percent), unit: "%", detail: stats.cores.map { "of \($0) cores" } ?? "in use",
                   fraction: percent / 100, warning: Self.warning(percent >= 95))
        }
        if let memory = stats.memory, let used = stats.usedMB {
            let size = Self.parts(used)
            Vessel(title: "Memory", value: size.value, unit: size.unit, detail: "of \(ServerStats.size(memory.totalMB)) in use",
                   fraction: stats.memoryShare, warning: Self.warning(memory.isShort(was: false)))
        }
        if let disk = stats.disk {
            let size = Self.parts(disk.freeMB)
            Vessel(title: "Disk", value: size.value, unit: size.unit, detail: "free of \(ServerStats.size(disk.totalMB))",
                   fraction: stats.diskShare, warning: Self.warning(disk.isShort(was: false)))
        }
    }

    /// The reason is written to stand inside a sentence; here it starts one.
    private static func sentence(_ problem: String) -> String { "\(problem.prefix(1).uppercased())\(problem.dropFirst())." }

    /// The line turns amber when something is short, which a share of the whole doesn't tell.
    private static func warning(_ isShort: Bool) -> Double { isShort ? 0 : 2 }

    /// "4.2 GB" as its number and its unit.
    private static func parts(_ megabytes: Int) -> (value: String, unit: String) {
        let words = ServerStats.size(megabytes).split(separator: " ").map(String.init)
        return (words.first ?? "", words.last ?? "")
    }

    @ViewBuilder private func users(_ stats: ServerStats) -> some View {
        if let uses = stats.uses {
            VStack(alignment: .leading, spacing: 0) {
                usersTitle(stats).padding(.bottom, Space.m)
                if !uses.isEmpty || stats.otherMB != nil {
                    MemoryColumns(name: { Text("Maker") }, doing: { Text("Doing") }, memory: { Text("Memory") }, action: { EmptyView() })
                        .font(Typeface.callout).foregroundStyle(Tone.muted)
                        .padding(.bottom, Space.s)
                        .accessibilityHidden(true)
                    rows(uses, other: stats.otherMB, total: stats.memory?.totalMB)
                }
                if let text = ServerLoadModel.note(measured: uses.count, others: others) { note(text).padding(.top, Space.m) }
            }
            .padding(Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glass(Radius.panel)
            .opacity(stats.isFresh(now: now) ? 1 : 0.5)
        } else if stats.at != nil {
            note("Use per maker comes from the service on your server, which Sandtrout can't reach right now.").padding(.horizontal, Space.s)
        }
    }

    private func usersTitle(_ stats: ServerStats) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text("Who is using the memory").font(Typeface.title).accessibilityAddTraits(.isHeader)
            Spacer(minLength: Space.m)
            if let used = stats.usedMB, let memory = stats.memory {
                Text("\(ServerStats.size(used)) in use, \(ServerStats.size(memory.availableMB)) free")
                    .font(Typeface.callout.monospacedDigit()).foregroundStyle(Tone.muted)
            }
        }
        .lineLimit(1)
    }

    private func rows(_ uses: [ServerUse], other: Int?, total: Int?) -> some View {
        let total = max(1, total ?? 1)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(uses.enumerated()), id: \.element.id) { index, use in
                let known = agent(use.id)
                Hairline()
                MemoryRow(name: "@" + BrainWords.clean(use.label), doing: Self.line(doing(use.id), known), megabytes: use.memoryMB, total: total,
                          tint: Spectrum.part(index), agent: known)
            }
            if let other {
                Hairline()
                MemoryRow(name: "Everything else", doing: nil, megabytes: other, total: total, tint: Tone.faint, symbol: "server.rack")
            }
        }
    }

    /// Its own words, after what it needs: nobody should miss that it waits.
    private static func line(_ note: String?, _ agent: ServerAgent?) -> String? {
        guard agent?.needsUser == true else { return note ?? agent?.status }
        return ["Waiting for you", note].compactMap { $0 }.joined(separator: " · ")
    }

    private func note(_ text: String, tint: Color = Tone.muted) -> some View {
        Text(text).font(Typeface.callout).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }
}

/// The table's columns, the same for its headings and its rows.
private struct MemoryColumns<Name: View, Doing: View, Memory: View, Action: View>: View {
    @ViewBuilder let name: () -> Name
    @ViewBuilder let doing: () -> Doing
    @ViewBuilder let memory: () -> Memory
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.m) {
                name().frame(maxWidth: .infinity, alignment: .leading)
                doing().frame(maxWidth: .infinity, alignment: .leading)
                memory().frame(width: MemoryRow.barWidth + 72, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            action().frame(width: 64, alignment: .trailing)
        }
        .lineLimit(1)
    }
}

private struct MemoryRow: View {
    let name: String
    let doing: String?
    let megabytes: Int
    /// The server's whole memory: the bar is this row's share of it.
    let total: Int
    let tint: Color
    var agent: ServerAgent?
    var symbol = "terminal"

    @State private var hovering = false

    static let barWidth: CGFloat = 130

    var body: some View {
        MemoryColumns {
            HStack(spacing: Space.s) {
                mark.frame(width: Size.avatar, height: Size.avatar).accessibilityHidden(true)
                Text(name).font(Typeface.headline).truncationMode(.middle)
            }
        } doing: {
            Text(doing ?? "").font(Typeface.body).foregroundStyle(Tone.muted).help(doing ?? "")
        } memory: {
            HStack(spacing: Space.s) {
                Capsule().fill(Tone.raised).frame(width: Self.barWidth, height: Space.s)
                    .overlay(alignment: .leading) { Capsule().fill(tint).frame(width: min(max(Space.s, Self.barWidth * CGFloat(megabytes) / CGFloat(total)), Self.barWidth)) }
                Text(ServerStats.size(megabytes)).font(Typeface.callout.monospacedDigit()).fixedSize()
            }
        } action: {
            if let agent {
                Button("Open") { agent.open() }.buttonStyle(.secondaryAction).accessibilityLabel("Open \(name)")
            }
        }
        .frame(minHeight: 52)
        .background {
            if hovering {
                RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(Tone.surface).padding(.horizontal, -Space.s)
            }
        }
        // The whole row opens the agent; its button is there for the keyboard and VoiceOver.
        .contentShape(Rectangle())
        .onTapGesture { agent?.open() }
        .onHover { hovering = $0 && agent != nil }
    }

    @ViewBuilder private var mark: some View {
        if let agent {
            if agent.isNaib { WaveMark(isSmall: true) } else { AgentAvatar(kind: agent.kind) }
        } else {
            Image(systemName: symbol).font(Typeface.body).foregroundStyle(Tone.muted)
        }
    }
}
