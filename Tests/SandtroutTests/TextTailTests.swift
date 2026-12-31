import XCTest
@testable import Sandtrout

/// Cutting the end off a terminal's text. It must give what splitting all of it gave.
final class TextTailTests: XCTestCase {
    private func tail(_ text: String, _ count: Int) -> TextTail {
        Array(text.utf8).withUnsafeBytes { TextTail($0, lines: count) }
    }

    /// The whole text split and trimmed, as every read used to do.
    private func splitting(_ text: String) -> [Substring] {
        Array(text.split(separator: "\n", omittingEmptySubsequences: false)
            .reversed().drop(while: { $0.trimmingCharacters(in: .whitespaces).isEmpty }).reversed())
    }

    func testItKeepsWhatSplittingAllOfItKept() {
        let texts = ["", "\n", "one", "one\n", "\none", "\n\none\n\ntwo\n  \n\t\n", "a\nb\nc\nd", "a\n\n\nb  ",
                     "日本語\n絵文字 🐙\n\u{3000}\u{A0}\n", "e\u{301}\n\u{301}x\n", " \n \n "]
        for text in texts {
            let lines = splitting(text)
            for count in 1...6 {
                let cut = tail(text, count)
                XCTAssertEqual(cut.text, lines.suffix(count).joined(separator: "\n"), "\(count) of \(text.debugDescription)")
                XCTAssertEqual(cut.isCut, lines.count > count, "\(count) of \(text.debugDescription)")
            }
        }
    }

    func testNoTextAtAll() {
        XCTAssertEqual(TextTail(UnsafeRawBufferPointer(start: nil, count: 0), lines: 5).text, "")
    }
}
