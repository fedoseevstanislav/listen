import Foundation
import Testing
@testable import ListenCore

@Suite("TranscriptSpeakerFilter")
struct TranscriptSpeakerFilterTests {
    private func makeParagraph(
        id: String,
        speaker: String,
        track: AudioTrack = .system,
        start: Double,
        end: Double,
        text: String = "Sample utterance"
    ) -> TranscriptParagraph {
        let turn = TranscriptTurn(
            turnID: id,
            startSec: start,
            endSec: end,
            track: track,
            speaker: speaker,
            speakerSource: .trackDefault,
            text: text
        )
        return TranscriptParagraph.coalescing([turn])[0]
    }

    @Test func ordersSpeakersMeFirstThenDurationAndKeepsUnknownWhenSpoken() {
        let paragraphs = [
            makeParagraph(id: "p1", speaker: "Speaker A", start: 0, end: 4),
            makeParagraph(id: "p2", speaker: "Me", track: .mic, start: 5, end: 7),
            makeParagraph(id: "p3", speaker: "Guest One", start: 8, end: 28),
            makeParagraph(id: "p4", speaker: "Unknown", start: 29, end: 31),
            makeParagraph(id: "p5", speaker: "Speaker A", start: 32, end: 36),
        ]

        let speakers = TranscriptSpeakerFilter.speakers(in: paragraphs)
        #expect(speakers.map(\.name) == ["Me", "Guest One", "Speaker A", "Unknown"])
        #expect(speakers[0].isSelf == true)
        #expect(speakers[2].turnCount == 2)
        #expect(speakers[2].speakingDurationSec == 8)
    }

    @Test func highlightModeKeepsAllParagraphsAndMarksMatches() {
        let paragraphs = [
            makeParagraph(id: "p1", speaker: "Me", track: .mic, start: 0, end: 5),
            makeParagraph(id: "p2", speaker: "Speaker A", start: 6, end: 10),
            makeParagraph(id: "p3", speaker: "Guest One", start: 11, end: 15),
            makeParagraph(id: "p4", speaker: "speaker a", start: 16, end: 20),
        ]

        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: paragraphs,
            selectedSpeakerID: "  Speaker A ",
            mode: .highlight,
            focusedParagraphID: nil
        )

        #expect(selection.isActive)
        #expect(selection.activeSpeakerID == "speaker a")
        #expect(selection.displayedParagraphs.map(\.id) == ["p1", "p2", "p3", "p4"])
        #expect(selection.matchingParagraphIDs == ["p2", "p4"])
        #expect(selection.focusedParagraphID == "p2")
        #expect(selection.focusedMatchIndex == 0)
        #expect(!selection.isMatching(paragraphs[0]))
        #expect(selection.isMatching(paragraphs[1]))
        #expect(selection.isMatching(paragraphs[3]))
    }

    @Test func onlyModeFiltersDisplayedParagraphsToSelectedSpeaker() {
        let paragraphs = [
            makeParagraph(id: "p1", speaker: "Me", track: .mic, start: 0, end: 5),
            makeParagraph(id: "p2", speaker: "Speaker A", start: 6, end: 10),
            makeParagraph(id: "p3", speaker: "Guest One", start: 11, end: 15),
            makeParagraph(id: "p4", speaker: "Speaker A", start: 16, end: 20),
        ]

        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: paragraphs,
            selectedSpeakerID: "speaker a",
            mode: .only,
            focusedParagraphID: "p4"
        )

        #expect(selection.displayedParagraphs.map(\.id) == ["p2", "p4"])
        #expect(selection.focusedParagraphID == "p4")
        #expect(selection.focusedMatchIndex == 1)
    }

    @Test func clearsActiveSpeakerWhenRenamedOrDisappeared() {
        let paragraphs = [
            makeParagraph(id: "p1", speaker: "Me", track: .mic, start: 0, end: 5),
            makeParagraph(id: "p2", speaker: "Renamed Speaker", start: 6, end: 10),
        ]

        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: paragraphs,
            selectedSpeakerID: "speaker a",
            mode: .only,
            focusedParagraphID: "p2"
        )

        #expect(!selection.isActive)
        #expect(selection.activeSpeakerID == nil)
        #expect(selection.displayedParagraphs.map(\.id) == ["p1", "p2"])
        #expect(selection.matchingParagraphIDs.isEmpty)
        #expect(selection.focusedParagraphID == nil)
        #expect(selection.focusedMatchIndex == nil)
    }

    @Test func preservesFocusedParagraphAcrossLiveTranscriptAppends() {
        let initial = [
            makeParagraph(id: "p1", speaker: "Me", track: .mic, start: 0, end: 5),
            makeParagraph(id: "p2", speaker: "Speaker A", start: 6, end: 10),
            makeParagraph(id: "p3", speaker: "Speaker A", start: 12, end: 16),
        ]
        let appended = initial + [
            makeParagraph(id: "p4", speaker: "Me", track: .mic, start: 18, end: 21),
            makeParagraph(id: "p5", speaker: "Speaker A", start: 22, end: 26),
        ]

        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: appended,
            selectedSpeakerID: "speaker a",
            mode: .highlight,
            focusedParagraphID: "p3"
        )

        #expect(selection.matchCount == 3)
        #expect(selection.focusedParagraphID == "p3")
        #expect(selection.focusedMatchIndex == 1)
    }

    @Test func stepsMatchesWithWrapAround() {
        let ids = ["p2", "p4", "p7"]
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: ids, current: "p2", delta: 1) == "p4")
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: ids, current: "p7", delta: 1) == "p2")
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: ids, current: "p2", delta: -1) == "p7")
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: ids, current: nil, delta: 1) == "p2")
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: ids, current: nil, delta: -1) == "p7")
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: ["p2"], current: "p2", delta: 1) == "p2")
        #expect(TranscriptSpeakerFilter.steppedMatchID(in: [], current: nil, delta: 1) == nil)
    }
}
