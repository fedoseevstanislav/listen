import Foundation

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest, uploadingFile file: URL?) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 180
        return URLSession(configuration: configuration)
    }()

    private let session: URLSession

    public init(session: URLSession? = nil) {
        self.session = session ?? Self.defaultSession
    }

    public func send(_ request: URLRequest, uploadingFile file: URL?) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        if let file {
            (data, response) = try await session.upload(for: request, fromFile: file)
        } else {
            (data, response) = try await session.data(for: request)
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
    public let languageCodes: [String]

    private let apiKey: String
    private let transport: any HTTPTransport
    private let pollInterval: Duration
    private let maxPollAttempts: Int
    private let voiceprints: (any SpeakerVoiceprintMatching)?
    private let keytermsPrompt: [String]
    private let enableCloudDiarization: Bool

    public init(apiKey: String, transport: any HTTPTransport = URLSessionHTTPTransport(),
                pollInterval: Duration = .seconds(1), maxPollAttempts: Int = 900,
                voiceprints: (any SpeakerVoiceprintMatching)? = nil, keytermsPrompt: [String] = [],
                languageCodes: [String] = [], enableCloudDiarization: Bool = true) {
        self.apiKey = apiKey
        self.transport = transport
        self.pollInterval = pollInterval
        self.maxPollAttempts = max(1, maxPollAttempts)
        self.voiceprints = voiceprints
        self.keytermsPrompt = keytermsPrompt
        self.enableCloudDiarization = enableCloudDiarization
        var seen: Set<String> = []
        self.languageCodes = languageCodes.compactMap { value in
            let code = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let valid = code.range(of: #"\A[a-z]{2,3}(?:-[a-z0-9]{1,8})*\z"#, options: .regularExpression) != nil
            return valid && seen.insert(code).inserted ? code : nil
        }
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
        let fallbackDuration = { Double((try? FlushedWAV(wavURL))?.byteCount ?? 0) / Double(FlushedWAV.bytesPerSecond) }
        return try await submitAndPoll(uploadURL: uploaded.upload_url, wavURLForVoiceprints: wavURL,
                                       fallbackDuration: fallbackDuration, track: track, captureMode: captureMode)
    }

    public func transcription(wavData: Data, track: AudioTrack, captureMode: CaptureMode,
                              privacyMode: Bool) async throws -> STTResult? {
        // Fall back to file-based flow when a caller relies on file-backed voiceprint matching.
        guard voiceprints == nil else { return nil }
        try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode)
        guard captureMode.permits(track) else { throw STTError.unsupportedTrack }
        try Task.checkCancellation()

        var upload = request("upload", method: "POST")
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.httpBody = wavData
        let uploaded: UploadResponse = try await send(upload)
        let pcmBytes = max(0, wavData.count - WavChunkWriter.headerByteCount)
        let fallbackDuration = { Double(pcmBytes) / Double(FlushedWAV.bytesPerSecond) }
        return try await submitAndPoll(uploadURL: uploaded.upload_url, wavURLForVoiceprints: nil,
                                       fallbackDuration: fallbackDuration, track: track, captureMode: captureMode)
    }

    private func submitAndPoll(uploadURL: String, wavURLForVoiceprints: URL?, fallbackDuration: () -> Double,
                               track: AudioTrack, captureMode: CaptureMode) async throws -> STTResult {
        var submit = request("transcript", method: "POST")
        submit.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let diarize = enableCloudDiarization && captureMode.needsDiarization(on: track)
        submit.httpBody = try JSONEncoder().encode(Submission(audio_url: uploadURL, speech_models: [id],
            keyterms_prompt: keytermsPrompt.isEmpty ? nil : keytermsPrompt, speaker_labels: diarize,
            language_detection: languageCodes.isEmpty ? true : nil,
            language_codes: languageCodes.isEmpty ? nil : languageCodes))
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

        let fallbackWords = result.words ?? []
        var turns = (result.utterances ?? []).map { utterance in
            let normalizedText = TranscriptTextFormatter.normalize(utterance.text.trimmingCharacters(in: .whitespacesAndNewlines))
            let candidateWords = (utterance.words?.isEmpty == false ? utterance.words : nil)
                ?? fallbackWords.filter {
                    $0.start >= utterance.start - 50 && $0.end <= utterance.end + 50
                        && ($0.speaker == nil || utterance.speaker == nil || $0.speaker == utterance.speaker)
                }
            let mappedWords = candidateWords.map {
                TranscriptWord(startSec: $0.start / 1_000, endSec: $0.end / 1_000, text: $0.text)
            }
            let reconstructed = TranscriptTextFormatter.normalize(
                mappedWords.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let verifiedWords = !mappedWords.isEmpty && reconstructed == normalizedText ? mappedWords : nil
            return TranscriptTurn(startSec: utterance.start / 1_000, endSec: utterance.end / 1_000, track: track,
                                  speaker: diarize ? "Speaker \(utterance.speaker ?? "Unknown")" : "Me",
                                  speakerSource: diarize ? .diarizer : .trackDefault,
                                  text: TranscriptTextFormatter.normalize(utterance.text),
                                  words: verifiedWords)
        }
        if !diarize, turns.isEmpty {
            let words = result.words?.map {
                TranscriptWord(startSec: $0.start / 1_000, endSec: $0.end / 1_000, text: $0.text)
            } ?? []
            let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let transcription = text.isEmpty ? words.map(\.text).joined(separator: " ") : text
            let normalizedTranscription = TranscriptTextFormatter.normalize(transcription)
            let reconstructed = TranscriptTextFormatter.normalize(
                words.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let verifiedWords = !words.isEmpty && reconstructed == normalizedTranscription ? words : nil
            if !transcription.isEmpty {
                let end = words.last?.endSec ?? result.audio_duration ?? fallbackDuration()
                if captureMode.needsDiarization(on: track), let verifiedWords {
                    turns = ProvisionalTranscript.turns(
                        words: verifiedWords,
                        text: normalizedTranscription,
                        track: track,
                        duration: end
                    )
                } else {
                    turns = [TranscriptTurn(startSec: words.first?.startSec ?? 0, endSec: end, track: track,
                                            speaker: ProvisionalTranscript.speaker(for: track),
                                            speakerSource: .trackDefault,
                                            text: normalizedTranscription,
                                            words: verifiedWords)]
                }
            }
        }
        if diarize, let voiceprints, let wavURLForVoiceprints {
            let matched = try await voiceprints.match(wavURL: wavURLForVoiceprints, turns: turns)
            return STTResult(turns: matched, speechModelUsed: result.speech_model_used)
        }
        return STTResult(turns: turns, speechModelUsed: result.speech_model_used)
    }

    private func request(_ endpoint: String, method: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.assemblyai.com/v2/\(endpoint)")!)
        request.httpMethod = method
        request.timeoutInterval = 30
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
        let speaker_labels: Bool
        let language_detection: Bool?
        let language_codes: [String]?
    }

    private struct Transcript: Decodable {
        enum Status: String, Decodable { case queued, processing, completed, error }

        struct Utterance: Decodable {
            let start: Double
            let end: Double
            let speaker: String?
            let text: String
            let words: [Word]?
        }

        struct Word: Decodable {
            let start: Double
            let end: Double
            let text: String
            let speaker: String?
        }

        let id: String
        let status: Status
        let utterances: [Utterance]?
        let text: String?
        let words: [Word]?
        let audio_duration: Double?
        let speech_model_used: String?
    }
}
