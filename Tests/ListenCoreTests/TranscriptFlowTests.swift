import Foundation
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
        #expect(timed.first?.words == [.init(startSec: 0.25, endSec: 1, text: "Hello")])
        #expect(untimed.first?.words == nil)
        #expect(untimed.first?.endSec == 1)
    }

    @Test
    func readsLegacyJournalTurnWithoutWordTimings() throws {
        let json = """
        {"seq":2,"ts":"2026-12-01T00:00:00Z","type":"turn","turn_id":"legacy","is_final":true,
         "start_sec":0,"end_sec":1,"track":"mic","speaker":"Me","speaker_source":"track_default","text":"Hello"}
        """
        let event = try MeetingStore.decoder().decode(LiveEvent.self, from: Data(json.utf8))
        guard case .turn(let turn) = event.payload else {
            Issue.record("Expected a turn event")
            return
        }
        #expect(turn.words == nil)
        #expect(turn.text == "Hello")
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

    @Test
    func paragraphBoundsFollowOneTrackAndIncludeOverlappingTurns() {
        func turn(_ id: String, start: Double, end: Double, track: AudioTrack) -> TranscriptTurn {
            TranscriptTurn(turnID: id, startSec: start, endSec: end, track: track, speaker: "Speaker",
                           speakerSource: .diarizer, text: id, speakerCluster: "shared-group")
        }
        let paragraphs = TranscriptParagraph.coalescing([
            turn("tail", start: 4, end: 8, track: .system),
            turn("first", start: 1, end: 3.5, track: .mic),
            turn("next", start: 2, end: 3, track: .system),
            turn("overlap", start: 5, end: 6, track: .system),
        ])
        #expect(paragraphs.map(\.id) == ["first", "next"])
        #expect(paragraphs.map(\.track) == [.mic, .system])
        #expect(paragraphs.map(\.startSec) == [1, 2])
        #expect(paragraphs.map(\.endSec) == [3.5, 8])
        #expect(paragraphs.map(\.text) == ["first", "next tail overlap"])
    }
}
