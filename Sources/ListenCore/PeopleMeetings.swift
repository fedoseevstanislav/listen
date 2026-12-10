import Foundation

public enum PeopleMeetings {
    public enum SampleProvenance: Sendable {
        case meeting(MeetingManifest)
        case previousMeeting
        case savedSample
    }

    public static func meetingsForPerson(profile: SpeakerProfile?, isSelf: Bool, samples: [VoiceEmbeddingSample],
                                         meetings: [MeetingManifest]) -> [MeetingManifest] {
        let names = participantNameKeys(profile: profile, isSelf: isSelf)
        let sourceIDs = Set(samples.compactMap(\.sourceMeetingID))
        return meetings.filter { meeting in
            sourceIDs.contains(meeting.meetingID.description)
                || meeting.participants.contains { names.contains(VoiceprintStore.nameKey($0)) }
        }.sorted { first, second in
            if first.startedAt != second.startedAt { return first.startedAt > second.startedAt }
            return first.meetingID.description < second.meetingID.description
        }
    }

    public static func participantNameKeys(profile: SpeakerProfile?, isSelf: Bool) -> Set<String> {
        var names: Set<String> = []
        if let profile { names.insert(VoiceprintStore.nameKey(profile.displayName)) }
        if isSelf || profile?.isSelf == true { names.insert("me") }
        return names
    }

    public static func sortedOtherPeople(profiles: [SpeakerProfile], samplesByProfileID: [String: [VoiceEmbeddingSample]],
                                         meetings: [MeetingManifest]) -> [SpeakerProfile] {
        profiles.filter { !$0.isSelf }.map { profile in
            let latest = meetingsForPerson(profile: profile, isSelf: false, samples: samplesByProfileID[profile.id] ?? [],
                                           meetings: meetings).first?.startedAt
            return (profile: profile, latest: latest)
        }.sorted { first, second in
            switch (first.latest, second.latest) {
            case let (firstDate?, secondDate?) where firstDate != secondDate: return firstDate > secondDate
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let order = first.profile.displayName.caseInsensitiveCompare(second.profile.displayName)
                return order == .orderedSame ? first.profile.id < second.profile.id : order == .orderedAscending
            }
        }.map { $0.profile }
    }

    public static func sampleProvenance(sample: VoiceEmbeddingSample,
                                        meetingsByID: [String: MeetingManifest]) -> SampleProvenance {
        guard let id = sample.sourceMeetingID else { return .savedSample }
        guard let meeting = meetingsByID[id] else { return .previousMeeting }
        return .meeting(meeting)
    }
}
