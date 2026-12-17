import Foundation
import Testing
@testable import ListenCore

@Suite
struct STTDispatcherTests {
    private actor UnguardedProvider: STTProvider {
        nonisolated let id = "third-party"
        nonisolated let isCloud: Bool
        private(set) var calls = 0

        init(cloud: Bool) { isCloud = cloud }

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) async throws -> [TranscriptTurn] {
            calls += 1
            return []
        }
    }

    private actor AssemblyTransport: HTTPTransport {
        func send(_ request: URLRequest, uploadingFile file: URL?) throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let body = if file != nil {
                #"{"upload_url":"fixture-upload"}"#
            } else {
                #"{"id":"job-id","status":"completed","speech_model_used":"universal-3-pro","utterances":[]}"#
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(body.utf8), response)
        }
    }

    @Test
    func dispatcherChecksCloudBeforeInvokingAnUnguardedProvider() async throws {
        let cloud = UnguardedProvider(cloud: true)
        let local = UnguardedProvider(cloud: false)
        let wav = URL.temporaryDirectory.appendingPathComponent("missing.wav")
        let blocked = PrivacyModeBlockedError(operation: "STT:third-party")
        await #expect(throws: blocked) {
            try await STTDispatcher(provider: cloud).transcribe(wavURL: wav, captureMode: .offlineRoom, privacyMode: true)
        }
        #expect(await cloud.calls == 0)
        _ = try await STTDispatcher(provider: local).transcribe(wavURL: wav, captureMode: .offlineRoom, privacyMode: true)
        _ = try await STTDispatcher(provider: cloud).transcribe(wavURL: wav, captureMode: .offlineRoom, privacyMode: false)
        #expect(await local.calls == 1)
        #expect(await cloud.calls == 1)
    }

    @Test
    func assemblySpeechModelIsRecordedWithoutChangingRequestedEngine() async throws {
        let dispatcher = STTDispatcher(provider: AssemblyAIProvider(apiKey: "fixture", transport: AssemblyTransport()))
        let result = try await dispatcher.transcribe(wavURL: .temporaryDirectory.appendingPathComponent("audio.wav"),
                                                     captureMode: .offlineRoom, privacyMode: false)
        #expect(result.speechModelUsed == "universal-3-pro")

        let temp = TestPaths()
        defer { temp.remove() }
        let store = MeetingStore(paths: try temp.make())
        let live = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: dispatcher.id)
        try await store.recordSpeechModel(result.speechModelUsed, for: live.meetingID)
        try await store.finalizeMeeting(live.meetingID)
        let persisted = try await store.listMeetings().first
        #expect(persisted?.speechModelUsed == "universal-3-pro")
        #expect(persisted?.sttEngine == "assemblyai-stt-3-7")
        #expect(persisted?.revision == 1)
    }
}
