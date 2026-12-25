import Foundation

public protocol STTProvider: Sendable {
    var id: String { get }
    var isCloud: Bool { get }

    func transcribe(wavURL: URL, captureMode: CaptureMode, privacyMode: Bool) async throws -> [TranscriptTurn]
    func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                    privacyMode: Bool) async throws -> [TranscriptTurn]
    func transcription(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                       privacyMode: Bool) async throws -> STTResult
    func transcription(wavData: Data, track: AudioTrack, captureMode: CaptureMode,
                       privacyMode: Bool) async throws -> STTResult?
    func transcription(pcm16kSamples: [Float], track: AudioTrack, captureMode: CaptureMode,
                       privacyMode: Bool) async throws -> STTResult?
}

public extension STTProvider {
    func transcribe(wavURL: URL, captureMode: CaptureMode, privacyMode: Bool) async throws -> [TranscriptTurn] {
        try await transcribe(wavURL: wavURL, track: .mic, captureMode: captureMode, privacyMode: privacyMode)
    }

    func transcription(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                       privacyMode: Bool) async throws -> STTResult {
        let turns = try await transcribe(
            wavURL: wavURL, track: track, captureMode: captureMode, privacyMode: privacyMode
        )
        return STTResult(turns: turns)
    }

    func transcription(wavData: Data, track: AudioTrack, captureMode: CaptureMode,
                       privacyMode: Bool) async throws -> STTResult? {
        nil
    }

    func transcription(pcm16kSamples: [Float], track: AudioTrack, captureMode: CaptureMode,
                       privacyMode: Bool) async throws -> STTResult? {
        nil
    }
}

public struct STTResult: Sendable {
    public let turns: [TranscriptTurn]
    public let speechModelUsed: String?

    public init(turns: [TranscriptTurn], speechModelUsed: String? = nil) {
        self.turns = turns
        self.speechModelUsed = speechModelUsed
    }
}

public struct STTDispatcher: Sendable {
    private let provider: any STTProvider
    public var id: String { provider.id }
    var isCloud: Bool { provider.isCloud }

    public init(provider: any STTProvider) {
        self.provider = provider
    }

    public func transcribe(wavURL: URL, track: AudioTrack = .mic, captureMode: CaptureMode,
                           privacyMode: Bool) async throws -> STTResult {
        if provider.isCloud {
            try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode, operation: "STT:\(provider.id)")
        }
        return try await provider.transcription(
            wavURL: wavURL, track: track, captureMode: captureMode, privacyMode: privacyMode
        )
    }

    public func transcribe(wavData: Data, track: AudioTrack = .mic, captureMode: CaptureMode,
                           privacyMode: Bool) async throws -> STTResult? {
        if provider.isCloud {
            try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode, operation: "STT:\(provider.id)")
        }
        return try await provider.transcription(
            wavData: wavData, track: track, captureMode: captureMode, privacyMode: privacyMode
        )
    }

    public func transcribe(pcm16kSamples: [Float], track: AudioTrack = .mic, captureMode: CaptureMode,
                           privacyMode: Bool) async throws -> STTResult? {
        if provider.isCloud {
            try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode, operation: "STT:\(provider.id)")
        }
        return try await provider.transcription(
            pcm16kSamples: pcm16kSamples, track: track, captureMode: captureMode, privacyMode: privacyMode
        )
    }
}

public enum STTError: Error, Equatable, Sendable {
    case unsupportedTrack
    case unsupportedAudioFormat
}

// Future providers such as Deepgram and ElevenLabs use the same track and privacy contract.
public protocol SpeakerVoiceprintMatching: Sendable {
    func match(wavURL: URL, turns: [TranscriptTurn]) async throws -> [TranscriptTurn]
}

public struct VoiceprintProfile: Sendable {
    public let name: String
    public let centroid: [Float]

    public init?(name: String, embeddings: [[Float]]) {
        let samples = embeddings.compactMap(Self.normalized)
        guard !name.isEmpty, !samples.isEmpty else { return nil }
        var sum = [Float](repeating: 0, count: 192)
        for sample in samples {
            for index in sum.indices { sum[index] += sample[index] }
        }
        guard let centroid = Self.normalized(sum) else { return nil }
        self.name = name
        self.centroid = centroid
    }

    public static func bestMatch(for embedding: [Float], among profiles: [Self],
                                 threshold: Float = 0.48) -> String? {
        guard let probe = normalized(embedding) else { return nil }
        var best: (name: String, score: Float)?
        for profile in profiles {
            let score = zip(probe, profile.centroid).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            if score >= threshold, score > (best?.score ?? -.infinity) {
                best = (profile.name, score)
            }
        }
        return best?.name
    }

    private static func normalized(_ vector: [Float]) -> [Float]? {
        guard vector.count == 192 else { return nil }
        let norm = vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard norm.isFinite, norm > 0 else { return nil }
        return vector.map { $0 / norm }
    }
}
