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
    func normalizesOneSidedEmDashSpacing() {
        let input = #"проекты— это, проекты —это, 42— next, 10%— это, (тест)— да, «quote»— next, “quote”— next, "quote"— next"#
        let expected = #"проекты — это, проекты — это, 42 — next, 10% — это, (тест) — да, «quote» — next, “quote” — next, "quote" — next"#
        let unchanged = "space — space, two—sided, word -- word, well-known, 3 —4"
        #expect(TranscriptTextFormatter.normalize(input) == expected)
        #expect(TranscriptTextFormatter.normalize(unchanged) == unchanged)
        #expect(TranscriptTextFormatter.normalize(expected) == expected)
    }

    @Test
    func normalizesTurnsBeforePersistingAndRendering() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: "fixture")
        let turn = TranscriptTurn(startSec: 1, endSec: 2, track: .mic, speaker: "Me", speakerSource: .trackDefault,
                                  text: "One— two", words: [.init(text: "One—", startSec: 1, endSec: 1.5)])
        let saved = try await store.replaceLiveTurns([turn], on: .mic, in: meeting.meetingID).turns
        #expect(saved.map(\.text) == ["One — two"])
        #expect(saved.first?.words == turn.words)
        _ = try await store.finalizeMeeting(meeting.meetingID)
        let export = paths.meetingDirectory(id: meeting.meetingID, privacyMode: false)
        let markdown = try String(contentsOf: export.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown.contains("Me: One — two"))
    }

    @Test
    func coalescingRepairsRepeatedPartialWordsAndEmDashSeams() {
        let cases = [
            ("Вот дом, кот-", "который мы строим.", "Вот дом, который мы строим."),
            ("Find the trans-", "transcript— here.", "Find the transcript — here."),
            ("A well-", "known example", "A well- known example"),
            ("A state-of-", "office notice", "A state-of- office notice"),
            ("A note--", "noteworthy", "A note-- noteworthy"),
            ("About trans-", "trans-Atlantic travel", "About trans- trans-Atlantic travel"),
            ("Try the go-", "go step", "Try the go- go step"),
            ("A trans-", "Transcript", "A trans- Transcript"),
            ("The first—", "the second.", "The first — the second."),
            ("The first", "—the second.", "The first — the second."),
        ]
        for (first, next, expected) in cases {
            let turns = [
                TranscriptTurn(startSec: 0, endSec: 1, track: .mic, speaker: "Me",
                               speakerSource: .trackDefault, text: first),
                TranscriptTurn(startSec: 1, endSec: 2, track: .mic, speaker: "Me",
                               speakerSource: .trackDefault, text: next),
            ]
            #expect(TranscriptParagraph.coalescing(turns).map(\.text) == [expected])
        }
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

    @Test
    func splitsLongTurnAtSentenceBoundaryAroundSubstantiveCrossSpeakerQuestion() {
        let remote = TranscriptTurn(
            turnID: "remote-1",
            startSec: 10,
            endSec: 25,
            track: .system,
            speaker: "Remote",
            speakerSource: .diarizer,
            text: "It is a great change. No, not selling.",
            speakerCluster: "S1",
            words: [
                .init(startSec: 10.0, endSec: 11.0, text: "It"),
                .init(startSec: 11.1, endSec: 12.0, text: "is"),
                .init(startSec: 12.1, endSec: 13.0, text: "a"),
                .init(startSec: 13.1, endSec: 14.0, text: "great"),
                .init(startSec: 14.1, endSec: 15.0, text: "change."),
                .init(startSec: 21.0, endSec: 22.0, text: "No,"),
                .init(startSec: 22.1, endSec: 23.0, text: "not"),
                .init(startSec: 23.1, endSec: 25.0, text: "selling."),
            ]
        )
        let question = TranscriptTurn(
            turnID: "mic-1",
            startSec: 15.5,
            endSec: 20.5,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Wait, what do you mean by selling?"
        )

        let paragraphs = TranscriptParagraph.coalescing([remote, question])
        #expect(paragraphs.map(\.id) == ["remote-1", "mic-1", "remote-1#1"])
        #expect(paragraphs.map(\.speaker) == ["Remote", "Me", "Remote"])
        #expect(paragraphs.map(\.speakerGroup) == ["S1", "mic:Me", "S1"])
        #expect(paragraphs.map(\.text) == [
            "It is a great change.",
            "Wait, what do you mean by selling?",
            "No, not selling.",
        ])
        #expect(paragraphs[0].endSec == 15.0)
        #expect(paragraphs[2].startSec == 21.0)
    }

    @Test
    func doesNotSplitTurnAroundShortBackchannelOverlap() {
        let remote = TranscriptTurn(
            turnID: "remote-1",
            startSec: 10,
            endSec: 20,
            track: .system,
            speaker: "Remote",
            speakerSource: .diarizer,
            text: "First point. Second point.",
            words: [
                .init(startSec: 10.0, endSec: 12.0, text: "First"),
                .init(startSec: 12.1, endSec: 14.0, text: "point."),
                .init(startSec: 15.0, endSec: 17.0, text: "Second"),
                .init(startSec: 17.1, endSec: 20.0, text: "point."),
            ]
        )
        let backchannel = TranscriptTurn(
            turnID: "mic-1",
            startSec: 14.2,
            endSec: 14.8,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Uh-huh."
        )

        let paragraphs = TranscriptParagraph.coalescing([remote, backchannel])
        #expect(paragraphs.map(\.id) == ["remote-1", "mic-1"])
        #expect(paragraphs[0].text == "First point. Second point.")
    }

    @Test
    func splitsTurnAcrossMultipleSubstantiveInterjectionsWithUniqueIDs() {
        let speaker = TranscriptTurn(
            turnID: "long-1",
            startSec: 0,
            endSec: 30,
            track: .system,
            speaker: "Remote",
            speakerSource: .diarizer,
            text: "Part one. Part two. Part three.",
            words: [
                .init(startSec: 0.0, endSec: 2.0, text: "Part"),
                .init(startSec: 2.1, endSec: 4.0, text: "one."),
                .init(startSec: 10.0, endSec: 12.0, text: "Part"),
                .init(startSec: 12.1, endSec: 14.0, text: "two."),
                .init(startSec: 22.0, endSec: 26.0, text: "Part"),
                .init(startSec: 26.1, endSec: 30.0, text: "three."),
            ]
        )
        let q1 = TranscriptTurn(turnID: "q1", startSec: 5.0, endSec: 9.0, track: .mic, speaker: "Me",
                                speakerSource: .trackDefault, text: "First question here?")
        let q2 = TranscriptTurn(turnID: "q2", startSec: 15.0, endSec: 21.0, track: .mic, speaker: "Me",
                                speakerSource: .trackDefault, text: "Second question here?")

        let paragraphs = TranscriptParagraph.coalescing([speaker, q1, q2])
        #expect(paragraphs.map(\.id) == ["long-1", "q1", "long-1#1", "q2", "long-1#2"])
        #expect(paragraphs.map(\.text) == [
            "Part one.",
            "First question here?",
            "Part two.",
            "Second question here?",
            "Part three.",
        ])
    }

    @Test
    func breaksLongSingleSpeakerMonologuesIntoReadableParagraphs() {
        // Duration cap (60s) with sentence punctuation breaks cleanly into a new paragraph.
        let timedTurns = [
            TranscriptTurn(turnID: "t1", startSec: 0, endSec: 25, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: "First part of the monologue."),
            TranscriptTurn(turnID: "t2", startSec: 30, endSec: 55, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: "Second part still under sixty seconds."),
            TranscriptTurn(turnID: "t3", startSec: 61, endSec: 70, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: "Third part starts a fresh paragraph."),
        ]
        let timedParagraphs = TranscriptParagraph.coalescing(timedTurns)
        #expect(timedParagraphs.count == 2)
        #expect(timedParagraphs[0].id == "t1")
        #expect(timedParagraphs[1].id == "t3")

        // Hard character cap (1200 chars) splits before appending would exceed 1200 chars.
        let unpunctuated = String(repeating: "word ", count: 239).trimmingCharacters(in: .whitespaces)
        let capTurns = [
            TranscriptTurn(turnID: "c1", startSec: 0, endSec: 5, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: unpunctuated),
            TranscriptTurn(turnID: "c2", startSec: 6, endSec: 10, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: "continues well past the cap"),
        ]
        let capParagraphs = TranscriptParagraph.coalescing(capTurns)
        #expect(capParagraphs.count == 2)
        #expect(capParagraphs[0].text.count <= 1_200)
        #expect(capParagraphs[1].id == "c2")

        // Repeated-stem seam is repaired cleanly when splitting at the 1200-char hard cap.
        let stemPrefix = String(repeating: "word ", count: 238) + "trans-"
        let stemTurns = [
            TranscriptTurn(turnID: "s1", startSec: 0, endSec: 5, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: stemPrefix),
            TranscriptTurn(turnID: "s2", startSec: 6, endSec: 10, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: "transcript continues."),
        ]
        let stemParagraphs = TranscriptParagraph.coalescing(stemTurns)
        #expect(stemParagraphs.count == 2)
        #expect(stemParagraphs[0].text.count <= 1_200)
        #expect(!stemParagraphs[0].text.hasSuffix("trans-"))
        #expect(stemParagraphs[1].text == "transcript continues.")

        // Single oversized turn (> 1200 chars, e.g., long WAV import) also splits into <= 1200-char paragraphs.
        let oversizedWords: [TranscriptWord] = (0..<320).map { index in
            let start = Double(index) * 0.25
            let end = Double(index + 1) * 0.25
            let word = index % 20 == 19 ? "sentence." : "spoken"
            return TranscriptWord(text: word, startSec: start, endSec: end)
        }
        let oversizedTurn = TranscriptTurn(
            turnID: "big-1", startSec: 0, endSec: 80, track: .mic, speaker: "Me",
            speakerSource: .trackDefault,
            text: oversizedWords.map(\.text).joined(separator: " "),
            words: oversizedWords
        )
        let splitBig = TranscriptParagraph.coalescing([oversizedTurn])
        #expect(splitBig.count >= 2)
        #expect(splitBig.allSatisfy { $0.text.count <= 1_200 })
        #expect(Set(splitBig.map(\.id)).count == splitBig.count)

        let untimedBig = TranscriptTurn(
            turnID: "big-2", startSec: 0, endSec: 80, track: .mic, speaker: "Me",
            speakerSource: .trackDefault,
            text: String(repeating: "word ", count: 238) + "end— again more words past boundary"
        )
        let splitUntimed = TranscriptParagraph.coalescing([untimedBig])
        #expect(splitUntimed.count >= 2)
        #expect(splitUntimed.allSatisfy { $0.text.count <= 1_200 })

        // Single slow timed turn (>= 60s, < 600 chars) still splits at sentence boundary past 60s.
        let slowWords: [TranscriptWord] = [
            TranscriptWord(text: "Opening", startSec: 0, endSec: 30),
            TranscriptWord(text: "sentence.", startSec: 30, endSec: 60),
            TranscriptWord(text: "Next", startSec: 62, endSec: 68),
            TranscriptWord(text: "paragraph.", startSec: 68, endSec: 75),
        ]
        let slowTurn = TranscriptTurn(
            turnID: "slow-1", startSec: 0, endSec: 75, track: .mic, speaker: "Me",
            speakerSource: .trackDefault,
            text: "Opening sentence. Next paragraph.",
            words: slowWords
        )
        let splitSlow = TranscriptParagraph.coalescing([slowTurn])
        #expect(splitSlow.count == 2)
        #expect(splitSlow.map(\.text) == ["Opening sentence.", "Next paragraph."])

        // Single turn of 600–1200 chars lasting < 60s splits at sentence boundary once >= 600 chars.
        let mediumSentence = String(repeating: "word ", count: 120) + "done. Trailing sentence."
        let mediumTurn = TranscriptTurn(
            turnID: "med-1", startSec: 0, endSec: 25, track: .mic, speaker: "Me",
            speakerSource: .trackDefault, text: mediumSentence
        )
        let splitMedium = TranscriptParagraph.coalescing([mediumTurn])
        #expect(splitMedium.count == 2)
        #expect(splitMedium[1].text == "Trailing sentence.")
    }
}
