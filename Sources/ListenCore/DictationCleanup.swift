import Foundation

public enum DictationCleanup {
    private static let wordCharacter = #"[\p{L}\p{M}\p{N}\p{Pc}]"#
    private static let joiner = #"['’‐‑\-]"#
    private static let wordStart = "(?<!\(wordCharacter))(?<!\(wordCharacter)\(joiner))"
    private static let wordEnd = "(?!\(wordCharacter)|\(joiner)\(wordCharacter))"
    private static let word = "\(wordCharacter)+(?:\(joiner)\(wordCharacter)+)*"
    private static let separator = #"(?:\h*,\h*|\h+)"#
    private static let fillers = try! NSRegularExpression(
        pattern: "\(wordStart)(?:uh{1,3}|um{1,3}|erm|er|hm{2,3}|mm|э{2,3}|эм{1,2}|м{2,3})\(wordEnd)(?:,|…|\\.{3,})?",
        options: .caseInsensitive
    )
    private static let repeatedPhrase = try! NSRegularExpression(
        pattern: "\(wordStart)(\(word))(\\h+)(\(word))\(separator)\\1\\h+\\3\(wordEnd)",
        options: .caseInsensitive
    )
    private static let repeatedWord = try! NSRegularExpression(
        pattern: "\(wordStart)(\(word))\(separator)\\1\(wordEnd)", options: .caseInsensitive
    )
    private static let repeatedCommas = try! NSRegularExpression(pattern: #",(?:\h*,)+"#)
    private static let spaceBeforePunctuation = try! NSRegularExpression(pattern: #"\h+([,.!?;:])"#)
    private static let horizontalSpace = try! NSRegularExpression(pattern: #"\h+"#)
    private static let leadingCommas = try! NSRegularExpression(pattern: #"\A[,\h]+"#)
    private static let quotes: [Character: Character] = ["\"": "\"", "'": "'", "“": "”", "‘": "’", "«": "»", "„": "“"]

    public static func cleanFillersAndStutters(_ text: String) -> String {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutFillers = replacing(fillers, in: original, with: "")
        var cleaned = withoutFillers
        while true {
            let previous = cleaned
            cleaned = collapse(repeatedPhrase, in: cleaned, wordGroups: [1, 3])
            cleaned = collapse(repeatedWord, in: cleaned, wordGroups: [1])
            if cleaned == previous { break }
        }
        cleaned = replacing(repeatedCommas, in: cleaned, with: ",")
        cleaned = replacing(spaceBeforePunctuation, in: cleaned, with: "$1")
        cleaned = replacing(horizontalSpace, in: cleaned, with: " ")
        cleaned = replacing(leadingCommas, in: cleaned, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if withoutFillers != original, cleaned.allSatisfy({ $0.isWhitespace || $0.isPunctuation }) { return "" }
        if original.first?.isUppercase == true || original.first == ",", let first = cleaned.first, first.isLowercase {
            return first.uppercased() + cleaned.dropFirst()
        }
        return cleaned
    }

    public static func validatedPolish(_ polished: String, fallback: String) -> String {
        var cleaned = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isQuoted(original), isQuoted(cleaned) {
            cleaned = cleaned.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty, cleaned.count <= max(fallback.count * 2 + 40, 200) else { return fallback }
        return cleaned
    }

    public static func polish(_ fallback: String, timeout: Duration = .seconds(5),
                              using operation: @escaping @Sendable () async throws -> String) async -> String {
        let polished = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard !Task.isCancelled else { return nil }
                return try? await operation()
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
        guard !Task.isCancelled, let polished else { return fallback }
        return validatedPolish(polished, fallback: fallback)
    }

    private static func isQuoted(_ text: String) -> Bool {
        guard text.count >= 2, let first = text.first, let closing = quotes[first] else { return false }
        return text.last == closing
    }

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
                                       withTemplate: template)
    }

    private static func collapse(_ regex: NSRegularExpression, in text: String, wordGroups: [Int]) -> String {
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        let original = text as NSString
        for match in matches.reversed() {
            guard wordGroups.allSatisfy({ !original.substring(with: match.range(at: $0)).allSatisfy(\.isNumber) })
            else { continue }
            let phrase = NSUnionRange(match.range(at: wordGroups[0]), match.range(at: wordGroups[wordGroups.count - 1]))
            result.replaceCharacters(in: match.range, with: original.substring(with: phrase))
        }
        return result as String
    }
}
