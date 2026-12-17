import Foundation

public struct DictionarySuggestion: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { "\(spoken.lowercased())->\(written.lowercased())" }
    public let spoken: String
    public let written: String
    public var count: Int
    public var lastSeenAt: Date

    public init(spoken: String, written: String, count: Int, lastSeenAt: Date) {
        self.spoken = spoken
        self.written = written
        self.count = count
        self.lastSeenAt = lastSeenAt
    }
}

public enum DictationCorrectionLearner {
    private static let word = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:['’‐‑\-][\p{L}\p{N}][\p{L}\p{M}\p{N}]*)*"#
    )
    private static let wordLimit = 120

    public static func detectCorrections(original: String, edited: String) -> [(spoken: String, written: String)] {
        let before = words(in: original)
        let after = words(in: edited)
        guard !before.isEmpty, !after.isEmpty, before.count <= wordLimit, after.count <= wordLimit else { return [] }
        let matches = unchangedWords(before, after)
        let short = before.count <= 2
        guard short || matches.count * 2 >= before.count else { return [] }

        var corrections: [(spoken: String, written: String)] = []
        var seen: Set<String> = []
        var previous = (-1, -1)
        for next in matches + [(before.count, after.count)] {
            defer { previous = next }
            guard next.0 - previous.0 == 2, next.1 - previous.1 == 2 else { continue }
            let spoken = before[previous.0 + 1]
            let written = after[previous.1 + 1]
            let shorterLength = min(spoken.count, written.count)
            let longerLength = max(spoken.count, written.count)
            guard spoken != written, shorterLength >= 2, longerLength <= 128,
                  !spoken.allSatisfy(\.isNumber), !written.allSatisfy(\.isNumber) else { continue }

            // Matching words on both sides support a correction with a different spelling.
            let hasMatchingNeighbors = !short && before.count == after.count && previous.0 >= 0
                && next.0 < before.count && longerLength <= shorterLength * 2
            guard hasMatchingNeighbors || normalizedLevenshtein(spoken.lowercased(), written.lowercased()) <= 0.65
            else { continue }
            guard seen.insert("\(spoken.lowercased())->\(written.lowercased())").inserted else { continue }
            corrections.append((spoken, written))
        }
        return corrections
    }

    private static func words(in text: String) -> [String] {
        var words: [String] = []
        let text = text as NSString
        word.enumerateMatches(in: text as String, range: NSRange(location: 0, length: text.length)) { match, _, stop in
            guard let match else { return }
            words.append(text.substring(with: match.range))
            if words.count > wordLimit { stop.pointee = true }
        }
        return words
    }

    private static func unchangedWords(_ before: [String], _ after: [String]) -> [(Int, Int)] {
        var lengths = Array(repeating: Array(repeating: 0, count: after.count + 1), count: before.count + 1)
        for i in before.indices.reversed() {
            for j in after.indices.reversed() {
                lengths[i][j] = before[i] == after[j]
                    ? 1 + lengths[i + 1][j + 1]
                    : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var matches: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < before.count, j < after.count {
            if before[i] == after[j] {
                matches.append((i, j))
                i += 1
                j += 1
            } else if lengths[i + 1][j] >= lengths[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return matches
    }

    private static func normalizedLevenshtein(_ before: String, _ after: String) -> Double {
        let after = Array(after)
        var previous = Array(0...after.count)
        for (i, lhs) in before.enumerated() {
            var row = [i + 1] + Array(repeating: 0, count: after.count)
            for (j, rhs) in after.enumerated() {
                row[j + 1] = min(row[j] + 1, previous[j + 1] + 1, previous[j] + (lhs == rhs ? 0 : 1))
            }
            previous = row
        }
        return Double(previous[after.count]) / Double(max(before.count, after.count))
    }
}

public actor DictionarySuggestionStore {
    private let paths: StoragePaths

    public init(paths: StoragePaths) { self.paths = paths }

    public func load() throws -> [DictionarySuggestion] {
        guard let data = try DurableFile.readIfPresent(fileURL()) else { return [] }
        return recent(try JSONDecoder().decode([DictionarySuggestion].self, from: data))
    }

    public func record(_ pairs: [(spoken: String, written: String)], existingDictionary: PersonalDictionary,
                       now: Date = Date()) throws -> [DictionarySuggestion] {
        try Task.checkCancellation()
        var suggestions = try load()
        var seen: Set<String> = []
        for (spoken, written) in pairs {
            guard !existingDictionary.replacements.contains(where: {
                $0.spoken.caseInsensitiveCompare(spoken) == .orderedSame
            }), !(spoken.caseInsensitiveCompare(written) == .orderedSame && existingDictionary.terms.contains(written))
            else { continue }
            let candidate = DictionarySuggestion(spoken: spoken, written: written, count: 1, lastSeenAt: now)
            guard seen.insert(candidate.id).inserted else { continue }
            if let index = suggestions.firstIndex(where: { $0.id == candidate.id }) {
                suggestions[index].count += 1
                suggestions[index].lastSeenAt = max(suggestions[index].lastSeenAt, now)
            } else {
                suggestions.append(candidate)
            }
        }
        guard !seen.isEmpty else { return suggestions }
        suggestions = recent(suggestions)
        try save(suggestions)
        return suggestions
    }

    public func dismiss(id: String) throws -> [DictionarySuggestion] {
        let suggestions = try load()
        let remaining = suggestions.filter { $0.id != id }
        if remaining.count != suggestions.count { try save(remaining) }
        return remaining
    }

    private func fileURL() throws -> URL {
        try paths.validatedDirectory(paths.appSupportRoot.appendingPathComponent("dictionary-suggestions.json"))
    }

    private func recent(_ suggestions: [DictionarySuggestion]) -> [DictionarySuggestion] {
        Array(suggestions.sorted {
            $0.lastSeenAt == $1.lastSeenAt ? $0.id < $1.id : $0.lastSeenAt > $1.lastSeenAt
        }.prefix(50))
    }

    private func save(_ suggestions: [DictionarySuggestion]) throws {
        let url = try fileURL()
        let data = try JSONEncoder().encode(suggestions)
        try FileManager.default.createDirectory(at: paths.appSupportRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Task.checkCancellation()
        try DurableFile.replace(url, with: data)
    }
}
