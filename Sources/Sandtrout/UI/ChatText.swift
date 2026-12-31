import SwiftUI

/// The parts of an agent's words that need a look of their own. SwiftUI's own Markdown knows only
/// what stands within a line, so lists, headings and code came out as raw text.
enum ChatBlock: Equatable {
    case paragraph(String)
    case heading(String)
    case item(depth: Int, mark: String, text: String)
    /// Also a table: its columns only line up in one width.
    case code(String)
    case quote(String)
    case rule

    static func blocks(of text: String) -> [ChatBlock] {
        var blocks: [ChatBlock] = [], open: [String] = [], code: [String]?, table: [String] = []
        func closeText() {
            if !open.isEmpty { blocks.append(.paragraph(open.joined(separator: "\n"))) }
            if !table.isEmpty { blocks.append(.code(table.joined(separator: "\n"))) }
            (open, table) = ([], [])
        }
        for line in text.components(separatedBy: "\n") {
            let words = line.trimmingCharacters(in: .whitespaces)
            if words.hasPrefix("```") {
                if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))); code = nil } else { closeText(); code = [] }
            } else if code != nil {
                code?.append(line)
            } else if words.hasPrefix("|") {
                if !open.isEmpty { closeText() }
                table.append(words)
            } else if words.isEmpty {
                closeText()
            } else if let block = marked(words, depth: line.prefix { $0 == " " }.count / 2) {
                closeText()
                blocks.append(block)
            } else if table.isEmpty, open.isEmpty, line.hasPrefix("  "), case .item(let depth, let mark, let text)? = blocks.last {
                // The rest of a list's line.
                blocks[blocks.count - 1] = .item(depth: depth, mark: mark, text: text + "\n" + words)
            } else {
                if !table.isEmpty { closeText() }
                open.append(words)
            }
        }
        // Code whose end is missing is still code.
        if let code { blocks.append(.code(code.joined(separator: "\n"))) }
        closeText()
        return blocks
    }

    private static func marked(_ words: String, depth: Int) -> ChatBlock? {
        if words.count >= 3, ["-", "*", "_"].contains(where: { words.allSatisfy(Set($0).contains) }) { return .rule }
        let parts = words.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let (mark, rest) = (parts[0], parts[1].trimmingCharacters(in: .whitespaces))
        if (1...6).contains(mark.count), mark.allSatisfy({ $0 == "#" }) { return .heading(rest) }
        if ["-", "*", "+"].contains(mark) { return .item(depth: min(depth, 4), mark: "•", text: rest) }
        if mark == ">" { return .quote(rest) }
        if let last = mark.last, ".)".contains(last), (1...3).contains(mark.count - 1), mark.dropLast().allSatisfy({ $0.isASCII && $0.isNumber }) {
            return .item(depth: min(depth, 4), mark: mark, text: rest)
        }
        return nil
    }
}

struct ChatText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(Array(ChatBlock.blocks(of: text).enumerated()), id: \.offset) { _, block in show(block) }
        }
        .lineSpacing(Space.xxs + 1)
        .foregroundStyle(Tone.text)
        .textSelection(.enabled)
    }

    @ViewBuilder private func show(_ block: ChatBlock) -> some View {
        switch block {
        case .paragraph(let words): Text(Self.styled(words)).font(Typeface.body)
        case .heading(let words): Text(Self.styled(words)).font(Typeface.headline).accessibilityAddTraits(.isHeader)
        case .item(let depth, let mark, let words):
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(mark).foregroundStyle(Tone.muted).monospacedDigit()
                Text(Self.styled(words))
            }
            .font(Typeface.body)
            .padding(.leading, CGFloat(depth) * Space.l)
        case .code(let words):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(words).font(Typeface.code).fixedSize().padding(Space.m)
            }
            .well()
        case .quote(let words): Text(Self.styled(words)).font(Typeface.body).foregroundStyle(Tone.muted).padding(.leading, Space.m)
            .overlay(alignment: .leading) { Capsule().fill(Tone.raised).frame(width: Space.xxs) }
        case .rule: Hairline()
        }
    }

    static func styled(_ words: String) -> AttributedString {
        (try? AttributedString(markdown: words, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(words)
    }
}
