import AVFoundation
import FluidAudio
import Foundation
import ListenCore

/// Matches a diarized track against already enrolled 192-dimensional profiles.
public struct CampPlusVoiceprintMatcher: SpeakerVoiceprintMatching {
    private let profiles: [VoiceprintProfile]
    private let embedder: CampPlusEmbedder
    private let threshold: Float

    public init(profiles: [VoiceprintProfile], threshold: Float = 0.48, cachedModelsOnly: Bool = false) async throws {
        self.profiles = profiles
        self.threshold = max(0.35, min(0.75, threshold))
        if cachedModelsOnly {
            embedder = try FluidAudioDiarizer.loadCachedCampPlusEmbedder()
        } else {
            embedder = try await CampPlusEmbedder.load()
        }
    }

    public func extractEmbedding(from wavURL: URL, startSec: Double? = nil,
                                 endSec: Double? = nil) async throws -> (vector: [Float], durationSec: Double) {
        let sampleRate = 16_000.0
        let maximumSeconds = AudioClipRange.maxEmbeddingDurationSec
        let converter = AudioConverter(sampleRate: sampleRate)
        let file = try AVAudioFile(forReading: wavURL)
        let sourceRate = file.processingFormat.sampleRate
        let frameLimit = AVAudioFramePosition(sourceRate * maximumSeconds)
        let samples: [Float]
        if startSec != nil || endSec != nil {
            let duration = Double(file.length) / sourceRate
            let clip = try AudioClipRange(startSec: startSec ?? 0, endSec: endSec ?? duration,
                                          totalDurationSec: duration)
            guard let frames = clip.embeddingFrames(sampleRate: sourceRate) else {
                throw VoiceprintStoreError.insufficientSpeech
            }
            samples = try converter.resampleBuffer(Self.readFrames(in: file, offset: frames.offset, count: frames.count))
        } else if file.length > frameLimit {
            samples = try converter.resampleBuffer(Self.readFrames(in: file, offset: 0, count: frameLimit))
        } else {
            samples = try converter.resampleAudioFile(wavURL)
        }
        let sampleCount = min(samples.count, Int(sampleRate * maximumSeconds))
        let durationSec = Double(sampleCount) / sampleRate
        guard durationSec >= VoiceprintStore.minSpeechDuration else {
            throw VoiceprintStoreError.insufficientSpeech
        }
        try Task.checkCancellation()
        let embedding = try await embedder.embed(audio: sampleCount == samples.count
                                                 ? samples : Array(samples.prefix(sampleCount)))
        guard let vector = VoiceprintStore.normalized(embedding) else { throw VoiceprintStoreError.invalidVector }
        return (vector, durationSec)
    }

    private static func readFrames(in file: AVAudioFile, offset: AVAudioFramePosition,
                                   count: AVAudioFramePosition) throws -> AVAudioPCMBuffer {
        guard offset < file.length, let count = AVAudioFrameCount(exactly: min(count, file.length - offset)),
              count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
            throw CocoaError(.fileReadUnknown)
        }
        file.framePosition = offset
        try file.read(into: buffer, frameCount: count)
        return buffer
    }

    public func match(wavURL: URL, turns: [TranscriptTurn]) async throws -> [TranscriptTurn] {
        let clusters = Dictionary(grouping: turns.filter { $0.speakerSource == .diarizer }, by: \.speaker)
        guard !profiles.isEmpty, !clusters.isEmpty else { return turns }
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
        let duration = Double(samples.count) / 16_000
        var names: [String: String] = [:]
        for (speaker, cluster) in clusters {
            var clip: [Float] = []
            let maximumSamples = 160_000
            var previousEnd = 0
            for turn in cluster.sorted(by: { $0.startSec < $1.startSec }) {
                guard clip.count < maximumSamples, turn.startSec.isFinite, turn.endSec.isFinite else { continue }
                let start = max(previousEnd, Int(max(0, min(duration, turn.startSec)) * 16_000))
                let end = min(Int(max(0, min(duration, turn.endSec)) * 16_000), start + maximumSamples - clip.count)
                guard start < end else { continue }
                clip.append(contentsOf: samples[start..<end])
                previousEnd = end
            }
            guard clip.count >= 32_000 else { continue }
            let embedding = try await embedder.embed(audio: clip)
            names[speaker] = VoiceprintProfile.bestMatch(for: embedding, among: profiles, threshold: threshold)
        }
        return turns.map { turn in
            guard turn.speakerSource == .diarizer, let name = names[turn.speaker] else { return turn }
            return TranscriptTurn(turnID: turn.turnID, isFinal: turn.isFinal, startSec: turn.startSec,
                                  endSec: turn.endSec, track: turn.track, speaker: name,
                                  speakerSource: .voiceprint, text: turn.text)
        }
    }
}
