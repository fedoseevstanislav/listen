import Foundation

enum TranscriptTextFormatter {
    static func normalize(_ text: String) -> String {
        guard text.contains("—") else { return text }
        return text.replacingOccurrences(of: #"([\p{L}\p{M}\p{Nd}\p{Pe}\p{Pf}%"'])—(?=\s)"#,
                                         with: "$1 —", options: .regularExpression)
            .replacingOccurrences(of: #"(\s)—(?=\p{L})"#, with: "$1— ", options: .regularExpression)
    }
}

public enum ProvisionalTranscript {
    public typealias Word = TranscriptWord

    static func speaker(for track: AudioTrack) -> String {
        switch track {
        case .mic: "Me"
        case .system: "Remote"
        case .mixed: "Unknown"
        }
    }

    public static func turns(words: [Word], text: String, track: AudioTrack, duration: Double) -> [TranscriptTurn] {
        let speaker = speaker(for: track)
        func turn(_ words: [TranscriptWord]) -> TranscriptTurn {
            TranscriptTurn(startSec: words[0].startSec, endSec: words[words.count - 1].endSec, track: track,
                           speaker: speaker, speakerSource: .trackDefault,
                           text: words.map(\.text).joined(separator: " "), words: words)
        }
        guard let first = words.first else {
            return [TranscriptTurn(startSec: 0, endSec: duration, track: track, speaker: speaker,
                                   speakerSource: .trackDefault, text: text)]
        }

        var turns: [TranscriptTurn] = []
        var start = first.startSec
        var end = start
        var line: [TranscriptWord] = []
        var sentenceEnded = false
        for word in words {
            if !line.isEmpty && (word.startSec - end > 1.5 || sentenceEnded) {
                turns.append(turn(line))
                start = word.startSec
                line.removeAll(keepingCapacity: true)
            }
            line.append(TranscriptWord(startSec: min(duration, word.startSec), endSec: min(duration, word.endSec),
                                       text: word.text))
            end = word.endSec
            sentenceEnded = end - start >= 8 && Self.endsSentence(word.text)
        }
        turns.append(turn(line))
        return turns
    }

    fileprivate static func endsSentence(_ word: String) -> Bool {
        let last = word.reversed().first { !"\"'”’»)]}".contains($0) }
        return last.map { ".!?…。！？".contains($0) } ?? false
    }
}

extension TranscriptTurn {
    func splitByWordLabels(_ labels: [String?]) -> [(TranscriptTurn, String)] {
        guard let words, words.count >= 2, words.count == labels.count else { return [] }
        var runs: [(start: Int, label: String)] = []
        var start = 0
        while start < words.count {
            var end = start + 1
            while end < words.count && labels[end] == labels[start] { end += 1 }
            if let label = labels[start], end - start >= 2 || words[end - 1].endSec - words[start].startSec >= 0.45,
               runs.last?.label != label {
                runs.append((start, label))
            }
            start = end
        }
        guard runs.count >= 2 else { return [] }
        return runs.indices.map { index in
            let start = index == 0 ? 0 : runs[index].start
            let end = index + 1 < runs.count ? runs[index + 1].start : words.count
            let id = index == 0 ? turnID : UUID().uuidString.lowercased()
            return (slice(words: Array(words[start..<end]), id: id), runs[index].label)
        }
    }
}

public struct TranscriptParagraph: Identifiable, Equatable, Sendable {
    public let id: String
    public let speaker: String
    public let speakerGroup: String
    public private(set) var text: String
    public let track: AudioTrack
    public let startSec: Double
    public private(set) var endSec: Double

    private init(turn: TranscriptTurn, text: String) {
        id = turn.turnID
        speaker = turn.speaker
        speakerGroup = turn.speakerGroup
        self.text = text
        track = turn.track
        startSec = turn.startSec
        endSec = turn.endSec
    }

    public static func numberedTranscript(from paragraphs: [Self]) -> String {
        paragraphs.enumerated().map { index, paragraph in
            let seconds = max(0, Int(exactly: paragraph.startSec.rounded(.down)) ?? 0)
            let timestamp = String(format: "%02ld:%02ld", seconds / 60, seconds % 60)
            return "[\(index + 1)] \(paragraph.speaker) (\(timestamp)): \(paragraph.text)"
        }.joined(separator: "\n")
    }

    public static func coalescing(_ turns: [TranscriptTurn]) -> [Self] {
        var paragraphs: [Self] = []
        let ordered = splitOversizedTurns(splitOverlappingTurns(turns.sorted {
            if $0.startSec != $1.startSec { return $0.startSec < $1.startSec }
            return $0.endSec < $1.endSec
        }))
        for turn in ordered {
            let text = TranscriptTextFormatter.normalize(turn.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty else { continue }
            if let last = paragraphs.indices.last,
               paragraphs[last].speaker == turn.speaker,
               paragraphs[last].speakerGroup == turn.speakerGroup,
               paragraphs[last].track == turn.track,
               turn.startSec - paragraphs[last].endSec <= 10 {
                let rewind = repeatedStemLength(before: paragraphs[last].text, next: text)
                var candidate = paragraphs[last].text
                if let rewind {
                    candidate.removeLast(rewind)
                } else {
                    candidate += " "
                }
                candidate += text
                let normalizedCandidate = TranscriptTextFormatter.normalize(candidate)
                if !shouldStartNewParagraph(after: paragraphs[last], next: turn, mergedCount: normalizedCandidate.count) {
                    paragraphs[last].text = normalizedCandidate
                    paragraphs[last].endSec = max(paragraphs[last].endSec, turn.endSec)
                } else {
                    if let rewind, paragraphs[last].text.count > rewind {
                        paragraphs[last].text.removeLast(rewind)
                        paragraphs[last].text = TranscriptTextFormatter.normalize(
                            paragraphs[last].text.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    paragraphs.append(Self(turn: turn, text: text))
                }
            } else {
                paragraphs.append(Self(turn: turn, text: text))
            }
        }
        return paragraphs
    }

    private static let maxParagraphDurationSec: Double = 60
    private static let softMaxParagraphChars = 600
    private static let hardMaxParagraphChars = 1_200

    private static func shouldStartNewParagraph(after current: Self, next turn: TranscriptTurn,
                                                mergedCount: Int) -> Bool {
        if mergedCount > hardMaxParagraphChars { return true }
        let reachedSoftCap = current.text.count >= softMaxParagraphChars
            || turn.startSec - current.startSec >= maxParagraphDurationSec
        return reachedSoftCap && ProvisionalTranscript.endsSentence(current.text)
    }

    private static func splitOversizedTurns(_ turns: [TranscriptTurn]) -> [TranscriptTurn] {
        var usedIDs = Set(turns.map(\.turnID))
        var result: [TranscriptTurn] = []
        result.reserveCapacity(turns.count)

        func nextID(base: String, partIndex: Int) -> String {
            if partIndex == 0 { return base }
            var suffix = partIndex
            var candidate = "\(base)#p\(suffix)"
            while !usedIDs.insert(candidate).inserted {
                suffix += 1
                candidate = "\(base)#p\(suffix)"
            }
            return candidate
        }

        for turn in turns {
            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedTrimmed = TranscriptTextFormatter.normalize(trimmed)
            let duration = max(0, turn.endSec - turn.startSec)
            guard normalizedTrimmed.count > softMaxParagraphChars
                || (duration >= maxParagraphDurationSec && !normalizedTrimmed.isEmpty) else {
                result.append(turn)
                continue
            }
            if let words = turn.words, words.count >= 2,
               words.allSatisfy({ TranscriptTextFormatter.normalize($0.text).count <= hardMaxParagraphChars }) {
                var slices: [[TranscriptWord]] = []
                var current: [TranscriptWord] = []
                var currentText = ""
                var currentChars = 0
                for word in words {
                    let candidate = currentText.isEmpty ? word.text : "\(currentText) \(word.text)"
                    let normalizedCandidate = TranscriptTextFormatter.normalize(candidate)
                    let reachedDuration = !current.isEmpty
                        && word.startSec - current[0].startSec >= maxParagraphDurationSec
                    let shouldBreakOnSentence = !current.isEmpty
                        && (currentChars >= softMaxParagraphChars || reachedDuration)
                        && ProvisionalTranscript.endsSentence(current.last?.text ?? "")
                    if !current.isEmpty && (normalizedCandidate.count > hardMaxParagraphChars || shouldBreakOnSentence) {
                        slices.append(current)
                        current = [word]
                        currentText = word.text
                        currentChars = TranscriptTextFormatter.normalize(word.text).count
                    } else {
                        current.append(word)
                        currentText = candidate
                        currentChars = normalizedCandidate.count
                    }
                }
                if !current.isEmpty { slices.append(current) }
                if slices.count == 1 {
                    result.append(turn)
                } else {
                    for (index, sliceWords) in slices.enumerated() {
                        result.append(turn.slice(words: sliceWords, id: nextID(base: turn.turnID, partIndex: index)))
                    }
                }
                continue
            }

            let tokens = normalizedTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            let totalSourceChars = max(1, normalizedTrimmed.count)
            var chunks: [String] = []
            var current = ""
            func flushCurrent() {
                guard !current.isEmpty else { return }
                chunks.append(current)
                current = ""
            }
            for token in tokens {
                if token.count > hardMaxParagraphChars {
                    flushCurrent()
                    var start = token.startIndex
                    while start < token.endIndex {
                        let end = token.index(start, offsetBy: hardMaxParagraphChars, limitedBy: token.endIndex)
                            ?? token.endIndex
                        chunks.append(String(token[start..<end]))
                        start = end
                    }
                    continue
                }
                let candidate = current.isEmpty ? token : "\(current) \(token)"
                let normalizedCandidate = TranscriptTextFormatter.normalize(candidate)
                let currentDuration = duration * Double(current.count) / Double(totalSourceChars)
                let shouldBreakOnSentence = !current.isEmpty
                    && (current.count >= softMaxParagraphChars || currentDuration >= maxParagraphDurationSec)
                    && ProvisionalTranscript.endsSentence(current)
                if !current.isEmpty && (normalizedCandidate.count > hardMaxParagraphChars || shouldBreakOnSentence) {
                    flushCurrent()
                }
                current = current.isEmpty ? token : TranscriptTextFormatter.normalize("\(current) \(token)")
            }
            flushCurrent()

            if chunks.count <= 1 {
                result.append(turn)
                continue
            }
            let totalChars = max(1, chunks.reduce(0) { $0 + $1.count })
            var offsetChars = 0
            for (index, chunk) in chunks.enumerated() {
                let startSec = turn.startSec + duration * Double(offsetChars) / Double(totalChars)
                offsetChars += chunk.count
                let endSec = index + 1 == chunks.count
                    ? turn.endSec
                    : turn.startSec + duration * Double(offsetChars) / Double(totalChars)
                result.append(TranscriptTurn(
                    turnID: nextID(base: turn.turnID, partIndex: index),
                    isFinal: turn.isFinal,
                    startSec: startSec,
                    endSec: endSec,
                    track: turn.track,
                    speaker: turn.speaker,
                    speakerSource: turn.speakerSource,
                    text: chunk,
                    speakerCluster: turn.speakerCluster
                ))
            }
        }
        return result
    }

    private static func splitOverlappingTurns(_ sortedTurns: [TranscriptTurn]) -> [TranscriptTurn] {
        var result: [(turn: TranscriptTurn, isResumed: Bool)] = []
        result.reserveCapacity(sortedTurns.count)
        var usedIDs = Set(sortedTurns.map(\.turnID))

        for index in sortedTurns.indices {
            let turn = sortedTurns[index]
            guard let words = turn.words, words.count >= 2,
                  zip(words, words.dropFirst()).allSatisfy({ $0.startSec <= $1.startSec }) else {
                result.append((turn, false))
                continue
            }

            var splitIndices = Set<Int>()
            for otherIndex in (index + 1)..<sortedTurns.count {
                let other = sortedTurns[otherIndex]
                if other.startSec >= turn.endSec { break }
                guard other.startSec > turn.startSec else { continue }
                guard other.speaker != turn.speaker || other.track != turn.track else { continue }
                let otherDuration = other.endSec - other.startSec
                let otherWordCount = other.text.split(whereSeparator: \.isWhitespace).count
                guard otherDuration >= 1.5 || otherWordCount >= 3 else { continue }

                var bestIndex: Int?
                var bestDistance = Double.infinity
                for wordIndex in 1..<words.count {
                    let prev = words[wordIndex - 1]
                    let next = words[wordIndex]
                    let isSentenceEnd = ProvisionalTranscript.endsSentence(prev.text)
                    let isPause = next.startSec - prev.endSec >= 0.8 - 1e-6
                    guard isSentenceEnd || isPause else { continue }
                    guard next.startSec >= other.startSec else { continue }
                    guard prev.endSec <= other.endSec + 0.5 else { continue }

                    let distance = abs(prev.endSec - other.startSec)
                    if distance < bestDistance {
                        bestDistance = distance
                        bestIndex = wordIndex
                    }
                }
                if let bestIndex { splitIndices.insert(bestIndex) }
            }

            guard !splitIndices.isEmpty else {
                result.append((turn, false))
                continue
            }

            let boundaries = [0] + splitIndices.sorted() + [words.count]
            for partIndex in 0..<(boundaries.count - 1) {
                let sliceWords = Array(words[boundaries[partIndex]..<boundaries[partIndex + 1]])
                guard !sliceWords.isEmpty else { continue }
                let partID: String
                if partIndex == 0 {
                    partID = turn.turnID
                } else {
                    var suffix = partIndex
                    var candidate = "\(turn.turnID)#\(suffix)"
                    while !usedIDs.insert(candidate).inserted {
                        suffix += 1
                        candidate = "\(turn.turnID)#\(suffix)"
                    }
                    partID = candidate
                }
                result.append((turn.slice(words: sliceWords, id: partID), partIndex > 0))
            }
        }

        return result.sorted {
            if $0.turn.startSec != $1.turn.startSec { return $0.turn.startSec < $1.turn.startSec }
            if $0.isResumed != $1.isResumed { return !$0.isResumed }
            return $0.turn.endSec < $1.turn.endSec
        }.map(\.turn)
    }

    private static func repeatedStemLength(before previous: String, next: String) -> Int? {
        guard previous.last == "-", next.first?.isLowercase == true, next.first?.isLetter == true else { return nil }
        let beforeHyphen = previous.dropLast()
        let reversedStem = beforeHyphen.reversed().prefix(while: \.isLetter)
        guard !reversedStem.isEmpty, beforeHyphen.dropLast(reversedStem.count).last != "-" else { return nil }
        let stem = String(reversedStem.reversed())
        let nextWord = next.prefix { $0.isLetter || $0 == "-" }
        guard nextWord.count > stem.count, nextWord.hasPrefix(stem), !nextWord.contains("-") else { return nil }
        return stem.count + 1
    }
}
