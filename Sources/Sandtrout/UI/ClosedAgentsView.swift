import SwiftUI

/// The sidebar's closed agents: this Mac's, and the server's while there is one.
struct ClosedAgents: View {
    @ObservedObject var store: SessionStore

    var body: some View {
        if let service = store.brain {
            ClosedOnBoth(store: store, service: service)
        } else if !store.recentlyClosed.isEmpty {
            ClosedFold { ClosedOnMac(store: store, words: "", hasServer: false) }
        }
    }
}

/// The heading that folds the list away.
private struct ClosedFold<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var isOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Button {
                withAnimation(Motion.animation(reduceMotion, Motion.quick)) { isOpen.toggle() }
            } label: {
                SectionHeader("Recently closed") {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Shown" : "Hidden")
            .padding(.horizontal, SidebarMetrics.inset)
            .padding(.top, Space.m)
            .padding(.bottom, Space.xxs)
            if isOpen { content() }
        }
    }
}

private struct ClosedOnBoth: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BrainService
    @StateObject private var model = ClosedAgentsModel()

    private var hasServer: Bool {
        switch service.status {
        case .off, .noServer, .notInstalled: return false
        default: return service.isOn
        }
    }

    var body: some View {
        if hasServer {
            ClosedFold {
                ClosedSearch(model: model)
                ClosedOnServer(store: store, service: service, model: model)
                ClosedOnMac(store: store, words: model.words, hasServer: true)
            }
        } else if !store.recentlyClosed.isEmpty {
            ClosedFold { ClosedOnMac(store: store, words: "", hasServer: false) }
        }
    }
}

private struct ClosedSearch: View {
    @ObservedObject var model: ClosedAgentsModel
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(Tone.muted).accessibilityHidden(true)
            TextField("Name, task or what was said", text: $model.query)
                .focused($isFocused).textFieldStyle(.plain).font(Typeface.callout)
                .accessibilityLabel("Search closed makers")
                .onExitCommand { model.query = "" }
            if model.isLoading { ProgressView().controlSize(.mini).accessibilityLabel("Asking your server") }
            if !model.query.isEmpty { IconButton(symbol: "xmark.circle.fill", help: "Clear search") { model.query = "" } }
        }
        .padding(.horizontal, SidebarMetrics.inset).frame(height: Size.barHeight)
        .well()
        .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(isFocused ? Tone.focus : .clear).allowsHitTesting(false))
        .help("On your server this also looks through the conversations")
    }
}

/// The server's part. As last heard while it can't be reached, and then nothing can be opened.
struct ClosedOnServer: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BrainService
    @ObservedObject var model: ClosedAgentsModel

    private var listing: ClosedAgentsModel.Listing {
        .init(words: model.words, isLive: service.session.isLive, listed: Set(service.session.state.agents.keys))
    }
    /// Those still on the list have their card; a search shows them too, so that it finds everything.
    private var agents: [ClosedAgent]? {
        model.found.map { found in model.words.isEmpty ? found.filter { store.brainSession($0.id) == nil } : found }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            SectionHeader("On your server").padding(.horizontal, SidebarMetrics.inset).padding(.top, Space.s)
            if let problem { line(problem, tint: Palette.attention) }
            if let agents { list(agents) } else if problem == nil { line("Asking your server…") }
        }
        .opensLinks(from: nil)
        .task(id: listing) {
            guard listing.isLive else { return }
            await model.load(listing.words, read: service.read) { BrainWords.unreachable(service.status) }
        }
        .onChange(of: model.words) { model.showsAll = false }
    }

    private var problem: String? {
        guard service.session.isLive else {
            let heard = BrainWords.ago(model.readAt, now: Date()).map { " This is the list from \($0)." } ?? ""
            return BrainWords.unreachable(service.status) + (model.words.isEmpty ? heard : " Only this Mac's are searched.")
        }
        return model.problem
    }

    @ViewBuilder private func list(_ agents: [ClosedAgent]) -> some View {
        let shown = model.showsAll || !model.words.isEmpty ? agents : Array(agents.prefix(ClosedAgentsModel.shownAtFirst))
        if agents.isEmpty {
            line(model.words.isEmpty ? "None. Makers you close stay here for 90 days." : "Nothing on your server matches.")
        }
        ForEach(shown) { agent in
            ServerClosedRow(agent: agent, isListed: store.brainSession(agent.id) != nil, isOpening: model.opening.contains(agent.id)) {
                Task { await model.open(agent, in: store) }
            }
        }
        .disabled(!service.session.isLive)
        .opacity(service.session.isLive ? 1 : 0.6)
        if shown.count < agents.count {
            Button("Show all \(agents.count)") { model.showsAll = true }.modifier(ClosedFootnote())
        } else if model.hasMore {
            line(model.words.isEmpty ? "Older ones are there too: search for them." : "More match. Add a word to narrow it down.")
        }
    }

    private func line(_ text: String, tint: Color = Tone.muted) -> some View {
        Text(text).font(Typeface.caption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SidebarMetrics.inset).padding(.vertical, Space.xxs)
    }
}

private struct ServerClosedRow: View {
    let agent: ClosedAgent
    let isListed: Bool
    let isOpening: Bool
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: Space.s) {
                AgentAvatar(kind: agent.kind, dimmed: true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(agent.label).font(Typeface.body).foregroundStyle(Tone.muted).lineLimit(1)
                    if let task = agent.firstTask { Text(task).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1) }
                    Text(about).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1)
                }
                Spacer(minLength: Space.xs)
                if isOpening { ProgressView().controlSize(.mini) }
                else { Text(isListed ? "Show" : "Reopen").font(Typeface.caption.weight(.medium)).foregroundStyle(Tone.text) }
            }
            .padding(.horizontal, SidebarMetrics.inset).padding(.vertical, Space.s - 1)
            .background(isHovered ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOpening)
        .onHover { isHovered = $0 }
        .help([agent.firstTask, about].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel(["@" + agent.label, agent.firstTask, about].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(isListed ? "Shows it: it is still in the list above" : "Reopens it on your server and goes on with its conversation")
    }

    private var about: String { [agent.ending(now: Date()), agent.project].compactMap { $0 }.joined(separator: " · ") }
}

/// This Mac's own, as they always were.
private struct ClosedOnMac: View {
    @ObservedObject var store: SessionStore
    let words: String
    let hasServer: Bool

    var body: some View {
        let specs = store.recentlyClosed.filter { ClosedAgentsModel.matches($0, words) }
        if !specs.isEmpty {
            if hasServer { SectionHeader("On this Mac").padding(.horizontal, SidebarMetrics.inset).padding(.top, Space.s) }
            // The sidebar shows the latest few; Naib can reach the rest.
            ForEach(words.isEmpty ? Array(specs.prefix(15)) : specs) { spec in
                ClosedRow(spec: spec) { store.reopen(spec) }
            }
            if words.isEmpty {
                Button(hasServer ? "Clear this Mac's list" : "Clear list") { store.forgetClosed() }
                    .modifier(ClosedFootnote())
                    .help(hasServer ? "The server keeps its own list: 90 days, 300 makers at most" : "")
            }
        }
    }
}

private struct ClosedFootnote: ViewModifier {
    func body(content: Content) -> some View {
        content.buttonStyle(.plain).font(Typeface.caption).foregroundStyle(Tone.faint)
            .padding(.horizontal, SidebarMetrics.inset).padding(.top, Space.xs)
    }
}
