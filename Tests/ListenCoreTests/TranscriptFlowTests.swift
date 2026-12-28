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

    @Test
    func suppressesSpeakerphoneMicBleedWhilePreservingRealSpeech() {
        func timedWords(_ text: String, start: Double, step: Double = 0.4) -> [TranscriptWord] {
            text.split(separator: " ").enumerated().map { idx, token in
                TranscriptWord(
                    startSec: start + Double(idx) * step,
                    endSec: start + Double(idx + 1) * step,
                    text: String(token)
                )
            }
        }

        // 1. Pure speakerphone echo on mic track is completely suppressed.
        let sysText = "Let us review the quarterly architecture roadmap right now."
        let sysTurn = TranscriptTurn(
            turnID: "sys-1", startSec: 10.0, endSec: 13.6, track: .system,
            speaker: "Alex", speakerSource: .voiceprint, text: sysText,
            words: timedWords(sysText, start: 10.0)
        )
        let echoMicTurn = TranscriptTurn(
            turnID: "mic-echo", startSec: 10.1, endSec: 13.7, track: .mic,
            speaker: "Me", speakerSource: .trackDefault, text: sysText,
            words: timedWords(sysText, start: 10.1)
        )

        // 2. Mixed mic turn keeps owner speech and strips only the trailing echoed remote speech.
        let sysText2 = "Here is the updated portable demo for enterprise teams."
        let sysTurn2 = TranscriptTurn(
            turnID: "sys-2", startSec: 22.0, endSec: 25.6, track: .system,
            speaker: "Alex", speakerSource: .voiceprint, text: sysText2,
            words: timedWords(sysText2, start: 22.0)
        )
        let mixedOwner = timedWords("Whoa, that looks awesome.", start: 20.0)
        let mixedEcho = timedWords(sysText2, start: 22.1)
        let mixedMicTurn = TranscriptTurn(
            turnID: "mic-mixed", startSec: 20.0, endSec: 25.7, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: (mixedOwner + mixedEcho).map(\.text).joined(separator: " "),
            words: mixedOwner + mixedEcho
        )

        // 3. Simultaneous short backchannel / repeated greeting is preserved (not >= 3 distinct words).
        let sysGreet = TranscriptTurn(
            turnID: "sys-greet", startSec: 30.0, endSec: 31.2, track: .system,
            speaker: "Alex", speakerSource: .voiceprint, text: "Hello, hello, hello.",
            words: timedWords("Hello, hello, hello.", start: 30.0)
        )
        let micGreet = TranscriptTurn(
            turnID: "mic-greet", startSec: 30.1, endSec: 31.3, track: .mic,
            speaker: "Me", speakerSource: .trackDefault, text: "Hello, hello, hello.",
            words: timedWords("Hello, hello, hello.", start: 30.1)
        )

        // 4. Repeating the same sentence well after the remote turn (> 10s gap so it stays its own paragraph).
        let delayedMicTurn = TranscriptTurn(
            turnID: "mic-delayed", startSec: 45.0, endSec: 48.6, track: .mic,
            speaker: "Me", speakerSource: .trackDefault, text: sysText,
            words: timedWords(sysText, start: 45.0)
        )

        let paragraphs = TranscriptParagraph.coalescing([
            sysTurn, echoMicTurn, sysTurn2, mixedMicTurn, sysGreet, micGreet, delayedMicTurn,
        ])

        #expect(!paragraphs.contains { $0.id == "mic-echo" })
        let mixedResult = paragraphs.first { $0.id == "mic-mixed" }
        #expect(mixedResult?.text == "Whoa, that looks awesome.")
        #expect(paragraphs.contains { $0.id == "mic-greet" && $0.text == "Hello, hello, hello." })
        #expect(paragraphs.contains { $0.id == "mic-delayed" && $0.text == sysText })

        // 5. Untimed fallback suppresses overlapping full-turn echo too.
        let untimedSys = TranscriptTurn(
            turnID: "sys-u", startSec: 60.0, endSec: 64.0, track: .system,
            speaker: "Alex", speakerSource: .voiceprint,
            text: "Sending the updated proposal document right after this call."
        )
        let untimedMic = TranscriptTurn(
            turnID: "mic-u", startSec: 60.2, endSec: 64.2, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: "Sending the updated proposal document right after this call."
        )
        let untimedParagraphs = TranscriptParagraph.coalescing([untimedSys, untimedMic])
        #expect(untimedParagraphs.map(\.id) == ["sys-u"])

        // 6. Short owner disagreement (2 words) adjacent to a long speakerphone echo (8+ words) is preserved.
        let longRemoteText = "We should definitely ship the unreviewed draft directly to production tonight."
        let longSys = TranscriptTurn(
            turnID: "sys-long", startSec: 80.0, endSec: 84.4, track: .system,
            speaker: "Alex", speakerSource: .voiceprint, text: longRemoteText,
            words: timedWords(longRemoteText, start: 80.0)
        )
        let shortDisagreeWords = timedWords("I disagree.", start: 78.5)
        let longEchoWords = timedWords(longRemoteText, start: 80.1)
        let shortDisagreeMic = TranscriptTurn(
            turnID: "mic-disagree", startSec: 78.5, endSec: 84.5, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: (shortDisagreeWords + longEchoWords).map(\.text).joined(separator: " "),
            words: shortDisagreeWords + longEchoWords
        )
        let disagreeParagraphs = TranscriptParagraph.coalescing([longSys, shortDisagreeMic])
        #expect(disagreeParagraphs.first { $0.id == "mic-disagree" }?.text == "I disagree.")

        // 7. Mixed untimed turn containing meaningful owner content (~75% overlap) is preserved conservatively.
        let untimedMixedMic = TranscriptTurn(
            turnID: "mic-u-mixed", startSec: 60.2, endSec: 64.2, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: "Wait, hold on, sending the updated proposal document right after this call."
        )
        let untimedMixedParagraphs = TranscriptParagraph.coalescing([untimedSys, untimedMixedMic])
        #expect(untimedMixedParagraphs.contains { $0.id == "mic-u-mixed" })

        // 8. Embedded 1-word and 2-word owner interjections inside a speakerphone echo span are preserved.
        let embedSysWords = timedWords("We should ship this release today.", start: 100.0)
        let embedSys = TranscriptTurn(
            turnID: "sys-embed", startSec: 100.0, endSec: 102.4, track: .system,
            speaker: "Alex", speakerSource: .voiceprint,
            text: "We should ship this release today.", words: embedSysWords
        )
        let twoWordEmbedWords: [TranscriptWord] = [
            TranscriptWord(startSec: 100.1, endSec: 100.4, text: "We"),
            TranscriptWord(startSec: 100.4, endSec: 100.8, text: "should"),
            TranscriptWord(startSec: 100.8, endSec: 101.1, text: "ship"),
            TranscriptWord(startSec: 101.1, endSec: 101.2, text: "I"),
            TranscriptWord(startSec: 101.2, endSec: 101.4, text: "disagree"),
            TranscriptWord(startSec: 101.4, endSec: 101.7, text: "this"),
            TranscriptWord(startSec: 101.7, endSec: 102.1, text: "release"),
            TranscriptWord(startSec: 102.1, endSec: 102.5, text: "today."),
        ]
        let twoWordEmbedMic = TranscriptTurn(
            turnID: "mic-embed-2", startSec: 100.1, endSec: 102.5, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: twoWordEmbedWords.map(\.text).joined(separator: " "), words: twoWordEmbedWords
        )
        let twoWordResult = TranscriptParagraph.coalescing([embedSys, twoWordEmbedMic])
        #expect(twoWordResult.first { $0.id == "mic-embed-2" }?.text == "I disagree")

        let oneWordEmbedWords: [TranscriptWord] = [
            TranscriptWord(startSec: 100.1, endSec: 100.4, text: "We"),
            TranscriptWord(startSec: 100.4, endSec: 100.8, text: "should"),
            TranscriptWord(startSec: 100.8, endSec: 101.1, text: "ship"),
            TranscriptWord(startSec: 101.1, endSec: 101.3, text: "No"),
            TranscriptWord(startSec: 101.3, endSec: 101.7, text: "this"),
            TranscriptWord(startSec: 101.7, endSec: 102.1, text: "release"),
            TranscriptWord(startSec: 102.1, endSec: 102.5, text: "today."),
        ]
        let oneWordEmbedMic = TranscriptTurn(
            turnID: "mic-embed-1", startSec: 100.1, endSec: 102.5, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: oneWordEmbedWords.map(\.text).joined(separator: " "), words: oneWordEmbedWords
        )
        let oneWordResult = TranscriptParagraph.coalescing([embedSys, oneWordEmbedMic])
        #expect(oneWordResult.first { $0.id == "mic-embed-1" }?.text == "No")

        // 9. Owner disagreement replacing a single word in a timed echo span is preserved.
        let replacedWordMicWords: [TranscriptWord] = [
            TranscriptWord(startSec: 100.1, endSec: 100.4, text: "We"),
            TranscriptWord(startSec: 100.4, endSec: 100.8, text: "should"),
            TranscriptWord(startSec: 100.8, endSec: 101.1, text: "ship"),
            TranscriptWord(startSec: 101.1, endSec: 101.6, text: "No"),
            TranscriptWord(startSec: 101.6, endSec: 102.0, text: "release"),
            TranscriptWord(startSec: 102.0, endSec: 102.4, text: "today."),
        ]
        let replacedWordMic = TranscriptTurn(
            turnID: "mic-replace-1", startSec: 100.1, endSec: 102.4, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: replacedWordMicWords.map(\.text).joined(separator: " "), words: replacedWordMicWords
        )
        let replacedResult = TranscriptParagraph.coalescing([embedSys, replacedWordMic])
        #expect(replacedResult.first { $0.id == "mic-replace-1" }?.text == "No")

        // 10. Untimed turn with even one unmatched owner word (85%+ overlap) is preserved.
        let untimedEmbedSys = TranscriptTurn(
            turnID: "sys-u-embed", startSec: 120.0, endSec: 123.0, track: .system,
            speaker: "Alex", speakerSource: .voiceprint,
            text: "We should ship this release today."
        )
        let untimedEmbedMic = TranscriptTurn(
            turnID: "mic-u-embed", startSec: 120.1, endSec: 123.1, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: "We should ship No this release today."
        )
        let untimedEmbedResult = TranscriptParagraph.coalescing([untimedEmbedSys, untimedEmbedMic])
        #expect(untimedEmbedResult.contains { $0.id == "mic-u-embed" })

        // 11. Negation contractions ("shouldn't" vs "should") are never fuzzy-matched in timed or untimed paths.
        let timedNegationWords = timedWords("We shouldn't ship this release today.", start: 100.1)
        let timedNegationMic = TranscriptTurn(
            turnID: "mic-neg-timed", startSec: 100.1, endSec: 102.5, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: "We shouldn't ship this release today.", words: timedNegationWords
        )
        let timedNegationResult = TranscriptParagraph.coalescing([embedSys, timedNegationMic])
        #expect(timedNegationResult.first { $0.id == "mic-neg-timed" }?.text == "shouldn't")

        let untimedNegationMic = TranscriptTurn(
            turnID: "mic-neg-untimed", startSec: 120.1, endSec: 123.1, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: "We shouldn't ship this release today."
        )
        let untimedNegationResult = TranscriptParagraph.coalescing([untimedEmbedSys, untimedNegationMic])
        #expect(untimedNegationResult.first { $0.id == "mic-neg-untimed" }?.text == "We shouldn't ship this release today.")

        // 12. Reordered untimed tokens and genuine >=35-word blocks reusing a small vocabulary are preserved.
        let shortSys = TranscriptTurn(
            turnID: "sys-u-short", startSec: 150.0, endSec: 154.0, track: .system,
            speaker: "Alex", speakerSource: .voiceprint,
            text: "We should ship today."
        )
        let reorderedMic = TranscriptTurn(
            turnID: "mic-u-reordered", startSec: 150.1, endSec: 154.1, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: "Today ship should we."
        )
        let reorderedResult = TranscriptParagraph.coalescing([shortSys, reorderedMic])
        #expect(reorderedResult.contains { $0.id == "mic-u-reordered" })

        let repeatedLongText = Array(repeating: "Today we should ship", count: 9).joined(separator: " ") + "."
        let repeatedLongMic = TranscriptTurn(
            turnID: "mic-u-long", startSec: 150.1, endSec: 154.1, track: .mic,
            speaker: "Me", speakerSource: .trackDefault,
            text: repeatedLongText
        )
        let repeatedLongResult = TranscriptParagraph.coalescing([shortSys, repeatedLongMic])
        #expect(repeatedLongResult.first { $0.id == "mic-u-long" }?.text == repeatedLongText)
    }

    @Test
    func fillerLoopFilterStripsThreePlusHumLoopsWhilePreservingShortAcknowledgmentsAndSpeech() {
        // 1. Short 1x and 2x acknowledgments are preserved verbatim (both worded and wordless).
        let shortTwo = [
            TranscriptWord(startSec: 0.0, endSec: 0.3, text: "Mm"),
            TranscriptWord(startSec: 0.3, endSec: 0.6, text: "hmm."),
            TranscriptWord(startSec: 0.8, endSec: 1.1, text: "Uh-huh."),
        ]
        #expect(FillerLoopFilter.filterWords(shortTwo) == shortTwo)
        #expect(FillerLoopFilter.filterText("Mm hmm. Uh-huh.") == "Mm hmm. Uh-huh.")

        // 2. Real lexical Russian and English repetition ("Да, да, да, согласен") is untouched.
        let russianYes = "Да, да, да, да, согласен."
        #expect(FillerLoopFilter.filterText(russianYes) == russianYes)

        // 3. Trailing >= 3x "mm hmm" hallucination loop is stripped while preserving real speech and timings.
        let trailingLoop = [
            TranscriptWord(startSec: 1.0, endSec: 1.4, text: "Нет"),
            TranscriptWord(startSec: 1.4, endSec: 1.9, text: "смысла."),
            TranscriptWord(startSec: 2.5, endSec: 2.8, text: "mm"),
            TranscriptWord(startSec: 2.8, endSec: 3.1, text: "hmm"),
            TranscriptWord(startSec: 3.2, endSec: 3.5, text: "mm"),
            TranscriptWord(startSec: 3.5, endSec: 3.8, text: "hmm"),
            TranscriptWord(startSec: 3.9, endSec: 4.2, text: "mm"),
            TranscriptWord(startSec: 4.2, endSec: 4.5, text: "hmm"),
        ]
        let cleanedTrailing = FillerLoopFilter.filterWords(trailingLoop)
        #expect(cleanedTrailing.map(\.text) == ["Нет", "смысла."])
        #expect(cleanedTrailing.last?.endSec == 1.9)

        // 4. Pure mixed "uh huh" + "mm hmm" loop drops to empty.
        let pureLoop = [
            TranscriptWord(startSec: 0.0, endSec: 0.2, text: "uh"),
            TranscriptWord(startSec: 0.2, endSec: 0.4, text: "huh"),
            TranscriptWord(startSec: 0.5, endSec: 0.7, text: "uh"),
            TranscriptWord(startSec: 0.7, endSec: 0.9, text: "huh"),
            TranscriptWord(startSec: 1.0, endSec: 1.2, text: "mm-hmm"),
        ]
        #expect(FillerLoopFilter.filterWords(pureLoop).isEmpty)
        #expect(FillerLoopFilter.filterText("uh huh uh huh mm hmm mm hmm").isEmpty)

        // 5. Mid-utterance loop between two real clauses removes only the loop.
        let midText = "First point. Mm-hmm. Mm-hmm. Mm-hmm. Mm-hmm. Second point."
        #expect(FillerLoopFilter.filterText(midText) == "First point. Second point.")

        // 6. Multi-word single TranscriptWord tokens ("mm hmm") count as 1 unit each.
        let compoundLoop = [
            TranscriptWord(startSec: 0.0, endSec: 0.4, text: "mm hmm"),
            TranscriptWord(startSec: 0.5, endSec: 0.9, text: "mm hmm"),
            TranscriptWord(startSec: 1.0, endSec: 1.4, text: "mm hmm"),
            TranscriptWord(startSec: 2.0, endSec: 2.5, text: "Продолжаем."),
        ]
        #expect(FillerLoopFilter.filterWords(compoundLoop).map(\.text) == ["Продолжаем."])

        // 7. Overlapping prefix tokens ("uh uh huh mm-hmm", "mm mm hmm mm-hmm") resolve cleanly as 3 units.
        let overlapWords = [
            TranscriptWord(startSec: 0.0, endSec: 0.2, text: "uh"),
            TranscriptWord(startSec: 0.2, endSec: 0.4, text: "uh"),
            TranscriptWord(startSec: 0.4, endSec: 0.6, text: "huh"),
            TranscriptWord(startSec: 0.7, endSec: 0.9, text: "mm-hmm"),
            TranscriptWord(startSec: 1.2, endSec: 1.6, text: "Done."),
        ]
        #expect(FillerLoopFilter.filterWords(overlapWords).map(\.text) == ["Done."])
        #expect(FillerLoopFilter.filterText("uh uh huh mm-hmm Done.") == "Done.")
        let mmOverlapWords = [
            TranscriptWord(startSec: 0.0, endSec: 0.2, text: "mm"),
            TranscriptWord(startSec: 0.2, endSec: 0.4, text: "mm"),
            TranscriptWord(startSec: 0.4, endSec: 0.6, text: "hmm"),
            TranscriptWord(startSec: 0.7, endSec: 0.9, text: "mm-hmm"),
            TranscriptWord(startSec: 1.2, endSec: 1.6, text: "Next."),
        ]
        #expect(FillerLoopFilter.filterWords(mmOverlapWords).map(\.text) == ["Next."])
        #expect(FillerLoopFilter.filterText("mm mm hmm mm-hmm Next.") == "Next.")

        // 8. Measurement units ("5 mm.") following numbers are never misclassified as nasal hums.
        let measureWords = [
            TranscriptWord(startSec: 0.0, endSec: 0.3, text: "Set"),
            TranscriptWord(startSec: 0.3, endSec: 0.5, text: "it"),
            TranscriptWord(startSec: 0.5, endSec: 0.7, text: "to"),
            TranscriptWord(startSec: 0.7, endSec: 1.0, text: "5"),
            TranscriptWord(startSec: 1.0, endSec: 1.3, text: "mm."),
            TranscriptWord(startSec: 1.5, endSec: 1.7, text: "Uh,"),
            TranscriptWord(startSec: 1.8, endSec: 2.0, text: "uh,"),
            TranscriptWord(startSec: 2.1, endSec: 2.5, text: "continue."),
        ]
        #expect(FillerLoopFilter.filterWords(measureWords) == measureWords)
        #expect(FillerLoopFilter.filterText("Set it to 5 mm. Uh, uh, continue.") == "Set it to 5 mm. Uh, uh, continue.")
        #expect(FillerLoopFilter.filterText("Set it to 5 mm. Hmm, hmm, hmm. Next.") == "Set it to 5 mm. Next.")
        let measureLoopWords = [
            TranscriptWord(startSec: 0.0, endSec: 0.3, text: "Set"),
            TranscriptWord(startSec: 0.3, endSec: 0.5, text: "it"),
            TranscriptWord(startSec: 0.5, endSec: 0.7, text: "to"),
            TranscriptWord(startSec: 0.7, endSec: 1.0, text: "5"),
            TranscriptWord(startSec: 1.0, endSec: 1.3, text: "mm."),
            TranscriptWord(startSec: 1.5, endSec: 1.7, text: "Hmm,"),
            TranscriptWord(startSec: 1.8, endSec: 2.0, text: "hmm,"),
            TranscriptWord(startSec: 2.1, endSec: 2.3, text: "hmm."),
            TranscriptWord(startSec: 2.5, endSec: 2.9, text: "Next."),
        ]
        #expect(FillerLoopFilter.filterWords(measureLoopWords).map(\.text) == ["Set", "it", "to", "5", "mm.", "Next."])
        let compoundMeasureKeep = [
            TranscriptWord(startSec: 0.0, endSec: 0.3, text: "5"),
            TranscriptWord(startSec: 0.3, endSec: 0.7, text: "mm hmm"),
            TranscriptWord(startSec: 0.8, endSec: 1.0, text: "hmm"),
            TranscriptWord(startSec: 1.1, endSec: 1.3, text: "hmm"),
            TranscriptWord(startSec: 1.5, endSec: 1.9, text: "Next."),
        ]
        #expect(FillerLoopFilter.filterWords(compoundMeasureKeep) == compoundMeasureKeep)
        let compoundMeasureStrip = compoundMeasureKeep.dropLast() + [
            TranscriptWord(startSec: 1.4, endSec: 1.6, text: "hmm"),
            TranscriptWord(startSec: 1.7, endSec: 2.0, text: "Next."),
        ]
        #expect(FillerLoopFilter.filterWords(Array(compoundMeasureStrip)).map(\.text) == ["5", "mm hmm", "Next."])
    }
}
