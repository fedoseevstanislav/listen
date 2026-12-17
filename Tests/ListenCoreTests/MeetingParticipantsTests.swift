import Testing
@testable import ListenCore

@Suite
struct MeetingParticipantsTests {
    @Test
    func combinesParticipantsInSpeakingOrderAndKeepsFirstDisplayName() {
        let paragraphs = TranscriptParagraph.coalescing([
            turn(" speaker B ", start: 1, end: 7),
            turn("Me", start: 7, end: 8),
            turn("SPEAKER B", start: 8, end: 13),
            turn("Speaker A", start: 13, end: 18),
            turn(" speaker C ", start: 18, end: 23),
            turn("Speaker D", start: 23, end: 21),
            turn("Unknown", start: 24, end: 28),
            turn("  ", start: 28, end: 29),
        ])

        let participants = MeetingParticipants.summarize(
            paragraphs: paragraphs,
            manifestParticipants: ["ME", "Speaker B", " Observer Z ", "", "UNKNOWN"],
            calendarAttendees: ["observer z", "Observer A", "speaker A", "  "]
        )

        #expect(participants.map(\.name) == ["Me", "speaker B", "Speaker A", "speaker C", "Speaker D",
                                             "Observer A", "Observer Z"])
        #expect(participants.map(\.turnCount) == [1, 2, 1, 1, 1, 0, 0])
        #expect(participants.map(\.speakingDurationSec) == [1, 11, 5, 5, 0, 0, 0])
        #expect(participants.map(\.spoke) == [true, true, true, true, true, false, false])
        #expect(participants.filter(\.isSelf).map(\.id) == ["me"])
        #expect(participants.first { $0.name == "speaker B" }?.id == "speaker b")
    }

    @Test
    func keepsUnknownOnlyWhenNoOtherParticipantExists() throws {
        let paragraphs = TranscriptParagraph.coalescing([turn(" Unknown ", start: 1, end: 4)])
        let participants = MeetingParticipants.summarize(
            paragraphs: paragraphs, manifestParticipants: ["UNKNOWN"], calendarAttendees: [" "]
        )
        let unknown = try #require(participants.first)
        #expect(participants.count == 1)
        #expect(unknown.name == "Unknown")
        #expect(unknown.turnCount == 1)
        #expect(unknown.speakingDurationSec == 3)
        #expect(MeetingParticipants.summarize(paragraphs: paragraphs, manifestParticipants: [],
                                             calendarAttendees: ["Observer"]).map(\.name) == ["Observer"])
    }

    @Test
    func listsAttendeesWithoutTranscriptAndPlacesMeFirst() {
        let participants = MeetingParticipants.summarize(
            paragraphs: [], manifestParticipants: ["Observer A"], calendarAttendees: [" me ", "Observer B"]
        )
        #expect(participants.map(\.name) == ["me", "Observer A", "Observer B"])
        #expect(participants.allSatisfy { !$0.spoke })
        #expect(MeetingParticipants.summarize(paragraphs: [], manifestParticipants: [" "],
                                             calendarAttendees: [""]).isEmpty)
    }

    private func turn(_ speaker: String, start: Double, end: Double) -> TranscriptTurn {
        TranscriptTurn(startSec: start, endSec: end, track: .system, speaker: speaker,
                       speakerSource: .trackDefault, text: "Transcript segment")
    }
}
