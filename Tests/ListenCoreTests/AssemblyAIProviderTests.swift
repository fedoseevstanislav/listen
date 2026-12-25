import Foundation
import Testing
@testable import ListenCore

@Suite
struct AssemblyAIProviderTests {
    private actor MockTransport: HTTPTransport {
        struct Call: Sendable {
            let request: URLRequest
            let file: URL?
        }

        let responses: [String]
        private(set) var calls: [Call] = []

        init(_ responses: [String]) { self.responses = responses }

        func send(_ request: URLRequest, uploadingFile file: URL?) async throws -> (Data, HTTPURLResponse) {
            let index = calls.count
            calls.append(Call(request: request, file: file))
            guard responses.indices.contains(index), let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                throw AssemblyAIError.invalidResponse
            }
            return (Data(responses[index].utf8), response)
        }
    }

    private actor TestMatcher: SpeakerVoiceprintMatching {
        private(set) var tracks: [AudioTrack] = []

        func match(wavURL: URL, turns: [TranscriptTurn]) async throws -> [TranscriptTurn] {
            tracks.append(contentsOf: turns.map(\.track))
            return turns.map {
                TranscriptTurn(turnID: $0.turnID, startSec: $0.startSec, endSec: $0.endSec, track: $0.track,
                               speaker: "Enrolled", speakerSource: .voiceprint, text: $0.text)
            }
        }
    }

    private let upload = #"{"upload_url":"fixture-audio"}"#
    private let queued = #"{"id":"test-id","status":"queued"}"#
    private let completed = """
    {"id":"test-id","status":"completed","utterances":[
      {"start":500,"end":2600,"speaker":"A","text":"Hello"},
      {"start":2700,"end":5400,"speaker":"B","text":"Hi"}]}
    """

    @Test
    func testUploadSubmitPollAndParse() async throws {
        let mock = MockTransport([upload, queued, #"{"id":"test-id","status":"processing"}"#, completed])
        let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock, pollInterval: .zero)
        let wav = URL.temporaryDirectory.appendingPathComponent("recording.wav")
        let turns = try await provider.transcribe(wavURL: wav, track: .system, captureMode: .onlineSolo,
                                                  privacyMode: false)
        let calls = await mock.calls
        #expect(calls.map { $0.request.url?.path } == [
            "/v2/upload", "/v2/transcript", "/v2/transcript/test-id", "/v2/transcript/test-id",
        ])
        #expect(calls.map { $0.request.httpMethod } == ["POST", "POST", "GET", "GET"])
        #expect(calls[0].file == wav)
        #expect(calls.dropFirst().allSatisfy { $0.file == nil })
        #expect(calls.allSatisfy { $0.request.value(forHTTPHeaderField: "Authorization") == "fixture-token" })
        #expect(calls.allSatisfy { $0.request.timeoutInterval == 30 })
        let body = try #require(calls[1].request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["speech_models"] as? [String] == ["assemblyai-stt-3-7"])
        #expect(payload["speaker_labels"] as? Bool == true)
        #expect(payload["language_detection"] as? Bool == true)
        #expect(payload["language_codes"] == nil)
        #expect(payload["audio_url"] as? String == "fixture-audio")
        #expect(payload["keyterms_prompt"] == nil)
        #expect(turns.map(\.speaker) == ["Speaker A", "Speaker B"])
        #expect(turns.map(\.speakerSource) == [.diarizer, .diarizer])
        #expect(turns.map(\.track) == [.system, .system])
        #expect(turns.map(\.startSec) == [0.5, 2.7])
        #expect(turns.map(\.endSec) == [2.6, 5.4])
        #expect(turns.map(\.text) == ["Hello", "Hi"])
    }

    @Test
    func decodesUtteranceWordsAndFallsBackToTopLevelWords() async throws {
        let withWords = """
        {"id":"words-id","status":"completed",
         "words":[
           {"start":500,"end":900,"speaker":"A","text":"First."},
           {"start":1200,"end":1800,"speaker":"A","text":"Second."},
           {"start":2500,"end":3200,"speaker":"B","text":"Reply."}],
         "utterances":[
           {"start":500,"end":1800,"speaker":"A","text":"First. Second.",
            "words":[{"start":500,"end":900,"text":"First."},{"start":1200,"end":1800,"text":"Second."}]},
           {"start":2500,"end":3200,"speaker":"B","text":"Reply."}]}
        """
        let mock = MockTransport([upload, withWords])
        let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock, pollInterval: .zero)
        let wav = URL.temporaryDirectory.appendingPathComponent("recording.wav")
        let turns = try await provider.transcribe(wavURL: wav, track: .system, captureMode: .onlineSolo,
                                                  privacyMode: false)
        #expect(turns.count == 2)
        #expect(turns[0].words == [
            TranscriptWord(startSec: 0.5, endSec: 0.9, text: "First."),
            TranscriptWord(startSec: 1.2, endSec: 1.8, text: "Second."),
        ])
        #expect(turns[1].words == [
            TranscriptWord(startSec: 2.5, endSec: 3.2, text: "Reply."),
        ])
    }

    @Test
    func dropsIncompleteWordFallbackInsteadOfTruncatingText() async throws {
        let incompleteWords = """
        {"id":"partial-id","status":"completed",
         "words":[{"start":500,"end":900,"speaker":"A","text":"Only"}],
         "utterances":[
           {"start":500,"end":1800,"speaker":"A","text":"Only partial words"}]}
        """
        let mock = MockTransport([upload, incompleteWords])
        let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock, pollInterval: .zero)
        let wav = URL.temporaryDirectory.appendingPathComponent("recording.wav")
        let turns = try await provider.transcribe(wavURL: wav, track: .system, captureMode: .onlineSolo,
                                                  privacyMode: false)
        #expect(turns.count == 1)
        #expect(turns[0].text == "Only partial words")
        #expect(turns[0].words == nil)
    }

    @Test
    func submitsOnlySanitizedExplicitLanguageCodes() async throws {
        let mock = MockTransport([upload, completed])
        let provider = AssemblyAIProvider(apiKey: "", transport: mock,
            languageCodes: [" EN ", "ru", "en", " PT-BR\n", "es-419", "zh-Hant", "ru!", "FR_ca", "-en", " ", "éé"])
        let expected = ["en", "ru", "pt-br", "es-419", "zh-hant"]
        #expect(provider.languageCodes == expected)
        _ = try await provider.transcribe(wavURL: .temporaryDirectory, track: .system,
                                          captureMode: .onlineSolo, privacyMode: false)
        let calls = await mock.calls
        let body = try #require(calls[1].request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["language_codes"] as? [String] == expected)
        #expect(payload["language_detection"] == nil)
    }

    @Test
    func soloMicUsesTimedWordsWhenUtterancesAreOmitted() async throws {
        let response = """
        {"id":"test-id","status":"completed","text":"Hello— world.","audio_duration":5,"words":[
          {"start":250,"end":500,"text":"Hello—","speaker":null},
          {"start":600,"end":850,"text":"world.","speaker":null}]}
        """
        let mock = MockTransport([upload, response])
        let provider = AssemblyAIProvider(apiKey: "", transport: mock, languageCodes: ["!", " "])
        let turns = try await provider.transcribe(wavURL: .temporaryDirectory, track: .mic,
                                                  captureMode: .onlineSolo, privacyMode: false)
        let calls = await mock.calls
        let body = try #require(calls[1].request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["speaker_labels"] as? Bool == false)
        #expect(payload["language_detection"] as? Bool == true)
        #expect(payload["language_codes"] == nil)
        #expect(turns.count == 1)
        let turn = try #require(turns.first)
        #expect(turn.track == .mic)
        #expect(turn.speaker == "Me")
        #expect(turn.speakerSource == .trackDefault)
        #expect(turn.isFinal)
        #expect(turn.text == "Hello — world.")
        #expect(turn.startSec == 0.25)
        #expect(turn.endSec == 0.85)
        #expect(turn.words == [.init(startSec: 0.25, endSec: 0.5, text: "Hello—"),
                              .init(startSec: 0.6, endSec: 0.85, text: "world.")])
    }

    @Test(arguments: ["[]", "null"])
    func soloMicFallsBackToTextAndDuration(utterances: String) async throws {
        let response = """
        {"id":"test-id","status":"completed","utterances":\(utterances),"text":"A pause —then a word.",
         "audio_duration":2.5,"words":[]}
        """
        let provider = AssemblyAIProvider(apiKey: "", transport: MockTransport([upload, response]))
        let turns = try await provider.transcribe(wavURL: .temporaryDirectory, track: .mic,
                                                  captureMode: .onlineSolo, privacyMode: false)
        #expect(turns.map(\.startSec) == [0])
        #expect(turns.map(\.endSec) == [2.5])
        #expect(turns.map(\.text) == ["A pause — then a word."])
        #expect(turns.first?.words == nil)
    }

    @Test
    func soloMicDoesNotCreateATurnForAnEmptyResult() async throws {
        let response = #"{"id":"test-id","status":"completed","text":" ","words":null,"audio_duration":3}"#
        let provider = AssemblyAIProvider(apiKey: "", transport: MockTransport([upload, response]))
        let turns = try await provider.transcribe(wavURL: .temporaryDirectory, track: .mic,
                                                  captureMode: .onlineSolo, privacyMode: false)
        #expect(turns.isEmpty)
    }

    @Test
    func soloMicBuildsTextFromWordsWhenTopLevelTextIsAbsent() async throws {
        let response = """
        {"id":"test-id","status":"completed","words":[
          {"start":100,"end":200,"text":"One"},{"start":300,"end":400,"text":"word."}]}
        """
        let provider = AssemblyAIProvider(apiKey: "", transport: MockTransport([upload, response]))
        let turns = try await provider.transcribe(wavURL: .temporaryDirectory, track: .mic,
                                                  captureMode: .onlineSolo, privacyMode: false)
        #expect(turns.map(\.text) == ["One word."])
        #expect(turns.map(\.startSec) == [0.1])
        #expect(turns.map(\.endSec) == [0.4])
    }

    @Test
    func testIncludesKeytermsOnlyInTranscriptSubmission() async throws {
        let mock = MockTransport([upload, completed])
        let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock,
                                          keytermsPrompt: ["Acme", "АНЕ"])
        _ = try await provider.transcribe(wavURL: .temporaryDirectory, track: .mic,
                                         captureMode: .onlineSolo, privacyMode: false)
        let calls = await mock.calls
        #expect(calls[0].request.httpBody == nil)
        let body = try #require(calls[1].request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["keyterms_prompt"] as? [String] == ["Acme", "АНЕ"])
    }

    @Test
    func testPrivacyBlocksBeforeFileReadsAndTransport() async throws {
        let mock = MockTransport([])
        let provider = AssemblyAIProvider(apiKey: "", transport: mock, pollInterval: .zero, keytermsPrompt: ["Acme"])
        await #expect(throws: PrivacyModeBlockedError.self, "Privacy Mode allowed cloud STT") {
            _ = try await provider.transcribe(wavURL: .temporaryDirectory.appendingPathComponent("missing.wav"),
                                              track: .system, captureMode: .offlineRoom, privacyMode: true)
        }
        let calls = await mock.calls
        #expect(calls.isEmpty)
    }

    @Test
    func testCaptureModesApplyTrackDefaultsAndVoiceprints() async throws {
        for (mode, track, expectsMatch) in [
            (CaptureMode.onlineSolo, AudioTrack.mic, false), (.onlineSharedMic, .mic, true),
            (.onlineSharedMic, .system, true), (.offlineRoom, .mic, true),
        ] {
            let mock = MockTransport([upload, queued, completed])
            let matcher = TestMatcher()
            let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock, pollInterval: .zero,
                                              voiceprints: matcher)
            let turns = try await provider.transcribe(wavURL: .temporaryDirectory, track: track,
                                                      captureMode: mode, privacyMode: false)
            let calls = await mock.calls
            let body = try #require(calls[1].request.httpBody)
            let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(payload["speaker_labels"] as? Bool == expectsMatch)
            let matched = await matcher.tracks
            #expect(matched == (expectsMatch ? [track, track] : []))
            #expect(turns.map(\.speaker) == (expectsMatch ? ["Enrolled", "Enrolled"] : ["Me", "Me"]))
            #expect(turns.first?.speakerSource == (expectsMatch ? .voiceprint : .trackDefault))
        }
        let mock = MockTransport([])
        let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock)
        await #expect(throws: STTError.unsupportedTrack, "Offline capture accepted a system track") {
            _ = try await provider.transcribe(wavURL: .temporaryDirectory, track: .system,
                                              captureMode: .offlineRoom, privacyMode: false)
        }
        let calls = await mock.calls
        #expect(calls.isEmpty)
    }

    @Test
    func testVoiceprintCentroidAndEnergyFrames() throws {
        var first = [Float](repeating: 0, count: 192)
        var second = first
        first[0] = 5
        second[1] = 2
        let profile = try #require(VoiceprintProfile(name: "Speaker", embeddings: [first, second]))
        #expect(abs(profile.centroid[0] - profile.centroid[1]) <= 0.0001)
        #expect(VoiceprintProfile.bestMatch(for: second, among: [profile]) == "Speaker")
        var unrelated = [Float](repeating: 0, count: 192)
        unrelated[2] = 1
        #expect(VoiceprintProfile.bestMatch(for: unrelated, among: [profile]) == nil)
        let input = [Float](repeating: 0, count: 320) + [Float](repeating: 0.05, count: 320) + [0]
        #expect(EnergyVAD().detect(in: input) == [false, true, false])
    }

    @Test
    func uploadsCloudWAVInMemoryWithoutTempFileWrites() async throws {
        let uploadResponse = #"{"upload_url":"https://cdn.assemblyai.com/upload/in-memory"}"#
        let submitResponse = #"{"id":"tx_mem","status":"queued"}"#
        let completeResponse = """
        {
          "id": "tx_mem",
          "status": "completed",
          "speech_model_used": "assemblyai-stt-3-7",
          "text": "Hello from memory.",
          "words": [
            {"start": 0, "end": 400, "text": "Hello"},
            {"start": 400, "end": 700, "text": "from"},
            {"start": 700, "end": 1100, "text": "memory."}
          ]
        }
        """
        let mock = MockTransport([uploadResponse, submitResponse, completeResponse])
        let provider = AssemblyAIProvider(apiKey: "fixture-token", transport: mock, pollInterval: .milliseconds(1))
        let pcm = Data(repeating: 1, count: 3_200)
        let wavData = WavChunkWriter.header(dataBytes: UInt32(pcm.count)) + pcm
        let result = try await provider.transcription(
            wavData: wavData, track: .mic, captureMode: .onlineSolo, privacyMode: false
        )
        let unwrapped = try #require(result)
        #expect(unwrapped.turns.map(\.text) == ["Hello from memory."])
        let calls = await mock.calls
        #expect(calls.count == 3)
        #expect(calls[0].file == nil)
        #expect(calls[0].request.httpBody == wavData)
    }

    @Test
    func disablesCloudDiarizationAndUsesProvisionalRemoteTurns() async throws {
        let uploadResponse = #"{"upload_url":"https://cdn.assemblyai.com/upload/no-diar"}"#
        let submitResponse = #"{"id":"tx_nodiar","status":"queued"}"#
        let completeResponse = """
        {
          "id": "tx_nodiar",
          "status": "completed",
          "speech_model_used": "assemblyai-stt-3-7",
          "text": "First sentence here. Second after pause.",
          "words": [
            {"start": 0, "end": 400, "text": "First"},
            {"start": 400, "end": 800, "text": "sentence"},
            {"start": 800, "end": 1200, "text": "here."},
            {"start": 4000, "end": 4400, "text": "Second"},
            {"start": 4400, "end": 4800, "text": "after"},
            {"start": 4800, "end": 5200, "text": "pause."}
          ]
        }
        """
        let mock = MockTransport([uploadResponse, submitResponse, completeResponse])
        let provider = AssemblyAIProvider(
            apiKey: "fixture-token",
            transport: mock,
            pollInterval: .milliseconds(1),
            enableCloudDiarization: false
        )
        let pcm = Data(repeating: 1, count: 3_200)
        let wavData = WavChunkWriter.header(dataBytes: UInt32(pcm.count)) + pcm
        let result = try await provider.transcription(
            wavData: wavData, track: .system, captureMode: .onlineSolo, privacyMode: false
        )
        let unwrapped = try #require(result)
        #expect(unwrapped.turns.count == 2)
        #expect(unwrapped.turns.allSatisfy { $0.speaker == "Remote" && $0.speakerSource == .trackDefault })
        #expect(unwrapped.turns.map(\.text) == ["First sentence here.", "Second after pause."])

        let calls = await mock.calls
        let body = try #require(calls[1].request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["speaker_labels"] as? Bool == false)
    }
}
