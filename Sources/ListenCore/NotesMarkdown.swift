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

public struct ExtractedCitations: Equatable, Sendable {
    public let displayText: String
    public let citationIDs: [Int]
}

public enum NotesMarkdown {
    private static let citationPattern = try! NSRegularExpression(
        pattern: #"(?<!\\)\[[ \t]*([0-9]+(?:[ \t]*[,;][ \t]*[0-9]+)*)[ \t]*\](?!\()"#
    )

    public static func parse(_ markdown: String) -> [NotesMarkdownBlock] {
        parse(lines: sourceLines(in: markdown))
    }

    public static func extractCitations(from text: String, maxIndex: Int) -> ExtractedCitations {
        guard maxIndex > 0 else { return ExtractedCitations(displayText: text, citationIDs: []) }
        var ids: [Int] = []
        var seen: Set<Int> = []
        let displayText = replacingLines(in: text) { line in
            let extracted = extractCitations(fromLine: line, maxIndex: maxIndex)
            ids.append(contentsOf: extracted.citationIDs.filter { seen.insert($0).inserted })
            return extracted.displayText
        }
        return ExtractedCitations(displayText: displayText, citationIDs: ids)
    }

    public static func strippingCitations(from markdown: String, maxIndex: Int) -> String {
        guard maxIndex > 0 else { return markdown }
        var openFence: Substring?
        return replacingLines(in: markdown) { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = openFence {
                if closesFence(trimmed, marker: fence) { openFence = nil }
                return String(line)
            }
            if let (marker, _) = openingFence(trimmed) {
                openFence = marker
                return String(line)
            }
            let extracted = extractCitations(fromLine: line, maxIndex: maxIndex)
            // Keep the two trailing spaces that encode a Markdown hard break.
            if !extracted.citationIDs.isEmpty, !extracted.displayText.isEmpty, line.hasSuffix("  ") {
                return extracted.displayText + "  "
            }
            return extracted.displayText
        }
    }

    private static func extractCitations(fromLine line: Substring, maxIndex: Int) -> ExtractedCitations {
        let text = String(line)
        var removals: [Range<String.Index>] = []
        var ids: [Int] = []
        for match in citationPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let marker = Range(match.range, in: text),
                  let numbers = Range(match.range(at: 1), in: text) else { continue }
            let parts = text[numbers].split { $0 == "," || $0 == ";" }
            let values = parts.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard values.count == parts.count, values.allSatisfy({ (1...maxIndex).contains($0) }) else { continue }
            ids.append(contentsOf: values)
            if let last = removals.last, text[last.upperBound..<marker.lowerBound].allSatisfy(\.isWhitespace) {
                removals[removals.count - 1] = last.lowerBound..<marker.upperBound
            } else {
                removals.append(marker)
            }
        }
        guard !removals.isEmpty else { return ExtractedCitations(displayText: text, citationIDs: []) }

        var display = ""
        var start = text.startIndex
        for marker in removals {
            let before = text[start..<marker.lowerBound]
            let end = before.lastIndex { !$0.isWhitespace }.map { text.index(after: $0) } ?? before.startIndex
            let next = text[marker.upperBound...].firstIndex { !$0.isWhitespace } ?? text.endIndex
            if start == text.startIndex, end == start, next != text.endIndex {
                display += before
            } else {
                display += before[..<end]
                if !display.isEmpty, next != text.endIndex, !".,;:!?".contains(text[next]),
                   end != marker.lowerBound || next != marker.upperBound {
                    display += " "
                }
            }
            start = next
        }
        display += text[start...]
        while display.last?.isWhitespace == true { display.removeLast() }
        return ExtractedCitations(displayText: display, citationIDs: ids)
    }

    private static func replacingLines(in text: String, _ transform: (Substring) -> String) -> String {
        var result = ""
        for line in sourceLines(in: text) {
            result += transform(line)
            if line.endIndex != text.endIndex { result.append(text[line.endIndex]) }
        }
        return result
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
            if trimmed.isEmpty {
                flushParagraph()
            } else if let (marker, language) = openingFence(trimmed) {
                flushParagraph()
                let start = lineIndex
                while lineIndex < lines.count {
                    let closing = lines[lineIndex].trimmingCharacters(in: .whitespaces)
                    if closesFence(closing, marker: marker) { break }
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

    private static func openingFence(_ line: String) -> (marker: Substring, language: String)? {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        let marker = line.prefix { $0 == first }
        let info = line[marker.endIndex...]
        guard marker.count >= 3, first != "`" || !info.contains("`") else { return nil }
        return (marker, info.trimmingCharacters(in: .whitespaces))
    }

    private static func closesFence(_ line: String, marker: Substring) -> Bool {
        line.hasPrefix(marker) && line.allSatisfy { $0 == marker.first }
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
