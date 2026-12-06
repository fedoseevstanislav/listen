import Foundation

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest, uploadingFile file: URL?) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    public init() {}

    public func send(_ request: URLRequest, uploadingFile file: URL?) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        if let file {
            (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
        } else {
            (data, response) = try await URLSession.shared.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else { throw AssemblyAIError.invalidResponse }
        return (data, http)
    }
}

public enum AssemblyAIError: Error, Equatable, Sendable {
    case invalidResponse
    case httpStatus(Int)
    case transcriptionFailed
    case pollingTimedOut
}

public struct AssemblyAIProvider: STTProvider {
    public let id = "assemblyai-stt-3-7"
    public let isCloud = true

    private let apiKey: String
    private let transport: any HTTPTransport
    private let pollInterval: Duration
    private let maxPollAttempts: Int
    private let voiceprints: (any SpeakerVoiceprintMatching)?
    private let keytermsPrompt: [String]

    public init(apiKey: String, transport: any HTTPTransport = URLSessionHTTPTransport(),
                pollInterval: Duration = .seconds(1), maxPollAttempts: Int = 900,
                voiceprints: (any SpeakerVoiceprintMatching)? = nil, keytermsPrompt: [String] = []) {
        self.apiKey = apiKey
        self.transport = transport
        self.pollInterval = pollInterval
        self.maxPollAttempts = max(1, maxPollAttempts)
        self.voiceprints = voiceprints
        self.keytermsPrompt = keytermsPrompt
    }

    public func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                           privacyMode: Bool) async throws -> [TranscriptTurn] {
        try await transcription(wavURL: wavURL, track: track, captureMode: captureMode,
                                privacyMode: privacyMode).turns
    }

    public func transcription(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                              privacyMode: Bool) async throws -> STTResult {
        try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode)
        guard captureMode.permits(track) else { throw STTError.unsupportedTrack }
        try Task.checkCancellation()

        var upload = request("upload", method: "POST")
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let uploaded: UploadResponse = try await send(upload, uploading: wavURL)

        var submit = request("transcript", method: "POST")
        submit.setValue("application/json", forHTTPHeaderField: "Content-Type")
        submit.httpBody = try JSONEncoder().encode(Submission(audio_url: uploaded.upload_url, speech_models: [id],
            keyterms_prompt: keytermsPrompt.isEmpty ? nil : keytermsPrompt))
        var result: Transcript = try await send(submit)
        guard !result.id.isEmpty,
              result.id.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0)
                  || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }) else {
            throw AssemblyAIError.invalidResponse
        }
        let pollRequest = request("transcript/\(result.id)", method: "GET")
        for _ in 0..<maxPollAttempts where result.status == .queued || result.status == .processing {
            try await Task.sleep(for: pollInterval)
            result = try await send(pollRequest)
        }
        switch result.status {
        case .queued, .processing: throw AssemblyAIError.pollingTimedOut
        case .error: throw AssemblyAIError.transcriptionFailed
        case .completed: break
        }

        let diarize = captureMode.needsDiarization(on: track)
        let turns = (result.utterances ?? []).map { utterance in
            TranscriptTurn(startSec: utterance.start / 1_000, endSec: utterance.end / 1_000, track: track,
                           speaker: diarize ? "Speaker \(utterance.speaker)" : "Me",
                           speakerSource: diarize ? .diarizer : .trackDefault, text: utterance.text)
        }
        if diarize, let voiceprints {
            let matched = try await voiceprints.match(wavURL: wavURL, turns: turns)
            return STTResult(turns: matched, speechModelUsed: result.speech_model_used)
        }
        return STTResult(turns: turns, speechModelUsed: result.speech_model_used)
    }

    private func request(_ endpoint: String, method: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.assemblyai.com/v2/\(endpoint)")!)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        return request
    }

    private func send<Response: Decodable>(_ request: URLRequest, uploading: URL? = nil) async throws -> Response {
        try Task.checkCancellation()
        let (data, response) = try await transport.send(request, uploadingFile: uploading)
        guard (200..<300).contains(response.statusCode) else { throw AssemblyAIError.httpStatus(response.statusCode) }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private struct UploadResponse: Decodable { let upload_url: String }

    private struct Submission: Encodable {
        let audio_url: String
        let speech_models: [String]
        let keyterms_prompt: [String]?
        let speaker_labels = true
        let language_detection = true
    }

    private struct Transcript: Decodable {
        enum Status: String, Decodable { case queued, processing, completed, error }

        struct Utterance: Decodable {
            let start: Double
            let end: Double
            let speaker: String
            let text: String
        }

        let id: String
        let status: Status
        let utterances: [Utterance]?
        let speech_model_used: String?
    }
}
