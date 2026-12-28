import Foundation

enum TranscriptTextFormatter {
    static func normalize(_ text: String) -> String {
        guard text.contains("—") else { return text }
        return text.replacingOccurrences(of: #"([\p{L}\p{M}\p{Nd}\p{Pe}\p{Pf}%"'])—(?=\s)"#,
                                         with: "$1 —", options: .regularExpression)
            .replacingOccurrences(of: #"(\s)—(?=\p{L})"#, with: "$1— ", options: .regularExpression)
    }
}

/// Strips consecutive (`>= 3` units) non-lexical nasal-hum decoding loops (e.g. `"mm hmm mm hmm mm hmm..."`,
/// `"uh huh uh huh uh huh..."`) emitted by local transducer ASR models on quiet breaths/hums, while preserving
/// normal 1–2x acknowledgments (`"Mm-hmm."`, `"Uh-huh, mm-hmm."`), numeric measurements (`"5 mm"`), and all lexical speech.
public enum FillerLoopFilter {
    private static let minLoopUnits = 3
    private static let trimChars = CharacterSet.punctuationCharacters.union(.symbols)
    private static let singleUnits: Set<String> = [
        "mm-hmm", "mmhmm", "mhm", "uh-huh", "uhhuh", "hmm", "hm", "mm", "mmm", "uh", "uhh",
        "mm hmm", "mm hm", "uh huh",
    ]

    // Disjoint first (`mm`, `uh`) and second (`hmm`, `hm`, `huh`) token sets guarantee conflict-free matching.
    private static func isBigram(_ first: String, _ second: String) -> Bool {
        (first == "mm" && (second == "hmm" || second == "hm"))
            || (first == "uh" && second == "huh")
    }

    private static func normalize<S: StringProtocol>(_ raw: S) -> String {
        let trimmed = raw.trimmingCharacters(in: trimChars).lowercased()
        guard trimmed.contains(where: \.isWhitespace) else { return trimmed }
        var collapsed = ""
        collapsed.reserveCapacity(trimmed.count)
        var inSpace = false
        for ch in trimmed {
            if ch.isWhitespace {
                if !inSpace && !collapsed.isEmpty {
                    collapsed.append(" ")
                    inSpace = true
                }
            } else {
                collapsed.append(ch)
                inSpace = false
            }
        }
        return collapsed
    }

    private static func isNumericToken(_ normalized: String) -> Bool {
        guard let last = normalized.last else { return false }
        return last.isASCII && last.isNumber
    }

    public static func filterWords(_ words: [TranscriptWord]) -> [TranscriptWord] {
        let count = words.count
        guard count >= minLoopUnits else { return words }
        var kept: [TranscriptWord]?
        var i = 0
        var cachedIndex = -1
        var cachedNorm = ""
        var prevNumeric = false

        func normAt(_ idx: Int) -> String {
            if idx == cachedIndex { return cachedNorm }
            let val = normalize(words[idx].text)
            cachedIndex = idx
            cachedNorm = val
            return val
        }

        while i < count {
            let runStart = i
            var units = 0
            var runPrevNumeric = prevNumeric
            while i < count {
                let first = normAt(i)
                if runPrevNumeric && (first == "mm" || first == "mm hmm" || first == "mm hm") {
                    break
                }
                if i + 1 < count, (first == "mm" || first == "uh"), isBigram(first, normAt(i + 1)) {
                    units += 1
                    i += 2
                    runPrevNumeric = false
                } else if singleUnits.contains(first) {
                    units += 1
                    i += 1
                    runPrevNumeric = false
                } else {
                    break
                }
            }
            if units >= minLoopUnits {
                if kept == nil {
                    var buf: [TranscriptWord] = []
                    buf.reserveCapacity(count - (i - runStart))
                    buf.append(contentsOf: words[0..<runStart])
                    kept = buf
                }
                prevNumeric = false
            } else {
                let end = (i == runStart) ? (runStart + 1) : i
                if kept != nil {
                    kept!.append(contentsOf: words[runStart..<end])
                }
                prevNumeric = isNumericToken(normAt(end - 1))
                i = end
            }
        }
        return kept ?? words
    }

    public static func filterText(_ text: String) -> String {
        let endIdx = text.endIndex

        func nextTokenRange(from start: String.Index) -> Range<String.Index>? {
            var s = start
            while s < endIdx && text[s].isWhitespace { s = text.index(after: s) }
            guard s < endIdx else { return nil }
            var e = s
            while e < endIdx && !text[e].isWhitespace { e = text.index(after: e) }
            return s..<e
        }

        var cursor = text.startIndex
        var output: String?
        var prevNumeric = false

        while let firstRange = nextTokenRange(from: cursor) {
            let runStart = firstRange.lowerBound
            var scanCursor = firstRange.lowerBound
            var runEnd = firstRange.lowerBound
            var units = 0
            var runPrevNumeric = prevNumeric
            var lastConsumedNorm = ""

            while let r1 = nextTokenRange(from: scanCursor) {
                let t1 = normalize(text[r1])
                if t1 == "mm" && runPrevNumeric {
                    break
                }
                if (t1 == "mm" || t1 == "uh"),
                   let r2 = nextTokenRange(from: r1.upperBound),
                   isBigram(t1, normalize(text[r2])) {
                    units += 1
                    runEnd = r2.upperBound
                    scanCursor = r2.upperBound
                    runPrevNumeric = false
                    lastConsumedNorm = ""
                } else if singleUnits.contains(t1) {
                    units += 1
                    runEnd = r1.upperBound
                    scanCursor = r1.upperBound
                    runPrevNumeric = false
                    lastConsumedNorm = t1
                } else {
                    if units == 0 { lastConsumedNorm = t1 }
                    break
                }
            }

            if units >= minLoopUnits {
                if output == nil {
                    var buf = String(text[text.startIndex..<runStart])
                    while buf.last?.isWhitespace == true { buf.removeLast() }
                    output = buf
                }
                cursor = runEnd
                prevNumeric = false
            } else {
                let stepEnd = (units == 0) ? firstRange.upperBound : runEnd
                if output != nil {
                    var tokCursor = runStart
                    while tokCursor < stepEnd, let r = nextTokenRange(from: tokCursor), r.upperBound <= stepEnd {
                        if !output!.isEmpty { output!.append(" ") }
                        output!.append(contentsOf: text[r])
                        tokCursor = r.upperBound
                    }
                }
                prevNumeric = (units == 0) && isNumericToken(lastConsumedNorm)
                cursor = stepEnd
            }
        }
        return output ?? text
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
        let filtered = MicBleedFilter.filter(turns)
        let ordered = splitOversizedTurns(splitOverlappingTurns(filtered.sorted {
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

/// Suppresses simultaneous speakerphone bleed where remote audio from the `system` track
/// leaks into the `mic` track and gets transcribed twice. Operates strictly at display/export
/// time so raw `live.jsonl` turns remain lossless.
enum MicBleedFilter {
    private struct TimedToken {
        let startSec: Double
        let endSec: Double
        let token: String
    }

    private struct SystemTurnTokens {
        let startSec: Double
        let endSec: Double
        let tokens: [String]
    }

    private static let timeToleranceSec: Double = 1.2
    private static let searchLookbackSec: Double = 2.5

    static func filter(_ turns: [TranscriptTurn]) -> [TranscriptTurn] {
        var hasMic = false
        var hasSystem = false
        var hasUntimedMic = false
        var totalTimedSystemWords = 0
        for turn in turns {
            switch turn.track {
            case .mic:
                hasMic = true
                if turn.words?.isEmpty != false { hasUntimedMic = true }
            case .system:
                hasSystem = true
                if let words = turn.words { totalTimedSystemWords += words.count }
            case .mixed:
                break
            }
        }
        guard hasMic && hasSystem else { return turns }

        var systemWords: [TimedToken] = []
        systemWords.reserveCapacity(totalTimedSystemWords)
        var systemTurnTokens: [SystemTurnTokens] = []

        for turn in turns where turn.track == .system {
            if let words = turn.words, !words.isEmpty {
                for word in words {
                    let token = normalizeToken(word.text)
                    if !token.isEmpty {
                        systemWords.append(TimedToken(startSec: word.startSec, endSec: word.endSec, token: token))
                    }
                }
            }
        }

        let needUntimedFallback = hasUntimedMic || systemWords.isEmpty
        if needUntimedFallback {
            for turn in turns where turn.track == .system {
                let tokens = tokenize(turn.text)
                if !tokens.isEmpty {
                    systemTurnTokens.append(SystemTurnTokens(startSec: turn.startSec, endSec: turn.endSec, tokens: tokens))
                }
            }
            guard !systemTurnTokens.isEmpty else { return turns }
            systemTurnTokens.sort {
                if $0.startSec != $1.startSec { return $0.startSec < $1.startSec }
                return $0.endSec < $1.endSec
            }
        } else if systemWords.isEmpty {
            return turns
        }

        systemWords.sort { $0.startSec < $1.startSec }

        var usedIDs = Set<String>()
        usedIDs.reserveCapacity(turns.count)
        for turn in turns { usedIDs.insert(turn.turnID) }

        var result: [TranscriptTurn] = []
        result.reserveCapacity(turns.count)

        // Advance chronological cursor for untimed turns when input is already sorted (the common case).
        var sysTurnCursor = 0
        var lastUntimedMicStart = -Double.infinity

        for turn in turns {
            guard turn.track == .mic else {
                result.append(turn)
                continue
            }
            if let words = turn.words, !words.isEmpty, !systemWords.isEmpty {
                result.append(contentsOf: filterTimedMicTurn(turn, words: words, systemWords: systemWords, usedIDs: &usedIDs))
            } else if needUntimedFallback {
                if turn.startSec < lastUntimedMicStart {
                    sysTurnCursor = 0
                }
                lastUntimedMicStart = turn.startSec
                if !isUntimedEcho(turn, systemTurnTokens: systemTurnTokens, cursor: &sysTurnCursor) {
                    result.append(turn)
                }
            } else {
                result.append(turn)
            }
        }
        return result
    }

    private static func filterTimedMicTurn(
        _ turn: TranscriptTurn,
        words: [TranscriptWord],
        systemWords: [TimedToken],
        usedIDs: inout Set<String>
    ) -> [TranscriptTurn] {
        let count = words.count
        guard count >= 3 else { return [turn] }

        let turnLo = lowerBound(in: systemWords, targetStart: turn.startSec - searchLookbackSec)
        guard turnLo < systemWords.count, systemWords[turnLo].startSec <= turn.endSec + timeToleranceSec else {
            return [turn]
        }

        let normalized = words.map { normalizeToken($0.text) }
        var matchedSysIndex = [Int?](repeating: nil, count: count)
        var anyMatched = false

        for index in 0..<count {
            let token = normalized[index]
            guard !token.isEmpty else { continue }
            let word = words[index]
            let lo = lowerBound(in: systemWords, targetStart: word.startSec - searchLookbackSec, from: turnLo)
            var cursor = lo
            while cursor < systemWords.count {
                let candidate = systemWords[cursor]
                if candidate.startSec > word.endSec + timeToleranceSec { break }
                if candidate.endSec >= word.startSec - timeToleranceSec,
                   tokensMatch(token, candidate.token) {
                    matchedSysIndex[index] = cursor
                    anyMatched = true
                    break
                }
                cursor += 1
            }
        }

        guard anyMatched else { return [turn] }

        // Group nearby matched tokens (across gaps of up to 2 unmatched words) to identify an echo context,
        // without marking embedded owner interjections as echo.
        var inEchoContext = matchedSysIndex.map { $0 != nil }
        if count >= 3 {
            for i in 1..<(count - 1) where !inEchoContext[i] && matchedSysIndex[i - 1] != nil && matchedSysIndex[i + 1] != nil {
                inEchoContext[i] = true
            }
        }
        if count >= 4 {
            for i in 1..<(count - 2)
                where !inEchoContext[i] && !inEchoContext[i + 1]
                && matchedSysIndex[i - 1] != nil && matchedSysIndex[i + 2] != nil {
                inEchoContext[i] = true
                inEchoContext[i + 1] = true
            }
        }

        var isEcho = [Bool](repeating: false, count: count)
        var echoCount = 0
        var runStart = 0
        while runStart < count {
            guard inEchoContext[runStart] else {
                runStart += 1
                continue
            }
            var runEnd = runStart
            while runEnd < count && inEchoContext[runEnd] { runEnd += 1 }
            var matchedCount = 0
            var matchedChars = 0
            var distinct = Set<String>()
            for k in runStart..<runEnd where matchedSysIndex[k] != nil {
                matchedCount += 1
                let tok = normalized[k]
                matchedChars += tok.count
                distinct.insert(tok)
            }
            let qualifies = distinct.count >= 3 && (matchedCount >= 4 || (matchedCount >= 3 && matchedChars >= 14))
            if qualifies {
                for k in runStart..<runEnd where matchedSysIndex[k] != nil {
                    isEcho[k] = true
                    echoCount += 1
                }
            }
            runStart = runEnd
        }

        guard echoCount > 0 else { return [turn] }

        var slices: [[TranscriptWord]] = []
        var keptStart: Int?
        for i in 0..<count {
            if !isEcho[i] {
                if keptStart == nil { keptStart = i }
            } else if let start = keptStart {
                if (start..<i).contains(where: { !normalized[$0].isEmpty }) {
                    slices.append(Array(words[start..<i]))
                }
                keptStart = nil
            }
        }
        if let start = keptStart, (start..<count).contains(where: { !normalized[$0].isEmpty }) {
            slices.append(Array(words[start..<count]))
        }
        guard !slices.isEmpty else { return [] }

        return slices.enumerated().map { sliceIndex, sliceWords in
            let id: String
            if sliceIndex == 0 {
                id = turn.turnID
            } else {
                var suffix = sliceIndex
                var candidate = "\(turn.turnID)#b\(suffix)"
                while !usedIDs.insert(candidate).inserted {
                    suffix += 1
                    candidate = "\(turn.turnID)#b\(suffix)"
                }
                id = candidate
            }
            return turn.slice(words: sliceWords, id: id)
        }
    }

    private static func isUntimedEcho(
        _ turn: TranscriptTurn,
        systemTurnTokens: [SystemTurnTokens],
        cursor: inout Int
    ) -> Bool {
        let micTokens = tokenize(turn.text)
        guard micTokens.count >= 4 else { return false }

        let windowStart = turn.startSec - timeToleranceSec
        let windowEnd = turn.endSec + timeToleranceSec
        while cursor < systemTurnTokens.count && systemTurnTokens[cursor].endSec < windowStart {
            cursor += 1
        }

        // Count overlapping system tokens first so longer genuine mic turns short-circuit immediately.
        var totalOverlapTokens = 0
        var scan = cursor
        while scan < systemTurnTokens.count && systemTurnTokens[scan].startSec <= windowEnd {
            if systemTurnTokens[scan].endSec >= windowStart {
                totalOverlapTokens += systemTurnTokens[scan].tokens.count
            }
            scan += 1
        }
        guard totalOverlapTokens >= micTokens.count else { return false }

        // Ordered 1-to-1 subsequence match across overlapping system turns (no token reuse, linear time).
        var micIndex = 0
        var distinct = Set<String>()
        var idx = cursor
        while idx < scan && micIndex < micTokens.count {
            let sys = systemTurnTokens[idx]
            if sys.endSec >= windowStart {
                for sysToken in sys.tokens {
                    if tokensMatch(micTokens[micIndex], sysToken) {
                        distinct.insert(micTokens[micIndex])
                        micIndex += 1
                        if micIndex == micTokens.count { break }
                    }
                }
            }
            idx += 1
        }
        return micIndex == micTokens.count && distinct.count >= 3
    }

    private static func lowerBound(in words: [TimedToken], targetStart: Double, from start: Int = 0) -> Int {
        var lo = start
        var hi = words.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if words[mid].startSec < targetStart {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let token = normalizeToken(String(raw))
            return token.isEmpty ? nil : token
        }
    }

    private static func normalizeToken(_ word: String) -> String {
        var result = ""
        result.reserveCapacity(word.count)
        for char in word.lowercased() {
            if char == "ё" {
                result.append("е")
            } else if char.isLetter || char.isNumber {
                result.append(char)
            }
        }
        return result
    }

    private static func tokensMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs
    }
}
