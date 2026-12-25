import Foundation
import Testing
@testable import ListenCore

@Suite
struct PersonalDictionaryTests {
    @Test
    func replacesWholeWordsInCyrillicAndLatin() {
        let dictionary = PersonalDictionary(replacements: [
            ReplacementRule(spoken: "акме", written: "Акме"),
            ReplacementRule(spoken: "sdk", written: "SDK"),
        ])
        let text = "АКМЕ, суперАкме Акме2; sdk, sdk2 supersdk. sdk\u{0301}"
        #expect(dictionary.applyingReplacements(to: text) == "Акме, суперАкме Акме2; SDK, sdk2 supersdk. sdk\u{0301}")
    }

    @Test
    func longestOverlappingPhraseWinsWithoutCascading() {
        let dictionary = PersonalDictionary(replacements: [
            ReplacementRule(spoken: "new york", written: "NY"),
            ReplacementRule(spoken: "york city hall", written: "City Hall"),
            ReplacementRule(spoken: "city hall", written: "Office"),
            ReplacementRule(spoken: "acme", written: "$1"),
        ])
        #expect(dictionary.applyingReplacements(to: "NEW YORK CITY HALL and ACME") == "NEW City Hall and $1")
    }

    @Test
    func sanitizesDeduplicatesAndCapsKeyterms() {
        let dictionary = PersonalDictionary(terms: ["  Acme\n", "ACME", "  ", " Акме ", "АКМЕ",
            String(repeating: "x", count: 51), String(repeating: "y", count: 50), "SDK"])
        #expect(dictionary.assemblyAIKeyterms() == ["Acme", "Акме", String(repeating: "y", count: 50), "SDK"])
        #expect(dictionary.assemblyAIKeyterms(limit: 2) == ["Acme", "Акме"])
        #expect(dictionary.assemblyAIKeyterms(limit: 0).isEmpty)
        #expect(PersonalDictionary(terms: (0..<105).map { "Term \($0)" }).assemblyAIKeyterms().count == 100)
    }

    @Test
    func mergesExtraAttendeeAndPeopleKeytermsWithoutGenericLabels() {
        let dictionary = PersonalDictionary(terms: ["Acme", "SDK"])
        let merged = dictionary.assemblyAIKeyterms(
            extraTerms: [
                "Me", "Remote", "Unknown", "Speaker S1", "Mic Speaker S2", "System Speaker S3",
                "Jo", "  ACME  ", "Jordan Rivera", "jordan rivera",
                "Elena Petrova", String(repeating: "z", count: 51),
            ],
            limit: 10
        )
        #expect(merged == ["Acme", "SDK", "Jordan Rivera", "Elena Petrova"])
        #expect(dictionary.assemblyAIKeyterms(extraTerms: ["Jordan Rivera", "Elena Petrova"], limit: 3)
                == ["Acme", "SDK", "Jordan Rivera"])
    }

    @Test
    func roundTripsAndReplacesJSONOnlyInApplicationSupport() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = PersonalDictionaryStore(paths: paths)
        #expect(try store.load() == PersonalDictionary())
        let original = PersonalDictionary(terms: ["Acme"], replacements: [
            ReplacementRule(spoken: "Acme Labs", written: "AcmeLabs"),
        ])
        try store.save(original)
        #expect(try PersonalDictionaryStore(paths: paths).load() == original)
        let updated = PersonalDictionary(terms: ["SDK"])
        try store.save(updated)
        #expect(try store.load() == updated)
        #expect(try FileManager.default.contentsOfDirectory(atPath: paths.appSupportRoot.path) == ["dictionary.json"])
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    @Test
    func replacesLiveAndFinalTextAndKeepsTimedPhrasesInSpeakerSlices() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = MeetingStore(paths: try fixture.make())
        let manifest = try await store.startMeeting(title: "Sync", captureMode: .onlineSolo,
                                                    sttEngine: "fixture", privacyMode: true)
        let words = ["Acme", "Labs,", "agreed", "today."].enumerated().map { index, text in
            TranscriptWord(startSec: Double(index), endSec: Double(index + 1), text: text)
        }
        let turn = TranscriptTurn(isFinal: false, startSec: 0, endSec: 4, track: .mic, speaker: "Me",
                                  speakerSource: .trackDefault, text: "Acme Labs, agreed today.", words: words)
        let dictionary = PersonalDictionary(replacements: [ReplacementRule(spoken: "Acme Labs", written: "AcmeLabs")])
        let live = try await store.replaceLiveTurns([turn], on: .mic, in: manifest.meetingID, dictionary: dictionary)
        let revised = try #require(live.turns.first)
        #expect(revised.text == "AcmeLabs, agreed today.")
        #expect(revised.words?.first == TranscriptWord(startSec: 0, endSec: 2, text: "AcmeLabs,"))
        #expect(revised.splitByWordLabels(["A", "B", "B"]).map { $0.0.text } == ["AcmeLabs,", "agreed today."])
        let final = try await store.finalizeLiveTurns(for: manifest.meetingID)
        #expect(final.first?.text == revised.text)
        #expect(final.first?.isFinal == true)
    }
}
