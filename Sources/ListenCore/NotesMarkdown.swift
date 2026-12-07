import Foundation

public enum NotesMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case task(indent: Int, checked: Bool, text: String, lineIndex: Int)
    case bullet(indent: Int, text: String)
    case numbered(indent: Int, ordinal: String, text: String)
    case quote(text: String)
    case codeBlock(language: String?, code: String)
    case divider
    case paragraph(text: String)
}

public enum NotesMarkdown {
    public static func parse(_ markdown: String) -> [NotesMarkdownBlock] {
        parse(lines: sourceLines(in: markdown))
    }

    public static func togglingTask(atLine lineIndex: Int, in markdown: String) -> String {
        let lines = sourceLines(in: markdown)
        guard lines.indices.contains(lineIndex),
              let bracket = lines[lineIndex].firstIndex(of: "[") else { return markdown }

        for block in parse(lines: lines) {
            guard case .task(_, let checked, _, let index) = block, index == lineIndex else { continue }
            let start = markdown.index(after: bracket)
            let end = markdown.index(after: start)
            var updated = markdown
            updated.replaceSubrange(start..<end, with: checked ? " " : "x")
            return updated
        }
        return markdown
    }

    private static func sourceLines(in markdown: String) -> [Substring] {
        // Swift treats CRLF as one Character. Keep empty lines so task indices match the source.
        markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    private static func parse(lines: [Substring]) -> [NotesMarkdownBlock] {
        var blocks: [NotesMarkdownBlock] = []
        var paragraph: [Substring] = []
        var lineIndex = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(text: paragraph.joined(separator: "\n")))
            paragraph.removeAll(keepingCapacity: true)
        }

        while lineIndex < lines.count {
            let index = lineIndex
            let line = lines[index]
            lineIndex += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let fence = trimmed.prefix { $0 == "`" }
            let info = trimmed[fence.endIndex...]

            if trimmed.isEmpty {
                flushParagraph()
            } else if fence.count >= 3, !info.contains("`") {
                flushParagraph()
                let language = info.trimmingCharacters(in: .whitespaces)
                let start = lineIndex
                while lineIndex < lines.count {
                    let closing = lines[lineIndex].trimmingCharacters(in: .whitespaces)
                    if closing.count >= fence.count, closing.allSatisfy({ $0 == "`" }) { break }
                    lineIndex += 1
                }
                let code = lines[start..<lineIndex].joined(separator: "\n")
                blocks.append(.codeBlock(language: language.isEmpty ? nil : language, code: code))
                if lineIndex < lines.count { lineIndex += 1 }
            } else if line.hasPrefix("> ") {
                flushParagraph()
                var quote = [line.dropFirst(2)]
                while lineIndex < lines.count, lines[lineIndex].hasPrefix("> ") {
                    quote.append(lines[lineIndex].dropFirst(2))
                    lineIndex += 1
                }
                blocks.append(.quote(text: quote.joined(separator: "\n")))
            } else if let block = lineBlock(line, trimmed: trimmed, lineIndex: index) {
                flushParagraph()
                blocks.append(block)
            } else {
                paragraph.append(line)
            }
        }
        flushParagraph()
        return blocks
    }

    private static func lineBlock(_ line: Substring, trimmed: String, lineIndex: Int) -> NotesMarkdownBlock? {
        if trimmed == "---" || trimmed == "***" || trimmed == "___" { return .divider }

        let heading = line.prefix { $0 == "#" }
        let headingText = line[heading.endIndex...]
        if (1...6).contains(heading.count), headingText.first == " " {
            return .heading(level: heading.count, text: String(headingText.dropFirst()))
        }

        let leadingWhitespace = line.prefix { $0 == " " || $0 == "\t" }
        let indentColumns = leadingWhitespace.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        let indent = min(indentColumns / 2, 4)
        let item = line[leadingWhitespace.endIndex...]

        if let bullet = item.first, "-*+".contains(bullet), item.dropFirst().first == " " {
            let text = item.dropFirst(2)
            let marker = text.prefix(4)
            if marker == "[ ] " || marker == "[x] " || marker == "[X] " {
                return .task(indent: indent, checked: marker != "[ ] ", text: String(text.dropFirst(4)),
                             lineIndex: lineIndex)
            }
            return .bullet(indent: indent, text: String(text))
        }

        let ordinal = item.prefix { $0.isASCII && $0.isNumber }
        let numberedText = item[ordinal.endIndex...]
        if !ordinal.isEmpty, numberedText.hasPrefix(". ") {
            return .numbered(indent: indent, ordinal: String(ordinal), text: String(numberedText.dropFirst(2)))
        }
        return nil
    }
}
