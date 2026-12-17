import Foundation
import Testing
@testable import ListenCore

@Suite
struct DictationCorrectionLearnerTests {
    @Test(arguments: [
        ("I used topics in telegram", "I used tokens in telegram", "topics", "tokens"),
        ("use ParaKit for dictation", "use Parakeet for dictation", "ParaKit", "Parakeet"),
        ("Поставь галочку в канале", "Поставь галочку в каталоге", "канале", "каталоге"),
        ("Collect real-time data here", "Collect realtime data here", "real-time", "realtime"),
        ("topics", "tokens", "topics", "tokens"),
        ("use paraKit", "use ParaKit", "paraKit", "ParaKit"),
    ])
    func findsOneWordCorrection(_ example: (original: String, edited: String, spoken: String, written: String)) {
        let corrections = DictationCorrectionLearner.detectCorrections(original: example.original, edited: example.edited)
        #expect(corrections.count == 1)
        #expect(corrections.first?.spoken == example.spoken)
        #expect(corrections.first?.written == example.written)
    }

    @Test(arguments: [
        ("hello world today", "completely different message here"),
        ("hello", "completelyunrelated"),
        ("say hello to the group", "say completelyunrelated to the group"),
        ("Count 100 items today", "Count 200 items today"),
        ("Count a few items", "Count a couple of items"),
        ("use the green button", "use the button"),
        ("hello, world", "hello world!"),
        ("hello", ""),
        (String(repeating: "word ", count: 120) + "topics", String(repeating: "word ", count: 120) + "tokens"),
    ])
    func ignoresUnrelatedOrUnalignedEdits(_ example: (original: String, edited: String)) {
        let corrections = DictationCorrectionLearner.detectCorrections(original: example.original, edited: example.edited)
        #expect(corrections.isEmpty)
    }

    @Test
    func deduplicatesInDictationOrder() {
        let corrections = DictationCorrectionLearner.detectCorrections(
            original: "use topics here and topics there with ParaKit now",
            edited: "use tokens here and tokens there with Parakeet now"
        )
        #expect(corrections.map(\.spoken) == ["topics", "ParaKit"])
        #expect(corrections.map(\.written) == ["tokens", "Parakeet"])
    }

    @Test
    func persistsIncrementsAndDismissesSuggestions() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = DictionarySuggestionStore(paths: paths)
        let existing = PersonalDictionary(terms: ["Acronym"], replacements: [
            ReplacementRule(spoken: "KNOWN", written: "name"),
        ])
        let first = Date(timeIntervalSince1970: 10)
        let later = Date(timeIntervalSince1970: 20)
        #expect(try await store.load().isEmpty)
        let recorded = try await store.record([("Topics", "tokens"), ("topics", "Tokens"), ("known", "named"),
                                               ("acronym", "Acronym")], existingDictionary: existing, now: first)
        #expect(recorded == [DictionarySuggestion(spoken: "Topics", written: "tokens", count: 1, lastSeenAt: first)])

        let reopened = DictionarySuggestionStore(paths: paths)
        #expect(try await reopened.load() == recorded)
        let updated = try await reopened.record([("topics", "TOKENS"), ("ParaKit", "Parakeet")],
                                                existingDictionary: existing, now: later)
        let repeatEdit = try #require(updated.first { $0.id == "topics->tokens" })
        #expect(repeatEdit.count == 2)
        #expect(repeatEdit.lastSeenAt == later)
        let url = paths.appSupportRoot.appendingPathComponent("dictionary-suggestions.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        let persisted = try JSONDecoder().decode([DictionarySuggestion].self, from: Data(contentsOf: url))
        #expect(persisted == updated)
        let remaining = try await reopened.dismiss(id: repeatEdit.id)
        #expect(remaining.map(\.written) == ["Parakeet"])
        #expect(try await reopened.load() == remaining)
    }

    @Test
    func keepsOnlyFiftyMostRecentSuggestions() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = DictionarySuggestionStore(paths: try fixture.make())
        let dictionary = PersonalDictionary()
        _ = try await store.record([("oldest", "old"), ("older", "old")], existingDictionary: dictionary,
                                   now: Date(timeIntervalSince1970: 1))
        let recent = (1...49).map { ("term\($0)", "word\($0)") }
        _ = try await store.record(recent, existingDictionary: dictionary, now: Date(timeIntervalSince1970: 2))
        let suggestions = try await store.load()
        #expect(suggestions.count == 50)
        #expect(suggestions.first?.lastSeenAt == Date(timeIntervalSince1970: 2))
        #expect(suggestions.last?.lastSeenAt == Date(timeIntervalSince1970: 1))
    }
}
