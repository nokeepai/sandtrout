import Foundation

/// Watches the prompt of a CLI that has just been started on its server, to learn what it draws
/// there while nothing is typed. The words change with every release of a CLI, and the screen's
/// text doesn't say that they are dimmed; a wording Sandtrout didn't know used to look like a draft
/// and held every message back for good.
///
/// A pane on a server can be typed into from elsewhere (a phone, a second attach), so only the
/// first text ever seen in the prompt counts, soon after the start, with no key pressed here and
/// unchanged at a later look. Any doubt ends the watch with nothing learned.
struct PromptHintWatch {
    /// How long after the start the prompt may first show.
    static let window: TimeInterval = 60
    /// How long the text must stay as it was.
    static let steady: TimeInterval = 2

    let startedAt: Date
    let userEdits: Int
    private(set) var isOver = false
    private var first: (text: String, at: Date)?

    init(startedAt: Date, userEdits: Int) {
        self.startedAt = startedAt
        self.userEdits = userEdits
    }

    /// `shown` is what the prompt holds, nil while it isn't drawn. Returns the hint once it is proven.
    mutating func look(_ shown: String?, userEdits: Int, now: Date) -> String? {
        guard !isOver else { return nil }
        guard userEdits == self.userEdits else { return end() }
        guard let shown else { return nil }
        guard let first else {
            guard PromptHints.mayBeHint(shown), now.timeIntervalSince(startedAt) <= Self.window else { return end() }
            self.first = (shown, now)
            return nil
        }
        guard first.text == shown else { return end() }
        guard now.timeIntervalSince(first.at) >= Self.steady else { return nil }
        isOver = true
        return shown
    }

    private mutating func end() -> String? {
        isOver = true
        return nil
    }
}

/// The hints learned so far, per CLI. One start proves a hint for that agent only; a second one
/// that shows the same words proves it for all agents of that CLI, also ones Sandtrout reattaches to.
@MainActor
enum PromptHints {
    static let startsNeeded = 2
    private static let key = "promptHints"
    private static let kept = 20

    /// Replaced in tests.
    static var defaults = UserDefaults.standard

    nonisolated static func mayBeHint(_ text: String) -> Bool {
        text.count <= 120 && text.contains(" ") && !text.contains("[Pasted ")
    }

    static func knows(_ text: String, kind: SessionKind) -> Bool {
        starts(kind)[text].map { $0 >= startsNeeded } ?? false
    }

    static func seenAtStart(_ text: String, kind: SessionKind) {
        var hints = starts(kind)
        guard hints[text] != nil || hints.count < kept else { return }
        hints[text, default: 0] += 1
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[kind.rawValue] = hints
        defaults.set(all, forKey: key)
    }

    private static func starts(_ kind: SessionKind) -> [String: Int] {
        defaults.dictionary(forKey: key)?[kind.rawValue] as? [String: Int] ?? [:]
    }
}

extension TerminalSession {
    /// Its CLI has just been started on its server: the prompt it draws first is an empty one.
    func promptIsFresh(now: Date = Date()) {
        guard spec.isCloud, kind.isAgent else { return }
        ownPromptHint = nil
        promptHintWatch = PromptHintWatch(startedAt: now, userEdits: userEdits)
    }

    func watchPromptHint(_ look: ScreenLook, now: Date = Date()) {
        guard var watch = promptHintWatch else { return }
        let shown = showsAgentPrompt(on: look) ? PromptScreen.promptText(look.text, kind: kind) : nil
        let learned = watch.look(shown, userEdits: userEdits, now: now)
        promptHintWatch = watch.isOver ? nil : watch
        guard let learned, !PromptScreen.inputIsEmpty(look.text, kind: kind) else { return }
        ownPromptHint = learned
        PromptHints.seenAtStart(learned, kind: kind)
    }

    /// The prompt shows words this CLI was seen to draw by itself.
    func showsLearnedHint(_ screen: String) -> Bool {
        guard let shown = PromptScreen.promptText(screen, kind: kind), !shown.isEmpty else { return false }
        return shown == ownPromptHint || PromptHints.knows(shown, kind: kind)
    }
}
