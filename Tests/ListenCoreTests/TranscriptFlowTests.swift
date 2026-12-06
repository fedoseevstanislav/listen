import Testing
@testable import ListenCore

@Suite
struct TranscriptFlowTests {
    @Test(arguments: [AudioTrack.mic, .system])
    func labelsTimedAndUntimedLiveTurns(track: AudioTrack) {
        let label = track == .mic ? "Me" : "Remote"
        let timed = ProvisionalTranscript.turns(words: [.init(text: "Hello", startSec: 0.25, endSec: 1)],
                                                text: "Hello", track: track, duration: 1)
        let untimed = ProvisionalTranscript.turns(words: [], text: "Hello", track: track, duration: 1)
        #expect(timed.map(\.speaker) == [label])
        #expect(untimed.map(\.speaker) == [label])
        #expect(timed.first?.speakerSource == .trackDefault)
        #expect(untimed.first?.endSec == 1)
    }

    @Test
    func splitsOnLongPausesAndLateSentenceEndings() {
        let words: [ProvisionalTranscript.Word] = [
            .init(text: "First.", startSec: 0, endSec: 1),
            .init(text: "Keep", startSec: 2.5, endSec: 3.5),
            .init(text: "this", startSec: 4.5, endSec: 5.5),
            .init(text: "together.\"", startSec: 6.5, endSec: 8),
            .init(text: "Next", startSec: 8.25, endSec: 9.5),
            .init(text: "phrase", startSec: 9.7, endSec: 10.5),
            .init(text: "After the pause", startSec: 12.1, endSec: 13.5),
        ]
        let turns = ProvisionalTranscript.turns(words: words, text: "", track: .mic, duration: 13)
        #expect(turns.map(\.text) == ["First. Keep this together.\"", "Next phrase", "After the pause"])
        #expect(turns.map(\.startSec) == [0, 8.25, 12.1])
        #expect(turns.map(\.endSec) == [8, 10.5, 13])
    }

    @Test
    func continuousSpeechHasNoTimeLimit() {
        let words = (0..<20).map { index in
            ProvisionalTranscript.Word(text: "word", startSec: Double(index) / 2, endSec: Double(index + 1) / 2)
        }
        let turns = ProvisionalTranscript.turns(words: words, text: "", track: .system, duration: 10)
        #expect(turns.count == 1)
        #expect(turns.first?.endSec == 10)
    }

    @Test
    func coalescesOnlyConsecutiveTurnsWithMatchingSpeakerGroupAndAtMostTenSecondsGap() {
        func turn(_ id: String, _ start: Double, _ end: Double, _ speaker: String, _ group: String,
                  _ text: String) -> TranscriptTurn {
            TranscriptTurn(turnID: id, startSec: start, endSec: end, track: .mic, speaker: speaker,
                           speakerSource: .diarizer, text: text, speakerCluster: group)
        }
        let turns = [
            turn("b", 12, 13, "Me", "first", " Continued. "),
            turn("a", 0, 2, "Me", "first", "Starts here."),
            turn("c", 13, 14, "Me", "second", "Other group."),
            turn("d", 14, 15, "Remote", "second", "Other speaker."),
            turn("e", 15, 16, "Me", "second", "Resumes."),
            turn("f", 26.01, 27, "Me", "second", "Long pause."),
        ]
        let paragraphs = TranscriptParagraph.coalescing(turns)
        #expect(paragraphs.map(\.id) == ["a", "c", "d", "e", "f"])
        #expect(paragraphs.map(\.speakerGroup) == ["first", "second", "second", "second", "second"])
        #expect(paragraphs.map(\.text) == ["Starts here. Continued.", "Other group.", "Other speaker.", "Resumes.", "Long pause."])
        #expect(turns.count == 6)
        #expect(turns[0].text == " Continued. ")
    }
}
