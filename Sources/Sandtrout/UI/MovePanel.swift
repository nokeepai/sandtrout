import SwiftUI

/// The small panel shown while the data gets the app's new name. It only shows `progress` and passes on answers.
struct MovePanel: View {
    @ObservedObject var progress: MoveProgress

    private static let width: CGFloat = 440
    private static let markSide: CGFloat = 64
    private var oldApp: String { LegacyNames.apps[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            WaveMark().frame(width: Self.markSide, height: Self.markSide)
            content
        }
        .padding(Space.xl)
        .frame(width: Self.width, alignment: .leading)
        .background(Tone.deep)
    }

    @ViewBuilder private var content: some View {
        switch progress.phase {
        case .choose(let choices):
            choose(choices)
        case .waitingForOldApp:
            words("Waiting for \(oldApp) to close", "If a maker is still working on this Mac, \(oldApp) asks you first. Nothing has been moved yet.")
            buttons { later; Spacer(); button("Ask again", .again) }
        case .oldAppSilent:
            words("\(oldApp) doesn’t answer", "Nothing was moved. Quit \(oldApp) yourself, then try again.")
            buttons { later; Spacer(); primary("Try again", .again) }
        case .moving(let step):
            words("\(oldApp) is now Sandtrout", "Your makers, rings and settings are coming along.")
            MoveStepList(current: step)
        case .failed(let failure):
            failed(failure)
        case .done(let summary, let notes):
            done(summary: summary, notes: notes)
        }
    }

    // MARK: - Two folders with work

    @ViewBuilder private func choose(_ choices: [MoveProgress.DataChoice]) -> some View {
        words("Which data should Sandtrout open?", "There is saved work in two folders. The one you don’t choose stays where it is, and nothing in it is changed.")
        ForEach(choices, id: \.folder) { card($0) }
        buttons { later; Spacer() }
    }

    private func card(_ choice: MoveProgress.DataChoice) -> some View {
        let folder = abbreviateHome(choice.folder.path)
        return HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(folder).font(Typeface.headline).foregroundStyle(Tone.text).textSelection(.enabled)
                text(choice.summary)
                if let date = choice.lastChange {
                    Text("Last changed \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(Typeface.caption)
                        .foregroundStyle(Tone.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            button("Open this one", .use(choice.folder)).accessibilityLabel("Open \(folder)")
        }
        .padding(Space.m)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    // MARK: - The two ends

    @ViewBuilder private func failed(_ failure: DataDirectoryMigration.Failure) -> some View {
        words("The move didn’t work", failure.reason)
        text(failure.isUndone
             ? "Everything is as it was before."
             : "One folder couldn’t be put back. Both the old and the new name still lead to your data.")
        if !progress.hasOldApp { keychain }
        buttons {
            later
            Spacer()
            if progress.hasOldApp {
                button("Open \(oldApp)", .openOldApp)
            } else {
                button("Open without moving", .openWithoutMoving)
            }
            primary("Try again", .again)
        }
    }

    @ViewBuilder private func done(summary: String, notes: [String]) -> some View {
        words("Welcome to Sandtrout", summary)
        ForEach(Array(notes.enumerated()), id: \.offset) { text($0.element) }
        keychain
        buttons { Spacer(); primary("Open Sandtrout", .open) }
    }

    /// Before the app opens, because macOS asks as soon as it does.
    private var keychain: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "key").accessibilityHidden(true)
            Text("""
            macOS may ask up to three times whether Sandtrout may use keys that \(oldApp) saved, as to macOS this is a different \
            app: for your server’s sign-in, for makers on cloud machines, and for the browser. It may want your Mac’s password. \
            For the browser, choose Always Allow, or it asks again.
            """)
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(Typeface.callout)
        .foregroundStyle(Tone.muted)
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    // MARK: - Pieces

    @ViewBuilder private func words(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(title).font(Typeface.title).foregroundStyle(Tone.text).accessibilityAddTraits(.isHeader)
            text(detail)
        }
    }

    private func text(_ words: String) -> some View {
        Text(words)
            .font(Typeface.body)
            .foregroundStyle(Tone.muted)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: Space.s, content: content)
    }

    private var later: some View {
        Button("Not now") { progress.answer(.later) }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
    }

    private func button(_ title: String, _ answer: MoveProgress.Answer) -> some View {
        Button(title) { progress.answer(answer) }.buttonStyle(.secondaryAction)
    }

    private func primary(_ title: String, _ answer: MoveProgress.Answer) -> some View {
        Button(title) { progress.answer(answer) }.buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
    }
}

/// The steps in their order: done, under way, still to come.
private struct MoveStepList: View {
    let current: MoveStep

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(MoveStep.allCases, id: \.self) { step in
                let isDone = step.rawValue < current.rawValue, isCurrent = step == current
                HStack(spacing: Space.s) {
                    StateGlyph(state: isCurrent ? .working : .idle, done: isDone, slot: Size.mark).accessibilityHidden(true)
                    Text(step.words).font(Typeface.body).foregroundStyle(isCurrent ? Tone.text : Tone.muted)
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(isDone ? "Done" : isCurrent ? "Under way" : "Still to come")
            }
        }
    }
}

private extension MoveStep {
    var words: String {
        switch self {
        case .backup: return "Back up settings and saved lists"
        case .conversations: return "Bring Claude Code’s conversations along"
        case .caches: return "Bring the browser along"
        case .data: return "Give the data folder its new name"
        case .check: return "Check that everything is there"
        }
    }
}
