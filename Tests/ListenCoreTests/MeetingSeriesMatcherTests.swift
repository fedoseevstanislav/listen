import Foundation
import Testing
@testable import ListenCore

@Suite
struct MeetingSeriesMatcherTests {
    private func meeting(_ title: String, at seconds: TimeInterval, event: String? = nil,
                         people: [String] = [], privacy: Bool = false) -> MeetingManifest {
        MeetingManifest(id: MeetingID(), title: title, startedAt: Date(timeIntervalSince1970: seconds),
                        privacyMode: privacy, captureMode: .onlineSolo, sttEngine: "fixture",
                        participants: people, calendarEventID: event)
    }

    @Test
    func usesLatestOlderSeriesOccurrenceBeforeTitleFallback() {
        let current = meeting("Planning Sync", at: 300, event: "sync#300")
        let future = meeting("Planning", at: 400, event: "sync#400")
        let simultaneous = meeting("Planning Sync", at: 300, event: "sync#300")
        let older = meeting("Changed Title", at: 200, event: "sync#200")
        let oldest = meeting("Changed Title", at: 100, event: "sync#100")
        let fallback = meeting("Planning Sync", at: 250)
        #expect(MeetingSeriesMatcher.seriesPrefix(from: "sync#200") == "sync")
        #expect(MeetingSeriesMatcher.seriesPrefix(from: "sync#work") == "sync#work")
        #expect(MeetingSeriesMatcher.seriesPrefix(from: nil) == nil)
        #expect(MeetingSeriesMatcher.findPreviousMeeting(for: current,
            among: [current, simultaneous, oldest, fallback, older, future])?.meetingID == older.meetingID)
    }

    @Test
    func matchesNormalizedTitleOrSimilarTitleWithNamedAttendees() {
        let current = meeting("Planning Sync", at: 300, people: ["Alex", "Speaker A"])
        let normalized = meeting("PLANNING — Sync", at: 100)
        var similar = meeting("Weekly Planning Sync", at: 150, event: "sync#150", people: [" alex "])
        similar.participants = ["Speaker A"]
        let genericAttendee = meeting("Planning Sync Weekly", at: 250, people: ["Speaker A"])
        let unrelatedTitle = meeting("Design Review", at: 275, people: ["Alex"])
        #expect(MeetingSeriesMatcher.findPreviousMeeting(for: current, among: [normalized])?.meetingID == normalized.meetingID)
        #expect(MeetingSeriesMatcher.findPreviousMeeting(for: current,
            among: [normalized, similar, genericAttendee, unrelatedTitle])?.meetingID == similar.meetingID)
    }

    @Test(arguments: ["Meeting", "Quick Call", "Untitled", "Meeting · Dec 6, 10:00"])
    func rejectsGenericTitlesEvenWithAttendeeOverlap(title: String) {
        let current = meeting(title, at: 200, people: ["Alex"])
        let previous = meeting(title, at: 100, people: ["Alex"])
        #expect(MeetingSeriesMatcher.findPreviousMeeting(for: current, among: [previous]) == nil)
    }

    @Test
    func isolatesPrivateHistoryFromStandardMeetingsAndExtractsLocalNotes() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let privateMeeting = try await store.startMeeting(title: "Acme Sync", captureMode: .onlineSolo,
            sttEngine: "fixture", privacyMode: true, calendarEventID: "acme#200", at: Date(timeIntervalSince1970: 200))
        _ = try await store.finalizeMeeting(privateMeeting.meetingID, notes: "- [ ] Private action",
                                            at: Date(timeIntervalSince1970: 201))
        let standard = meeting("Acme Sync", at: 300, event: "acme#300")
        let unrelatedSeries = meeting("Acme Sync", at: 300, event: "other#300")
        let privateCurrent = meeting("Acme Sync", at: 300, event: "acme#300", privacy: true)
        let candidates = try await store.listMeetings()
        let journal = paths.meetingDirectory(id: privateMeeting.meetingID, privacyMode: true)
            .appendingPathComponent("live.jsonl")
        try FileManager.default.removeItem(at: journal)
        #expect(MeetingSeriesMatcher.findPreviousMeeting(for: standard, among: candidates) == nil)
        #expect(MeetingSeriesMatcher.findPreviousMeeting(for: unrelatedSeries, among: candidates) == nil)
        #expect(try await store.previousBrief(for: standard, among: candidates) == nil)
        let brief = try await store.previousBrief(for: privateCurrent, among: candidates)
        #expect(brief?.meetingID == privateMeeting.meetingID)
        #expect(brief?.openActionItems == ["Private action"])
        #expect(!FileManager.default.fileExists(atPath: journal.path))
    }

    @Test
    func extractsBoundedOpenItemsAndSummaryLines() throws {
        let manifest = meeting("Planning Sync", at: 100)
        let notes = """
        ## Summary

        Agreed on dates.
        - Confirmed scope
        * Reviewed constraints
        - [x] Complete
        - [ ] Update the plan
          * [ ] Confirm staffing
        - Other context
        - Extra summary
        - [ ] Action 3
        - [ ] Action 4
        - [ ] Action 5
        - [ ] Action 6
        - [ ] Action 7
        """
        let previous = MeetingDetails(manifest: manifest, notes: notes, turns: [], screenshotURLs: [],
                                      liveTranscriptSequence: 0)
        let brief = try #require(MeetingSeriesMatcher.extractBrief(from: previous))
        #expect(brief.openActionItems == ["Update the plan", "Confirm staffing", "Action 3", "Action 4", "Action 5", "Action 6"])
        #expect(brief.summaryBullets == ["Agreed on dates.", "Confirmed scope", "Reviewed constraints", "Other context"])
        let blank = MeetingDetails(manifest: manifest, notes: "\n  ", turns: [], screenshotURLs: [], liveTranscriptSequence: 0)
        #expect(MeetingSeriesMatcher.extractBrief(from: blank) == nil)
    }
}
