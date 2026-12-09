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

    private static func endsSentence(_ word: String) -> Bool {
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

public struct TranscriptParagraph: Identifiable, Sendable {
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
        for turn in turns.sorted(by: { $0.startSec < $1.startSec }) {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = paragraphs.indices.last,
               paragraphs[last].speaker == turn.speaker,
               paragraphs[last].speakerGroup == turn.speakerGroup,
               paragraphs[last].track == turn.track,
               turn.startSec - paragraphs[last].endSec <= 10 {
                if let rewind = repeatedStemLength(before: paragraphs[last].text, next: text) {
                    paragraphs[last].text.removeLast(rewind)
                } else {
                    paragraphs[last].text += " "
                }
                paragraphs[last].text += text
                paragraphs[last].endSec = max(paragraphs[last].endSec, turn.endSec)
            } else {
                paragraphs.append(Self(turn: turn, text: text))
            }
        }
        for index in paragraphs.indices {
            paragraphs[index].text = TranscriptTextFormatter.normalize(paragraphs[index].text)
        }
        return paragraphs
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
