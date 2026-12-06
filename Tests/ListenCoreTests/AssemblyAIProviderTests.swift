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
        let body = try #require(calls[1].request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["speech_models"] as? [String] == ["assemblyai-stt-3-7"])
        #expect(payload["speaker_labels"] as? Bool == true)
        #expect(payload["language_detection"] as? Bool == true)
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
}
