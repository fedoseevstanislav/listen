import Foundation

public struct ReplacementRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let spoken: String
    public let written: String

    public init(id: UUID = UUID(), spoken: String, written: String) {
        self.id = id
        self.spoken = spoken
        self.written = written
    }
}

public struct PersonalDictionary: Codable, Equatable, Sendable {
    public var terms: [String]
    public var replacements: [ReplacementRule]

    public init(terms: [String] = [], replacements: [ReplacementRule] = []) {
        self.terms = terms
        self.replacements = replacements
    }

    public func assemblyAIKeyterms(extraTerms: [String] = [], limit: Int = 100) -> [String] {
        assemblyAIKeyterms(attendees: extraTerms, people: EmptyCollection<String>(), limit: limit)
    }

    public func assemblyAIKeyterms<S1: Sequence, S2: Sequence>(
        attendees: S1,
        people: S2,
        limit: Int = 100
    ) -> [String] where S1.Element == String, S2.Element == String {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var keyterms: [String] = []
        func appendIfValid(_ raw: String, minLength: Int, skipGeneric: Bool) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= minLength, trimmed.count <= 50 else { return false }
            let folded = trimmed.folding(options: .caseInsensitive, locale: nil)
            if skipGeneric && Self.isGenericSpeakerLabel(folded) { return false }
            guard seen.insert(folded).inserted else { return false }
            keyterms.append(trimmed)
            return keyterms.count == limit
        }
        for term in terms {
            if appendIfValid(term, minLength: 1, skipGeneric: false) { return keyterms }
        }
        for term in attendees {
            if appendIfValid(term, minLength: 3, skipGeneric: true) { return keyterms }
        }
        for term in people {
            if appendIfValid(term, minLength: 3, skipGeneric: true) { return keyterms }
        }
        return keyterms
    }

    private static func isGenericSpeakerLabel(_ folded: String) -> Bool {
        switch folded {
        case "me", "remote", "unknown", "you", "speaker":
            return true
        default:
            return folded.hasPrefix("speaker ")
                || folded.hasPrefix("mic speaker ")
                || folded.hasPrefix("system speaker ")
        }
    }

    public func applyingReplacements(to text: String) -> String {
        let edits = replacementEdits(in: text)
        guard !edits.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for edit in edits { result.replaceCharacters(in: edit.range, with: edit.written) }
        return result as String
    }

    private static let regexCacheLock = NSLock()
    nonisolated(unsafe) private static var regexCache: [Data: NSRegularExpression] = [:]

    private static func cachedRegex(for spoken: String) -> NSRegularExpression? {
        let key = Data(spoken.utf8)
        regexCacheLock.lock()
        defer { regexCacheLock.unlock() }
        if let cached = regexCache[key] {
            return cached
        }
        let literal = NSRegularExpression.escapedPattern(for: spoken)
        let pattern = "(?<![\\p{L}\\p{N}\\p{M}])\(literal)(?![\\p{L}\\p{N}\\p{M}])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return nil
        }
        if regexCache.count >= 256 {
            regexCache.removeAll(keepingCapacity: true)
        }
        regexCache[key] = regex
        return regex
    }

    private func replacementEdits(in text: String) -> [(range: NSRange, written: String)] {
        let rules = replacements.map { ($0.spoken.trimmingCharacters(in: .whitespacesAndNewlines), $0.written) }
            .sorted { $0.0.count > $1.0.count }
        var edits: [(range: NSRange, written: String)] = []
        let textRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for (spoken, written) in rules where !spoken.isEmpty {
            guard let regex = Self.cachedRegex(for: spoken) else { continue }
            for match in regex.matches(in: text, range: textRange)
                where !edits.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }) {
                edits.append((match.range, written))
            }
        }
        // Match the original text once so one replacement cannot trigger another.
        return edits.sorted { $0.range.location > $1.range.location }
    }

    func applyingReplacements(to turn: TranscriptTurn) -> TranscriptTurn {
        guard !replacements.isEmpty else { return turn }
        let text = applyingReplacements(to: turn.text)
        guard text != turn.text else { return turn }
        return TranscriptTurn(turnID: turn.turnID, isFinal: turn.isFinal, startSec: turn.startSec, endSec: turn.endSec,
                              track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource, text: text,
                              speakerCluster: turn.speakerCluster, words: turn.words.map(correctedWords))
    }

    private func correctedWords(_ words: [TranscriptWord]) -> [TranscriptWord] {
        var words = words
        let edits = replacementEdits(in: words.map(\.text).joined(separator: " "))
        for edit in edits {
            // An entire corrected phrase keeps its spoken time span when a speaker pass splits the turn again.
            var offset = 0
            var span: Range<Int>?
            var spanStart = 0
            for (index, word) in words.enumerated() {
                let end = offset + word.text.utf16.count
                if span == nil, edit.range.location < end {
                    span = index..<(index + 1)
                    spanStart = offset
                } else if let current = span {
                    span = current.lowerBound..<(index + 1)
                }
                if span != nil, NSMaxRange(edit.range) <= end { break }
                offset = end + 1
            }
            guard let span else { continue }
            let part = NSMutableString(string: words[span].map(\.text).joined(separator: " "))
            let range = NSRange(location: edit.range.location - spanStart, length: edit.range.length)
            part.replaceCharacters(in: range, with: edit.written)
            let replacement = TranscriptWord(startSec: words[span.lowerBound].startSec,
                                             endSec: words[span.upperBound - 1].endSec, text: part as String)
            words.replaceSubrange(span, with: [replacement])
        }
        return words
    }
}

public struct PersonalDictionaryStore: Sendable {
    private let paths: StoragePaths

    public init(paths: StoragePaths) { self.paths = paths }

    public func load() throws -> PersonalDictionary {
        let url = try paths.validatedDirectory(paths.appSupportRoot.appendingPathComponent("dictionary.json"))
        guard let data = try DurableFile.readIfPresent(url) else { return PersonalDictionary() }
        return try JSONDecoder().decode(PersonalDictionary.self, from: data)
    }

    public func save(_ dictionary: PersonalDictionary) throws {
        let url = try paths.validatedDirectory(paths.appSupportRoot.appendingPathComponent("dictionary.json"))
        try FileManager.default.createDirectory(at: paths.appSupportRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try DurableFile.replace(url, with: JSONEncoder().encode(dictionary))
    }
}
