import Foundation
import Testing
@testable import ListenCore

@Suite("SpeakerPickerFilter")
struct SpeakerPickerFilterTests {
    private static func profile(_ id: String, _ name: String, isSelf: Bool = false) -> SpeakerProfile {
        SpeakerProfile(id: id, displayName: name, isSelf: isSelf, sampleCount: 1)
    }

    @Test("ranks prefix matches before substring matches and excludes self and current speaker")
    func filtersAndRanksPrefixBeforeSubstring() {
        let people = [
            Self.profile("me", "Me", isSelf: true),
            Self.profile("1", "Alex Morgan"),
            Self.profile("2", "Maria Petrova"),
            Self.profile("3", "Mikhail Sokolov"),
            Self.profile("4", "Elena Smirnova"),
            Self.profile("5", "Михаил Орлов"),
            Self.profile("6", "Анна Михайлова"),
        ]

        let all = SpeakerPickerFilter.filter(people: people, query: "", excludingSpeaker: "Maria Petrova")
        #expect(all.map(\.id) == ["1", "3", "4", "5", "6"])

        let latin = SpeakerPickerFilter.filter(people: people, query: "mi")
        #expect(latin.map(\.id) == ["3", "4"])

        let cyrillic = SpeakerPickerFilter.filter(people: people, query: "мих")
        #expect(cyrillic.map(\.id) == ["5", "6"])
    }

    @Test("offers self only when not already labeled as self and query matches")
    func shouldOfferSelfBehavior() {
        #expect(SpeakerPickerFilter.shouldOfferSelf(query: "", currentSpeaker: "Speaker 1", selfDisplayName: "Me"))
        #expect(!SpeakerPickerFilter.shouldOfferSelf(query: "", currentSpeaker: "Me", selfDisplayName: "Me"))
        #expect(!SpeakerPickerFilter.shouldOfferSelf(query: "", currentSpeaker: "Host", selfDisplayName: "Host"))
        #expect(SpeakerPickerFilter.shouldOfferSelf(query: "me", currentSpeaker: "Speaker 1", selfDisplayName: "Host"))
        #expect(SpeakerPickerFilter.shouldOfferSelf(query: "hos", currentSpeaker: "Speaker 1", selfDisplayName: "Host"))
        #expect(!SpeakerPickerFilter.shouldOfferSelf(query: "alex", currentSpeaker: "Speaker 1", selfDisplayName: "Host"))
    }

    @Test("allows quick-create only for non-empty names not matching existing profiles or Me")
    func quickCreateRules() {
        let people = [
            Self.profile("me", "Host", isSelf: true),
            Self.profile("1", "Alex Morgan"),
        ]
        #expect(!SpeakerPickerFilter.canQuickCreate(query: "   ", people: people))
        #expect(!SpeakerPickerFilter.canQuickCreate(query: "me", people: people))
        #expect(!SpeakerPickerFilter.canQuickCreate(query: "host", people: people))
        #expect(!SpeakerPickerFilter.canQuickCreate(query: "alex morgan", people: people))
        #expect(SpeakerPickerFilter.canQuickCreate(query: "Jordan Lee", people: people))
    }

    @Test("resolves already-labeled speakers directly to Me or matching People profile")
    func resolvedSampleTargetLookup() {
        let host = Self.profile("me", "Host", isSelf: true)
        let member = Self.profile("p1", "Participant One")
        let genericCollision = Self.profile("g1", "Speaker S1")
        let people = [host, member, genericCollision]

        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "Me", in: people) == .me(displayName: "Host"))
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "me", in: []) == .me(displayName: "Me"))
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "  host ", in: people) == .me(displayName: "Host"))
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "participant one", in: people) == .person(member))
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "Speaker S1", in: people) == nil)
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "Remote", in: [Self.profile("g2", "Remote")]) == nil)
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "Mic Speaker S2", in: [Self.profile("g3", "Mic Speaker S2")]) == nil)
        #expect(SpeakerPickerFilter.resolvedSampleTarget(for: "   ", in: people) == nil)
    }
}
