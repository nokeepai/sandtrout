import SwiftUI

/// The pages agents made, and the one that is open.
struct PagesView: View {
    @ObservedObject private var service = BrainService.shared
    @ObservedObject private var model = PagesModel.shared
    @State private var showsSources = false
    @State private var deleting: AgentPage?

    var body: some View {
        // Sorted once for each redraw: the service has news often.
        let pages = PagesModel.pages(in: service.session.state)
        VStack(spacing: 0) {
            if let page = pages.first(where: { $0.id == model.openID }) {
                OpenPage(page: page, showsSources: $showsSources, deleting: $deleting)
            } else {
                list(pages)
            }
        }
        .sheet(isPresented: $showsSources) { DataSourcesView { showsSources = false } }
        .confirmationDialog("Delete this page?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { page in
            Button("Delete page", role: .destructive) { Task { await model.act("page.delete", page) } }
        } message: { page in Text("“\(page.shownTitle)” and its earlier versions are removed from your server. You can't undo this.") }
    }

    // MARK: - The list

    /// Wide enough to read. In a wide window the rest stays water.
    private static let widest: CGFloat = 960

    private func list(_ pages: [AgentPage]) -> some View {
        VStack(alignment: .leading, spacing: Space.l) {
            PlaceHeader(title: "Pages", detail: "Reports and dashboards your makers make for you.") {
                if model.isBusy { ProgressView().controlSize(.small) }
                Button("Data sources…") { showsSources = true }.buttonStyle(.secondaryAction)
            }
            if let problem = model.actionProblem { ProblemLine(text: problem) }
            if !pages.isEmpty, !service.canAct { ProblemLine(text: unavailable) }
            content(pages)
        }
        .frame(maxWidth: Self.widest, maxHeight: .infinity, alignment: .topLeading)
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var unavailable: String { service.session.isLive ? ActionsOff.howTo : BrainWords.unreachable(service.status) }

    @ViewBuilder private func content(_ pages: [AgentPage]) -> some View {
        if !pages.isEmpty {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(pages) { page in
                        if page.id != pages.first?.id { SettingsDivider() }
                        PageRow(page: page, deleting: $deleting)
                    }
                }
                .padding(.vertical, Space.xs)
                .glass(Radius.pane)
            }
        } else if service.canAct {
            EmptyMessage(symbol: SidebarPlace.pages.symbol, title: "No pages yet", detail: "Ask any maker for one, like “Make me a page with this week's test results”. Pin a page to keep it in the sidebar.")
        } else if case .connecting = service.status {
            VStack(spacing: Space.s) {
                ProgressView().controlSize(.small)
                Text("Connecting to your server…").font(Typeface.callout).foregroundStyle(Tone.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: Space.m) {
                EmptyMessage(symbol: "exclamationmark.triangle", title: "Sandtrout can't show your pages right now", detail: unavailable).frame(maxHeight: Size.picker)
                HStack(spacing: Space.s) {
                    Button("Server settings…") { AccountsController.shared.show(.cloud) }
                    Button("Try again") { service.tryAgain() }
                }
                .buttonStyle(.secondaryAction)
                Spacer(minLength: 0)
            }
        }
    }
}

private struct PageRow: View {
    let page: AgentPage
    @Binding var deleting: AgentPage?
    @ObservedObject private var model = PagesModel.shared
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Space.m) {
            Button { model.openID = page.id } label: {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(page.shownTitle).font(Typeface.headline).foregroundStyle(Tone.text).lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(([page.shownMaker] + [BrainWords.ago(page.updatedAt, now: context.date).map { "changed " + $0 }].compactMap { $0 }).joined(separator: " · "))
                            .font(Typeface.callout).foregroundStyle(Tone.muted).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PageOpenStyle())
            if page.isPinned {
                Image(systemName: "pin.fill").font(Typeface.caption).foregroundStyle(Tone.muted).accessibilityLabel("Pinned")
            } else {
                Button("Pin") { Task { await model.act("page.pin", page) } }.buttonStyle(.secondaryAction).disabled(model.isBusy)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .background(hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .padding(Space.xs)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { PageActions(page: page, deleting: $deleting) }
    }
}

/// Answers the press at once, before the page loads.
private struct PageOpenStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// What the owner can do with a page. Only what the service knows is offered.
private struct PageActions: View {
    let page: AgentPage
    @Binding var deleting: AgentPage?
    @ObservedObject private var model = PagesModel.shared
    @ObservedObject private var sources = DataSources.shared

    private var names: [String] { Array(Set(OwnData.names + sources.sources.flatMap(\.reads).map(\.name) + page.data)).sorted() }

    var body: some View {
        if !page.isPinned {
            Button("Pin to sidebar") { Task { await model.act("page.pin", page) } }
        } else if !model.missing.contains("page.unpin") {
            Button("Unpin") { Task { await model.act("page.unpin", page) } }
        }
        Menu("Data it may show") {
            ForEach(names, id: \.self) { name in
                Toggle(name, isOn: Binding(get: { page.data.contains(name) }, set: { allowed in
                    Task { await model.act(allowed ? "page.use_data" : "page.drop_data", page, ["data": .array([.string(name)])]) }
                }))
                .disabled(page.data.contains(name) && model.missing.contains("page.drop_data"))
            }
        }
        if !model.missing.contains("page.delete") {
            Divider()
            Button("Delete…", role: .destructive) { deleting = page }
        }
    }
}

struct ProblemLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.attention).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(Typeface.callout)
        .foregroundStyle(Tone.text)
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .needsYou(true)
    }
}

// MARK: - One page

/// Sandtrout's own bar, which a page can't draw over, and the page below it.
private struct OpenPage: View {
    let page: AgentPage
    @Binding var showsSources: Bool
    @Binding var deleting: AgentPage?
    @ObservedObject private var service = BrainService.shared
    @ObservedObject private var model = PagesModel.shared
    @ObservedObject private var desk = PageDataDesk.shared
    @ObservedObject private var sources = DataSources.shared

    /// Loads anew for another version, and once the service is back if there is nothing to show yet.
    private struct Wanted: Hashable {
        let key: PagesModel.Key
        let canLoad: Bool
    }

    private var wanted: Wanted {
        let key = model.key(page)
        return Wanted(key: key, canLoad: model.ready?.key == key || service.canAct)
    }

    var body: some View {
        VStack(spacing: Size.inset) {
            bar
            if let problem = model.actionProblem { ProblemLine(text: problem) }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
                .glass(Radius.pane)
        }
        .padding(Size.inset)
        .task(id: wanted) { await model.load(page) }
    }

    private var bar: some View {
        HStack(spacing: Space.s) {
            Button { model.openID = nil } label: { Label("Pages", systemImage: "chevron.left").labelStyle(CompactLabelStyle()) }
                .buttonStyle(.secondaryAction).keyboardShortcut(.upArrow).help("Back to all pages (⌘↑)")
            Text(page.shownTitle).font(Typeface.headline).lineLimit(1).truncationMode(.tail).help(page.shownTitle)
            // Gives way first in a narrow window, then the news. The title and the buttons stay.
            Text(page.shownMaker).font(Typeface.callout).foregroundStyle(Tone.muted).lineLimit(1).layoutPriority(-2).help(page.shownMaker)
            Spacer(minLength: Space.s)
            news.layoutPriority(-1)
            if model.isBusy { ProgressView().controlSize(.small) }
            if model.version != nil {
                Button("Show newest") { model.version = nil }.buttonStyle(.secondaryAction)
            } else if !page.isPinned {
                Button("Pin") { Task { await model.act("page.pin", page) } }.buttonStyle(.secondaryAction).disabled(model.isBusy)
            }
            Button { model.reload() } label: { Label("Reload", systemImage: "arrow.clockwise").labelStyle(CompactLabelStyle()) }
                .buttonStyle(.secondaryAction).help("Reload the page")
            Menu("More") {
                PageActions(page: page, deleting: $deleting)
                if !page.earlierVersions.isEmpty {
                    Menu("Earlier versions") { ForEach(page.earlierVersions, id: \.self) { old in Button("Version \(old)") { model.version = old } } }
                }
                Button("Data sources…") { showsSources = true }
            }
            .menuStyle(.button)
            .buttonStyle(.secondaryAction)
            .fixedSize()
        }
        .padding(Space.s)
        .glass(Radius.pane)
    }

    private var news: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let news = PageNews.line(page, answers: desk.answers, now: context.date)
            Text((model.version.map { "Version \($0), not the newest · " } ?? "") + news.text)
                .font(Typeface.callout)
                .foregroundStyle(news.needsLook || model.version != nil ? Palette.attention : Tone.muted)
                .lineLimit(1).truncationMode(.tail).help(news.text)
        }
    }

    @ViewBuilder private var content: some View {
        let key = model.key(page)
        if let ready = model.ready, ready.key == key {
            PageWebView(id: page.id, html: ready.html, rules: ready.rules, data: { [model] name in await model.data(name, for: key.id) },
                        failed: { [model] why in model.failed(why, key) })
                .id(key)
                .accessibilityLabel("Page \(page.shownTitle)")
        } else if let problem = model.problem {
            VStack(spacing: Space.m) {
                EmptyMessage(symbol: "exclamationmark.triangle", title: "Sandtrout can't show this page", detail: problem).frame(maxHeight: Size.picker)
                Button("Try again") { model.reload() }.buttonStyle(.secondaryAction)
                Spacer(minLength: 0)
            }
        } else {
            VStack(spacing: Space.s) {
                ProgressView().controlSize(.small)
                Text("Loading the page…").font(Typeface.callout).foregroundStyle(Tone.muted)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
