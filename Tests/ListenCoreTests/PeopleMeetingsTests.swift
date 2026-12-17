import Foundation
import Testing
@testable import ListenCore

@Suite
struct PeopleMeetingsTests {
    @Test
    func joinsParticipantsAndSampleSourcesAfterRenameAndKeepsPrivateMeetings() {
        let old = meeting(at: 1, participants: ["Previous Name"], isPrivate: true)
        let named = meeting(at: 3, participants: ["  RENAMED SPEAKER\n"])
        let both = meeting(at: 2, participants: ["Renamed Speaker"])
        let unrelated = meeting(at: 4, participants: ["Another Speaker"])
        let missing = meeting(at: 5, participants: ["Previous Name"])
        let person = profile("guest", name: "Renamed Speaker")
        let samples = [sample("old", from: old), sample("both", from: both), sample("saved")]

        let linked = PeopleMeetings.meetingsForPerson(profile: person, isSelf: false, samples: samples,
            meetings: [old, unrelated, missing, both, named])

        #expect(linked.map(\.meetingID) == [named.meetingID, both.meetingID, old.meetingID])
        #expect(linked.last?.privacyMode == true)
    }

    @Test
    func breaksMeetingDateTiesByMeetingID() {
        let first = meeting(at: 10, participants: ["Guest"])
        let second = meeting(at: 10, participants: ["Guest"])
        let ids = [first.meetingID, second.meetingID].sorted { $0.description < $1.description }
        let unordered = first.meetingID == ids[0] ? [second, first] : [first, second]

        let linked = PeopleMeetings.meetingsForPerson(profile: profile("guest", name: "Guest"), isSelf: false,
                                                      samples: [], meetings: unordered)
        #expect(linked.map(\.meetingID) == ids)
    }

    @Test
    func matchesMeWithoutEnrollmentAndFindsSelfByNameOrSampleAfterEnrollment() {
        let me = meeting(at: 1, participants: [" ME "])
        let renamed = meeting(at: 2, participants: [" narrator\n"])
        let source = meeting(at: 3, participants: ["Different label"])
        let meetings = [me, source, renamed]
        let enrolled = profile("self", name: "Narrator", isSelf: true)

        #expect(PeopleMeetings.meetingsForPerson(profile: nil, isSelf: true, samples: [], meetings: meetings)
            .map(\.meetingID) == [me.meetingID])
        #expect(PeopleMeetings.meetingsForPerson(profile: enrolled, isSelf: true,
            samples: [sample("self-sample", from: source)], meetings: meetings).map(\.meetingID)
            == [source.meetingID, renamed.meetingID, me.meetingID])
    }

    @Test
    func ordersOtherPeopleByMostRecentMeetingThenByCaseInsensitiveName() {
        let mostRecent = meeting(at: 3, participants: ["Someone else"])
        let shared = meeting(at: 2, participants: ["alpha", "Beta"])
        let selfOnly = meeting(at: 4, participants: ["Me"])
        let selfProfile = profile("self", name: "Me", isSelf: true)
        let alpha = profile("alpha", name: "alpha")
        let beta = profile("beta", name: "Beta")
        let latest = profile("latest", name: "Last Alphabetically")
        let absentA = profile("absent-a", name: "absent first")
        let absentZ = profile("absent-z", name: "Zeta")

        let sorted = PeopleMeetings.sortedOtherPeople(profiles: [absentZ, selfProfile, beta, absentA, alpha, latest],
            samplesByProfileID: [latest.id: [sample("linked", from: mostRecent)]],
            meetings: [shared, mostRecent, selfOnly])

        #expect(sorted == [latest, alpha, beta, absentA, absentZ])
    }

    @Test
    func describesPresentMissingAndStandaloneSampleSources() {
        let privateMeeting = meeting(at: 1, participants: [], isPrivate: true)
        let elsewhere = meeting(at: 2, participants: [])
        let lookup = [privateMeeting.meetingID.description: privateMeeting]

        switch PeopleMeetings.sampleProvenance(sample: sample("present", from: privateMeeting), meetingsByID: lookup) {
        case .meeting(let manifest):
            #expect(manifest.meetingID == privateMeeting.meetingID)
            #expect(manifest.privacyMode)
        default: Issue.record("Expected the linked private meeting")
        }
        guard case .previousMeeting = PeopleMeetings.sampleProvenance(sample: sample("missing", from: elsewhere),
                                                                      meetingsByID: lookup) else {
            Issue.record("Expected an unresolved previous meeting")
            return
        }
        guard case .savedSample = PeopleMeetings.sampleProvenance(sample: sample("saved"), meetingsByID: lookup) else {
            Issue.record("Expected a saved sample without a meeting source")
            return
        }
    }

    private func profile(_ id: String, name: String, isSelf: Bool = false) -> SpeakerProfile {
        SpeakerProfile(id: id, displayName: name, isSelf: isSelf, sampleCount: 0)
    }

    private func meeting(at timestamp: TimeInterval, participants: [String], isPrivate: Bool = false) -> MeetingManifest {
        MeetingManifest(id: MeetingID(), title: "Meeting", startedAt: Date(timeIntervalSince1970: timestamp),
                        privacyMode: isPrivate, captureMode: .offlineRoom, sttEngine: "local", participants: participants)
    }

    private func sample(_ id: String, from meeting: MeetingManifest? = nil) -> VoiceEmbeddingSample {
        VoiceEmbeddingSample(id: id, durationSec: 4, createdAt: Date(timeIntervalSince1970: 0),
                             sourceMeetingID: meeting?.meetingID.description)
    }
}
