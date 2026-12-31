import SwiftUI
import WebKit

/// Which page is open, its HTML, and what the owner does with pages.
@MainActor
final class PagesModel: ObservableObject {
    static let shared = PagesModel(service: .shared, sources: .shared, desk: .shared)

    /// What the web view shows. Another one of these makes a new web view.
    struct Key: Hashable {
        let id: String
        let version: Int
        let hash: String?
        /// Taken back data disappears from a page only when it starts anew.
        let data: [String]
        /// A new key is seen at once, also by a page that asks only once.
        let sources: [Int]
        let turn: Int
    }

    struct Ready {
        let key: Key
        let html: String
        let rules: WKContentRuleList
    }

    /// Nil: the list.
    @Published var openID: String? { didSet { if openID != oldValue { (version, ready, problem, actionProblem) = (nil, nil, nil, nil) } } }
    /// An earlier version the owner looks at. Nil: the one that counts.
    @Published var version: Int?
    @Published private(set) var ready: Ready?
    /// Why the open page can't be shown.
    @Published private(set) var problem: String?
    /// Why the last click did nothing.
    @Published var actionProblem: String?
    @Published private(set) var isBusy = false
    /// Actions this service turned out not to have.
    @Published private(set) var missing: Set<String> = []
    @Published private var turn = 0

    private let service: BrainService
    private let sources: DataSources
    private let desk: PageDataDesk
    private var rules: WKContentRuleList?

    init(service: BrainService, sources: DataSources, desk: PageDataDesk) {
        (self.service, self.sources, self.desk) = (service, sources, desk)
    }

    /// Those the service has, pinned ones first.
    static func pages(in state: BrainState) -> [AgentPage] { state.pages.values.sorted(by: AgentPage.order) }

    func key(_ page: AgentPage) -> Key {
        let shown = version ?? page.version
        return Key(id: page.id, version: shown, hash: shown == page.version ? page.hash : nil, data: page.data, sources: sources.turns(page.data), turn: turn)
    }

    func load(_ page: AgentPage) async {
        let key = key(page)
        guard ready?.key != key else { return }
        (ready, problem) = (nil, nil)
        do {
            let answer = try await PagePatience.run("page.read", ["page": .string(page.id), "version": .int(key.version)])
            let html = try AgentPage.html(in: answer, of: page, version: key.version).get()
            let rules = try await lock()
            guard !Task.isCancelled else { return }
            ready = Ready(key: key, html: html, rules: rules)
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
    }

    private func lock() async throws -> WKContentRuleList {
        if let rules { return rules }
        let made = try await LockedWebView.rules()
        rules = made
        return made
    }

    func reload() { turn += 1 }

    func failed(_ why: String, _ key: Key) {
        guard ready?.key == key else { return }
        (ready, problem) = (nil, why)
    }

    /// What the page gets for a name. The owner's list counts as it is now, not as it was when the page opened.
    func data(_ name: String, for id: String) async -> BrainJSON? {
        guard Self.pages(in: service.session.state).first(where: { $0.id == id })?.data.contains(name) == true else { return nil }
        return await desk.answer(name)?.json(name, now: Date())
    }

    // MARK: - The owner's clicks

    func act(_ action: String, _ page: AgentPage, _ fields: [String: BrainJSON] = [:]) async {
        guard !isBusy else { return actionProblem = "That click did nothing, because your last one isn't finished yet. Try again in a moment." }
        (isBusy, actionProblem) = (true, nil)
        defer { isBusy = false }
        do {
            _ = try await PagePatience.run(action, fields.merging(["page": .string(page.id)]) { _, own in own })
            if action == "page.delete", openID == page.id { openID = nil }
        } catch {
            let why = error.localizedDescription
            // The service names the actions it has when it is asked for another.
            if why.contains("no action \(action)") {
                missing.insert(action)
                actionProblem = "The service on your server is too old for that. Update it in Settings › Your server."
            } else { actionProblem = why }
        }
    }
}

/// The pinned pages, under "Pages" in the sidebar. Without one there is nothing.
struct PinnedPageRows: View {
    @ObservedObject var store: SessionStore
    @ObservedObject private var service = BrainService.shared
    @ObservedObject private var model = PagesModel.shared

    var body: some View {
        ForEach(PagesModel.pages(in: service.session.state).filter(\.isPinned)) { page in row(page) }
    }

    private func row(_ page: AgentPage) -> some View {
        let isOpen = store.place == .pages && model.openID == page.id
        return Button {
            store.place = isOpen ? nil : .pages
            model.openID = isOpen ? nil : page.id
        } label: {
            Text(page.shownTitle).font(Typeface.body).foregroundStyle(Tone.text).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, Size.avatar + Space.s + Space.s)
                .padding(.trailing, Space.s)
                .padding(.vertical, Space.xs)
                .background(isOpen ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}
