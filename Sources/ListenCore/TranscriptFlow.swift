import Foundation

public enum ProvisionalTranscript {
    public struct Word: Sendable {
        let text: String
        let startSec: Double
        let endSec: Double

        public init(text: String, startSec: Double, endSec: Double) {
            self.text = text
            self.startSec = startSec
            self.endSec = endSec
        }
    }

    static func speaker(for track: AudioTrack) -> String {
        switch track {
        case .mic: "Me"
        case .system: "Remote"
        case .mixed: "Unknown"
        }
    }

    public static func turns(words: [Word], text: String, track: AudioTrack, duration: Double) -> [TranscriptTurn] {
        let speaker = speaker(for: track)
        func turn(_ text: String, from start: Double, to end: Double) -> TranscriptTurn {
            TranscriptTurn(startSec: min(duration, start), endSec: min(duration, end), track: track,
                           speaker: speaker, speakerSource: .trackDefault, text: text)
        }
        guard let first = words.first else { return [turn(text, from: 0, to: duration)] }

        var turns: [TranscriptTurn] = []
        var start = first.startSec
        var end = start
        var line: [String] = []
        var sentenceEnded = false
        for word in words {
            if !line.isEmpty && (word.startSec - end > 1.5 || sentenceEnded) {
                turns.append(turn(line.joined(separator: " "), from: start, to: end))
                start = word.startSec
                line.removeAll(keepingCapacity: true)
            }
            line.append(word.text)
            end = word.endSec
            sentenceEnded = end - start >= 8 && Self.endsSentence(word.text)
        }
        turns.append(turn(line.joined(separator: " "), from: start, to: end))
        return turns
    }

    private static func endsSentence(_ word: String) -> Bool {
        let last = word.reversed().first { !"\"'”’»)]}".contains($0) }
        return last.map { ".!?…。！？".contains($0) } ?? false
    }
}

public struct TranscriptParagraph: Identifiable, Sendable {
    public let id: String
    public let speaker: String
    public let speakerGroup: String
    public private(set) var text: String
    private var endSec: Double

    private init(turn: TranscriptTurn, text: String) {
        id = turn.turnID
        speaker = turn.speaker
        speakerGroup = turn.speakerGroup
        self.text = text
        endSec = turn.endSec
    }

    public static func coalescing(_ turns: [TranscriptTurn]) -> [Self] {
        var paragraphs: [Self] = []
        for turn in turns.sorted(by: { $0.startSec < $1.startSec }) {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = paragraphs.indices.last,
               paragraphs[last].speaker == turn.speaker,
               paragraphs[last].speakerGroup == turn.speakerGroup,
               turn.startSec - paragraphs[last].endSec <= 10 {
                paragraphs[last].text += " " + text
                paragraphs[last].endSec = max(paragraphs[last].endSec, turn.endSec)
            } else {
                paragraphs.append(Self(turn: turn, text: text))
            }
        }
        return paragraphs
    }
}
