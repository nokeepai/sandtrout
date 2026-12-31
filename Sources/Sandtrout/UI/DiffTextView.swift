import AppKit
import SwiftUI

/// A diff in one native text view: one layout pass for the whole patch instead of a view per
/// line, so large diffs scroll at full frame rate and select and copy like text.
///
/// Unified diffs are plain paragraphs with a line-number gutter; tints span the full width and
/// are drawn in one pass under the text. Side-by-side diffs are a two-column text table.
/// It has no fill of its own: it reads in the app's ink on whatever pane or well holds it, by
/// night and by day, which the terminal's own colours would not.
struct DiffText: NSViewRepresentable {
    /// Which file and scope this is: the view returns to the top only when it changes, not when
    /// the agent edits the file being read.
    var identity = ""
    let lines: [PatchLine]
    let sideBySide: Bool
    /// New-file line numbers that carry a review comment, marked in the gutter.
    let commented: Set<Int>
    /// Double-click on a line of the new file.
    let onComment: ((PatchLine) -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        let textView = DiffTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 0, height: Space.xs)
        // Created at zero size: without an open-ended max size it could never grow to its text.
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.layoutManager?.allowsNonContiguousLayout = true
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? DiffTextView else { return }
        textView.onComment = onComment
        let key = DiffTextView.Content(lines: lines, sideBySide: sideBySide, commented: commented)
        guard textView.content != key else { return }
        let sameLines = textView.content?.lines == lines && textView.content?.sideBySide == sideBySide
        textView.content = key
        textView.lineByID = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        textView.commented = commented
        if sameLines {
            // Only the comment markers changed: redraw, keep the scroll position.
            textView.needsDisplay = true
            return
        }
        let text = sideBySide ? DiffDocument.split(lines) : DiffDocument.unified(lines)
        textView.textStorage?.setAttributedString(text)
        if textView.identity != identity {
            textView.identity = identity
            textView.scroll(.zero)
        }
    }
}

/// The bar above a file's diff: its name, the folder it's in, and how much changed.
struct DiffFileHeader: View {
    let path: String
    var added: Int?
    var removed: Int?
    /// Goes to the file before (-1) or after (1); without it there are no arrows.
    var step: ((Int) -> Void)?
    var hasPrevious = false
    var hasNext = false

    var body: some View {
        HStack(spacing: Space.xs) {
            name
            if let step {
                HStack(spacing: 0) {
                    IconButton(symbol: "chevron.up", help: "Previous file") { step(-1) }
                        .disabled(!hasPrevious).opacity(hasPrevious ? 1 : 0.4)
                    IconButton(symbol: "chevron.down", help: "Next file") { step(1) }
                        .disabled(!hasNext).opacity(hasNext ? 1 : 0.4)
                }
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, step == nil ? Space.m : Space.xs)
        .frame(height: Size.barHeight)
        .frame(maxWidth: .infinity)
        .background(Tone.surface)
    }

    private var name: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "doc.text").font(Typeface.caption).foregroundStyle(Tone.faint)
            Text((path as NSString).lastPathComponent)
                .font(Typeface.code.weight(.semibold))
                .foregroundStyle(Tone.text)
                .layoutPriority(1)
            Text((path as NSString).deletingLastPathComponent)
                .font(Typeface.caption)
                .foregroundStyle(Tone.faint)
                .truncationMode(.head)
            Spacer(minLength: Space.xs)
            if let added, let removed { DiffCount(added: added, removed: removed).fixedSize() }
        }
        .lineLimit(1)
        .help(path)
        .accessibilityElement(children: .combine)
    }
}

/// Builds the attributed text for a diff.
@MainActor
enum DiffDocument {
    static let kindKey = NSAttributedString.Key("KuronamiDiffKind")
    static let lineKey = NSAttributedString.Key("KuronamiDiffLine")

    private static var font: NSFont { Typeface.codeNS }
    /// Room for a five-digit line number and its + or −.
    private static let gutter: CGFloat = 50
    private static let splitGutter: CGFloat = 36

    /// One monospaced column.
    private static let column: CGFloat = ("0" as NSString).size(withAttributes: [.font: Typeface.codeNS]).width

    /// How far a wrapped line's continuation starts past the text column: the code's own
    /// indentation plus two columns, so a wrapped line hangs under its code, not the gutter.
    static func hangingIndent(_ text: String) -> CGFloat {
        let leading = text.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        return CGFloat(leading + 2) * column
    }

    private static func paragraph(textAt start: CGFloat, for text: String) -> NSMutableParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: start)]
        paragraph.headIndent = start + hangingIndent(text)
        paragraph.lineBreakMode = .byCharWrapping
        // Air between lines, inside the line so the tints still meet.
        paragraph.lineHeightMultiple = 1.15
        return paragraph
    }

    static func unified(_ lines: [PatchLine]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        // Most lines share a few indents, and making a style is what costs in a long diff.
        var styles: [CGFloat: NSParagraphStyle] = [:]
        for line in lines {
            let start = result.length
            let numberText = line.kind == .removed ? line.oldNumber.map(String.init) : line.newNumber.map(String.init)
            let padded = String(repeating: " ", count: max(0, 5 - (numberText?.count ?? 0))) + (numberText ?? "")
            result.append(NSAttributedString(string: line.kind == .header ? "" : padded,
                                             attributes: [.font: font, .foregroundColor: tint(line.kind) ?? Ink.faint]))
            result.append(NSAttributedString(string: "\t" + line.text + "\n", attributes: codeAttributes(line)))
            let code = line.kind == .header ? "" : line.text, indent = hangingIndent(code)
            let style = styles[indent] ?? paragraph(textAt: gutter + Space.s, for: code)
            styles[indent] = style
            result.addAttributes([.paragraphStyle: style, kindKey: kindName(line.kind), lineKey: line.id],
                                 range: NSRange(location: start, length: result.length - start))
        }
        return result
    }

    static func split(_ lines: [PatchLine]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let table = NSTextTable()
        table.numberOfColumns = 2
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        for (row, split) in SplitRow.rows(from: lines).enumerated() {
            if let header = split.header {
                append(header, text: header.text, number: nil, to: result, table: table, row: row, column: 0, span: 2)
                continue
            }
            append(split.left, text: split.left?.text ?? "", number: split.left?.oldNumber, to: result, table: table, row: row, column: 0, span: 1)
            append(split.right, text: split.right?.text ?? "", number: split.right?.newNumber, to: result, table: table, row: row, column: 1, span: 1)
        }
        return result
    }

    private static func append(_ line: PatchLine?, text: String, number: Int?, to result: NSMutableAttributedString,
                               table: NSTextTable, row: Int, column: Int, span: Int) {
        let block = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: span)
        block.setValue(CGFloat(100 / 2 * span), type: .percentageValueType, for: .width)
        block.setWidth(Space.xxs, type: .absoluteValueType, for: .padding)
        if let kind = line?.kind, kind == .added || kind == .removed {
            block.backgroundColor = wash(kind)
        }
        let style = paragraph(textAt: splitGutter + Space.xs, for: line?.kind == .header ? "" : text)
        style.textBlocks = [block]
        let start = result.length
        let numberText = number.map { String(repeating: " ", count: max(0, 4 - String($0).count)) + String($0) } ?? ""
        result.append(NSAttributedString(string: numberText, attributes: [
            .font: font, .foregroundColor: line.flatMap { tint($0.kind) } ?? Ink.faint,
        ]))
        let attributes = line.map(codeAttributes) ?? [.font: font]
        result.append(NSAttributedString(string: "\t" + text + "\n", attributes: attributes))
        var extra: [NSAttributedString.Key: Any] = [.paragraphStyle: style]
        if let line { extra[lineKey] = line.id }
        result.addAttributes(extra, range: NSRange(location: start, length: result.length - start))
    }

    private static func codeAttributes(_ line: PatchLine) -> [NSAttributedString.Key: Any] {
        [.font: font,
         .foregroundColor: line.kind == .header ? Ink.muted : Ink.text]
    }

    /// Beside the number, so a change reads without telling red from green. Drawn, not text, so
    /// copied lines stay as they were.
    static func sign(_ kind: PatchLine.Kind) -> NSAttributedString? {
        switch kind {
        case .added: return plus
        case .removed: return minus
        case .header, .context: return nil
        }
    }

    /// After a five-digit number.
    static let signX = column * 5.5
    static let ascender = Typeface.codeNS.ascender
    private static let plus = NSAttributedString(string: "+", attributes: [.font: Typeface.codeNS, .foregroundColor: Ink.running])
    private static let minus = NSAttributedString(string: "−", attributes: [.font: Typeface.codeNS, .foregroundColor: Ink.failed])

    static func kindName(_ kind: PatchLine.Kind) -> String {
        switch kind {
        case .added: return "added"
        case .removed: return "removed"
        case .header: return "header"
        case .context: return "context"
        }
    }

    static func tint(_ kind: PatchLine.Kind) -> NSColor? {
        switch kind {
        case .added: return Ink.running
        case .removed: return Ink.failed
        case .header, .context: return nil
        }
    }

    /// The band behind a line: green, red, or a quiet one where a new part of the file starts.
    static func wash(_ kind: PatchLine.Kind) -> NSColor? {
        switch kind {
        case .added: return addedWash
        case .removed: return removedWash
        case .header: return Ink.surface
        case .context: return nil
        }
    }

    private static let addedWash = wash(of: Ink.running)
    private static let removedWash = wash(of: Ink.failed)

    /// `withAlphaComponent` alone would fix the colour to the appearance it was made in, and a
    /// table block keeps it when the theme changes.
    private static func wash(of color: NSColor) -> NSColor {
        NSColor(name: nil) { NSColor(cgColor: color.cg($0))?.withAlphaComponent(0.14) ?? color }
    }

    static func kind(named name: String) -> PatchLine.Kind? {
        switch name {
        case "added": return .added
        case "removed": return .removed
        case "header": return .header
        default: return nil
        }
    }
}

/// Draws full-width line tints and comment markers under the text, and turns double-clicks
/// into review comments.
final class DiffTextView: NSTextView {
    struct Content: Equatable {
        let lines: [PatchLine]
        let sideBySide: Bool
        let commented: Set<Int>
    }

    var content: Content?
    var identity: String?
    var lineByID: [Int: PatchLine] = [:]
    var commented: Set<Int> = []
    var onComment: ((PatchLine) -> Void)?

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let visible = layoutManager.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: textContainer)
        layoutManager.enumerateLineFragments(forGlyphRange: visible) { fragment, _, _, glyphs, _ in
            let index = layoutManager.characterIndexForGlyph(at: glyphs.location)
            guard index < storage.length else { return }
            let line = NSRect(x: 0, y: fragment.minY + origin.y, width: self.bounds.width, height: fragment.height)
            if let name = storage.attribute(DiffDocument.kindKey, at: index, effectiveRange: nil) as? String,
               let kind = DiffDocument.kind(named: name), let wash = DiffDocument.wash(kind) {
                wash.setFill()
                line.fill(using: .sourceOver)
                if let tint = DiffDocument.tint(kind) {
                    tint.setFill()
                    NSRect(x: 0, y: line.minY, width: 2, height: line.height).fill()
                }
                // Only where the line starts, not where it wraps.
                if let sign = DiffDocument.sign(kind), index == 0 || storage.mutableString.character(at: index - 1) == 10 {
                    let baseline = line.minY + layoutManager.location(forGlyphAt: glyphs.location).y
                    sign.draw(at: NSPoint(x: DiffDocument.signX, y: baseline - DiffDocument.ascender))
                }
            }
            if let id = storage.attribute(DiffDocument.lineKey, at: index, effectiveRange: nil) as? Int,
               let number = self.lineByID[id]?.newNumber, self.commented.contains(number) {
                Ink.text.setFill()
                NSBezierPath(ovalIn: NSRect(x: 4, y: line.midY - 3, width: 6, height: 6)).fill()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2, let storage = textStorage, storage.length > 0 else {
            super.mouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        if let clamped = characterIndex(onLineAt: point), let line = commentable(at: clamped, in: storage) {
            onComment?(line)
        } else {
            super.mouseDown(with: event)
        }
    }

    /// N and P go from change to change. Up and Down go line by line, and C or Return comments on
    /// the line reached: the keyboard's double-click.
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return super.keyDown(with: event) }
        switch event.charactersIgnoringModifiers {
        case "n": return selectChange(forward: true)
        case "p": return selectChange(forward: false)
        default: break
        }
        guard onComment != nil else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .upArrow?: selectLine(forward: false)
        case .downArrow?: selectLine(forward: true)
        case .carriageReturn?, .enter?:
            if !commentOnSelectedLine() { super.keyDown(with: event) }
        default:
            if event.charactersIgnoringModifiers == "c", commentOnSelectedLine() { return }
            super.keyDown(with: event)
        }
    }

    /// Selects the next line a comment can go on. Stays put at either end.
    func selectLine(forward: Bool) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let text = storage.string as NSString, selected = selectedRange()
        let current = selected.length > 0 ? commentable(at: selected.location, in: storage)?.id : nil
        var range = text.paragraphRange(for: NSRange(location: min(selected.location, storage.length - 1), length: 0))
        while true {
            if let line = commentable(at: range.location, in: storage), line.id != current {
                setSelectedRange(range)
                scrollRangeToVisible(range)
                return
            }
            let next = forward ? NSMaxRange(range) : range.location - 1
            guard next >= 0, next < storage.length else { return }
            range = text.paragraphRange(for: NSRange(location: next, length: 0))
        }
    }

    /// Selects the first line of the next or previous block of changes. Stays put at either end.
    func selectChange(forward: Bool) {
        let selected = selectedRange(), starts = changeStarts()
        let target = forward
            ? starts.first { selected.length == 0 ? $0.location >= selected.location : $0.location > selected.location }
            : starts.last { $0.location < selected.location }
        guard let target else { return }
        setSelectedRange(target)
        scrollRangeToVisible(target)
    }

    private func changeStarts() -> [NSRange] {
        guard let storage = textStorage else { return [] }
        let text = storage.string as NSString
        var starts: [NSRange] = [], wasChange = false, location = 0
        while location < text.length {
            let range = text.paragraphRange(for: NSRange(location: location, length: 0))
            let id = storage.attribute(DiffDocument.lineKey, at: location, effectiveRange: nil) as? Int
            // Side by side, a cell without a line stands beside an added or removed one.
            let kind = id.flatMap { lineByID[$0]?.kind }
            let isChange = kind == nil || kind == .added || kind == .removed
            if isChange, !wasChange { starts.append(range) }
            wasChange = isChange
            location = NSMaxRange(range)
        }
        return starts
    }

    /// False when no line that takes a comment is selected.
    func commentOnSelectedLine() -> Bool {
        guard let storage = textStorage, selectedRange().length > 0,
              let line = commentable(at: selectedRange().location, in: storage) else { return false }
        onComment?(line)
        return true
    }

    /// The line at a character, when it is in the new file and so can carry a comment.
    private func commentable(at index: Int, in storage: NSTextStorage) -> PatchLine? {
        guard onComment != nil, index < storage.length, let id = storage.attribute(DiffDocument.lineKey, at: index, effectiveRange: nil) as? Int,
              let line = lineByID[id], line.newNumber != nil, line.kind != .header else { return nil }
        return line
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard let storage = textStorage, storage.length > 0 else { return menu }
        if let index = characterIndex(onLineAt: convert(event.locationInWindow, from: nil)),
           let line = commentable(at: index, in: storage) {
            let item = NSMenuItem(title: "Add review comment", action: #selector(commentFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = line.id
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        menu.addItem(.separator())
        for (title, key, action) in [("Next change", "n", #selector(nextChange(_:))), ("Previous change", "p", #selector(previousChange(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = []
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// The character under `point`, or nil when it isn't on a line: below the last one, the
    /// nearest character would otherwise be the last line's and the comment would land there.
    private func characterIndex(onLineAt point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let origin = textContainerOrigin
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer)
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        guard local.y >= fragment.minY, local.y < fragment.maxY else { return nil }
        return min(max(layoutManager.characterIndexForGlyph(at: glyph), 0), storage.length - 1)
    }

    @objc private func nextChange(_ sender: NSMenuItem) { selectChange(forward: true) }
    @objc private func previousChange(_ sender: NSMenuItem) { selectChange(forward: false) }

    @objc private func commentFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int, let line = lineByID[id] else { return }
        onComment?(line)
    }
}
