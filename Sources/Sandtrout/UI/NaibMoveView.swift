import SwiftUI

/// Naib's place while it runs on this Mac: what would move to the server, and the one button that
/// moves it.
struct NaibMoveView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BrainService

    private var move: NaibMove { store.naibMove }
    private var isBusy: Bool { move.step != nil }

    var body: some View {
        if service.naibPlace == .moving, !service.session.isLive {
            VStack(spacing: Space.m) {
                EmptyMessage(symbol: SidebarPlace.naib.symbol, title: "Naib's move isn't finished",
                             detail: "Sandtrout can't tell yet whether Naib reached your server. " + BrainWords.unreachable(service.status)
                                + " Once the server answers, Naib goes on there if it arrived, or here if it didn't.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.s) {
                    if service.isOn { Button("Try again") { service.tryAgain() } }
                    Button("Keep Naib on this Mac…") { store.naibMove.asksToReturn = true }.disabled(isBusy)
                }
                Spacer(minLength: 0)
            }
        } else if !service.session.isLive {
            VStack(spacing: Space.m) {
                EmptyMessage(symbol: SidebarPlace.naib.symbol, title: "Naib runs on this Mac",
                             detail: "On your server it could keep working while this Mac sleeps. " + BrainWords.unreachable(service.status))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.s) {
                    if service.isOn { Button("Try again") { service.tryAgain() } }
                    openNaib
                }
                Spacer(minLength: 0)
            }
        } else if !service.canMoveNaib {
            VStack(spacing: Space.m) {
                EmptyMessage(symbol: SidebarPlace.naib.symbol, title: "Naib runs on this Mac", detail: BrainWords.naibNotReady)
                    .fixedSize(horizontal: false, vertical: true)
                openNaib
                Spacer(minLength: 0)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    intro
                    if service.session.state.naib?.isOpen == true { alreadyThere } else if let list = move.list { found(list) } else { look }
                }
                .padding(.horizontal, Space.s).padding(.bottom, Space.xl)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var openNaib: some View { Button("Open Naib") { store.onShowNaib?() } }

    private var intro: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Move Naib to your server").font(Typeface.title).foregroundStyle(Tone.text).accessibilityAddTraits(.isHeader)
            Text("Naib keeps working there while this Mac sleeps: it hears when your makers finish and starts the next step of its plan. You still write to it here, and you can bring it back at any time.")
                .font(Typeface.body).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var look: some View {
        HStack(spacing: Space.s) {
            Button("See what would move") { Task { await store.lookAtNaibMove() } }.buttonStyle(.primaryAction).disabled(isBusy)
            openNaib
            if move.step == .looking { ProgressView().controlSize(.small) }
        }
    }

    private var alreadyThere: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Naib already runs on your server, and only one can run. If you use that one, the Naib on this Mac stops and its plan ends. What it remembers stays on this Mac.")
                .font(Typeface.callout).foregroundStyle(Palette.attention).fixedSize(horizontal: false, vertical: true)
            Button("Use the one on my server") { store.useNaibOnServer() }.disabled(isBusy)
        }
        .modifier(MovePane())
    }

    // MARK: - What was found

    private func found(_ list: NaibMoveList) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader("Moves to your server")
                DisclosureGroup(list.facts == 1 ? "1 fact it remembers" : "\(list.facts) facts it remembers") { memory }
                DisclosureGroup(list.tasks == 1 ? "1 task of its plan" : "\(list.tasks) tasks of its plan") { plan }
                if list.hasNotes { Text("Its own notes") }
            }
            .modifier(MovePane())
            if !list.folders.isEmpty { folders(list) }
            staysBehind(list)
            BrainNote(text: "Naib's conversation on this Mac ends. It starts a new one on your server, with a written handoff. If anything goes wrong, Naib stays here with everything it has.")
                .padding(.horizontal, Space.s).padding(.top, Space.s)
            HStack(spacing: Space.s) {
                Button("Move Naib") { Task { await store.moveNaibToServer() } }.buttonStyle(.primaryAction).disabled(isBusy)
                Button("Look again") { Task { await store.lookAtNaibMove() } }.disabled(isBusy)
                if isBusy { ProgressView().controlSize(.small) }
            }
        }
        .font(Typeface.body)
    }

    private var memory: some View {
        let memory = store.naibBrain.memory
        return VStack(alignment: .leading, spacing: Space.s) {
            ForEach(memory.projects.keys.sorted(), id: \.self) { path in facts(abbreviateHome(path), memory.projects[path] ?? []) }
            facts("What you prefer", memory.preferences)
            facts("Lessons", memory.lessons)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, Space.m)
    }

    @ViewBuilder private func facts(_ title: String, _ entries: [NaibMemory.Entry]) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(Typeface.callout)
                ForEach(Array(entries.enumerated()), id: \.offset) { BrainNote(text: $0.element.text) }
            }
        }
    }

    private var plan: some View {
        let plan = store.naibBrain.plan
        return VStack(alignment: .leading, spacing: Space.xxs) {
            if let goal = plan.goal { Text(goal).font(Typeface.callout) }
            ForEach(plan.tasks, id: \.id) { task in
                BrainNote(text: task.title + " · " + task.status.rawValue + (task.owner.map { " · @" + $0 } ?? ""))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, Space.m)
    }

    private func folders(_ list: NaibMoveList) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Where your projects are on the server")
            ForEach(list.folders) { folder in
                // The folder over its menu: beside the map there is no room for both on one line.
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(abbreviateHome(folder.path)).lineLimit(1).truncationMode(.middle).help(folder.path)
                    GlowChoice(abbreviateHome(folder.path),
                               selection: Binding(get: { move.folders[folder.path] ?? folder.here ?? "" },
                                                  set: { new in Task { await store.matchNaibFolder(folder.path, with: new) } }),
                               options: [.init("", folder.facts > 0 ? "Not there: \(folder.facts == 1 ? "its 1 fact stays" : "its \(folder.facts) facts stay") here" : "Not there")]
                                   + choices(list, folder).map { .init($0, $0) })
                    .frame(maxWidth: Size.picker, alignment: .leading).disabled(isBusy)
                }
            }
        }
        .modifier(MovePane())
    }

    /// The one in use is always among them, so the menu never shows an empty choice.
    private func choices(_ list: NaibMoveList, _ folder: NaibMoveList.Folder) -> [String] {
        let used = [move.folders[folder.path], folder.here].compactMap { $0 }.filter { !$0.isEmpty }
        return Set(list.checkouts + used).sorted()
    }

    private func staysBehind(_ list: NaibMoveList) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Stays on this Mac")
            if move.secrets > 0 { BrainNote(text: move.secrets == 1 ? "1 line that looks like it holds a key or password." : "\(move.secrets) lines that look like they hold a key or password.", tint: Palette.attention) }
            BrainNote(text: "Phone Mode, arranging your windows, and answering makers' requests for you. With Naib on the server, only you answer them.")
            BrainNote(text: "The desk clock and what you say to it, Tandem, your own Chrome, messages to your phone, and everything in this Mac's folders and apps. Naib can't use these from the server.")
            BrainNote(text: "Your sign-ins. None is copied, so GitHub, Railway, Stripe and databases work only if they are installed and signed in on the server.")
            ForEach(Array(list.remarks.enumerated()), id: \.offset) { BrainNote(text: $0.element) }
        }
        .modifier(MovePane())
    }
}

/// One part of the move, on its own pane of glass.
private struct MovePane: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(Space.l).frame(maxWidth: .infinity, alignment: .leading).glass()
    }
}
