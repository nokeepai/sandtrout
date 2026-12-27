import Foundation

/// The last lines of a terminal's text, without the blank ones at the bottom. Cut from the bytes
/// libghostty hands over, so the scrollback above them is never decoded, split or trimmed.
struct TextTail: Equatable {
    let text: String
    /// Whether more lines stand above the first one kept.
    let isCut: Bool

    init(_ bytes: UnsafeRawBufferPointer, lines count: Int) {
        var end = bytes.count
        var start = Self.lineStart(in: bytes, endingAt: end)
        while Self.isBlank(bytes[start..<end]) {
            guard start > 0 else {
                text = ""
                isCut = false
                return
            }
            end = start - 1
            start = Self.lineStart(in: bytes, endingAt: end)
        }
        var kept = 1
        while kept < count, start > 0 {
            start = Self.lineStart(in: bytes, endingAt: start - 1)
            kept += 1
        }
        text = String(decoding: bytes[start..<end], as: UTF8.self)
        isCut = start > 0
    }

    /// Where the line that ends at `end` (its newline, or the end of the text) begins.
    private static func lineStart(in bytes: UnsafeRawBufferPointer, endingAt end: Int) -> Int {
        var start = end
        while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
        return start
    }

    private static func isBlank(_ line: Slice<UnsafeRawBufferPointer>) -> Bool {
        // Nearly every line shows a visible ASCII character early on, which settles it undecoded.
        if line.contains(where: { $0 < 0x80 && $0 != 0x20 && $0 != 0x09 }) { return false }
        return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces).isEmpty
    }
}
