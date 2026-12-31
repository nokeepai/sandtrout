import Foundation

/// When a program on a server may write this Mac's clipboard (OSC 52).
///
/// tmux runs there with the mouse on, so dragging over text in a cloud pane is tmux's selection, and
/// its copy arrives as a program's write like any other. It is let through only as the user's own
/// copy: right after they released the mouse, once, and only with text from the rows they dragged
/// over. Everything else could be a program swapping what the user pastes next.
struct ServerCopy {
    /// The way to the server and back, on a slow line.
    static let answersWithin: TimeInterval = 3

    /// A click with less movement than this only focused the pane.
    static let leastDrag: CGFloat = 4

    private var dragged: (text: String, at: Date)?

    /// The user let go of the mouse; `text` is what the rows between press and release showed.
    mutating func released(over text: String, at now: Date = Date()) {
        dragged = (text, now)
    }

    mutating func allows(_ copy: String, now: Date = Date()) -> Bool {
        guard let dragged, now.timeIntervalSince(dragged.at) < Self.answersWithin else { return false }
        guard Self.shows(dragged.text, copy) else { return false }
        self.dragged = nil
        return true
    }

    /// Whether `copy` is a part of `screen`. Spaces may differ, but a line may end only where one
    /// does on the screen: in a shell that is the difference between text and a command that runs.
    private static func shows(_ screen: String, _ copy: String) -> Bool {
        let shown = solid(screen), wanted = solid(copy)
        guard !wanted.text.isEmpty, wanted.text.count <= shown.text.count else { return false }
        return (0...(shown.text.count - wanted.text.count)).contains { start in
            shown.text[start..<(start + wanted.text.count)].elementsEqual(wanted.text)
                && wanted.ends.allSatisfy { shown.ends.contains($0 + start) || $0 + start == shown.text.count }
        }
    }

    /// The text without spaces, and after how many characters its lines end.
    private static func solid(_ text: String) -> (text: [Character], ends: Set<Int>) {
        var solid: [Character] = [], ends: Set<Int> = []
        for character in text {
            if character.isNewline { if !solid.isEmpty { ends.insert(solid.count) } } else if !character.isWhitespace { solid.append(character) }
        }
        return (solid, ends)
    }
}
