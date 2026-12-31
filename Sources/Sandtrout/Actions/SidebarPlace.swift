import SwiftUI

/// What the sidebar opens besides terminals. Scheduled Tasks and Settings keep their windows.
enum SidebarPlace: String, CaseIterable, Identifiable {
    case naib, pages, servers, tasks, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .naib: return "Naib"
        case .pages: return "Pages"
        case .servers: return "Servers"
        case .tasks: return "Scheduled tasks"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .naib: return "bubble.left.and.text.bubble.right"
        case .pages: return "doc.richtext"
        case .servers: return "server.rack"
        case .tasks: return "clock"
        case .settings: return "gearshape"
        }
    }

    /// The owner can switch the chat and the pages off.
    static let naibKey = "sumiChatIsOn", pagesKey = "pagesAreOn"

    /// A key nobody has set yet counts as on.
    static var showsNaib: Bool { UserDefaults.standard.object(forKey: naibKey) as? Bool ?? true }

    @MainActor func open(in store: SessionStore) {
        switch self {
        case .tasks: ScheduledTasksController.shared.show(nil)
        case .settings: AccountsController.shared.show(.general)
        case .naib, .pages, .servers: store.place = store.place == self ? nil : self
        }
    }
}

/// The rows above the agents.
struct SidebarPlaces: View {
    @ObservedObject var store: SessionStore
    @AppStorage(SidebarPlace.naibKey) private var showsNaib = true
    @AppStorage(SidebarPlace.pagesKey) private var showsPages = true

    private var places: [SidebarPlace] {
        SidebarPlace.allCases.filter { ($0 != .naib || showsNaib) && ($0 != .pages || showsPages) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ForEach(places) { place in
                PlaceRow(place: place, isOpen: store.place == place) { place.open(in: store) }
                if place == .pages { PinnedPageRows(store: store) }
            }
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.s)
    }
}

private struct PlaceRow: View {
    let place: SidebarPlace
    let isOpen: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: place.symbol).font(Typeface.body).foregroundStyle(isOpen ? Tone.text : Tone.muted).frame(width: Size.avatar)
                Text(place.title).font(Typeface.body.weight(isOpen ? .medium : .regular)).foregroundStyle(Tone.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.s)
            .frame(minHeight: Size.barHeight)
            .background(isOpen ? Tone.raised : hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}

/// Covers the terminals while a place is open. Escape, or choosing an agent, goes back to them.
struct PlaceView: View {
    @ObservedObject var store: SessionStore
    /// The window's, for the menus of agents a place shows.
    var actions: SessionActions? = nil

    var body: some View {
        if let place = store.place {
            VStack(spacing: 0) {
                switch place {
                case .naib: NaibChatView(store: store, actions: actions)
                case .pages: PagesView()
                case .servers: ServersView(measure: { try await BrainService.shared.serverLoad() })
                case .tasks, .settings: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(Tone.text)
            .tint(Palette.accent)
            .onExitCommand { store.place = nil }
        }
    }
}
