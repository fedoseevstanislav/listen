import CoreML
import FluidAudio
import Foundation
import ListenCore

public actor FluidAudioDiarizer: DiarizationProvider {
    private var embedder: Task<CampPlusEmbedder, any Error>?

    public init() {}

    public func diarize(wavURL: URL, track: AudioTrack) async throws -> ListenCore.DiarizationResult {
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
        guard !samples.isEmpty else { return .init(segments: []) }
        let segments = try await Self.segments(from: samples)
        var embeddings: [String: ListenCore.DiarizationResult.Embedding] = [:]
        let minimumFrames = Int(16_000 * VoiceprintStore.minSpeechDuration)
        let maximumFrames = 160_000
        let audioDuration = Double(samples.count) / 16_000
        for (label, spans) in Dictionary(grouping: segments, by: \.clusterLabel) {
            try Task.checkCancellation()
            var clip: [Float] = []
            var previousEnd = 0
            var speechFrames = 0
            for span in spans.sorted(by: { $0.startSec < $1.startSec }) {
                let start = max(previousEnd, Int(min(audioDuration, span.startSec) * 16_000))
                let end = min(samples.count, Int(min(audioDuration, span.endSec) * 16_000))
                guard end > start else { continue }
                speechFrames += end - start
                let clipEnd = min(end, start + maximumFrames - clip.count)
                if clipEnd > start { clip.append(contentsOf: samples[start..<clipEnd]) }
                previousEnd = end
            }
            guard clip.count >= minimumFrames else { continue }
            guard let campPlus = try? await loadEmbedder() else {
                try Task.checkCancellation()
                break
            }
            if let raw = try? await campPlus.embed(audio: clip), let vector = VoiceprintStore.normalized(raw) {
                embeddings[label] = (vector, Double(speechFrames) / 16_000)
            }
        }
        return .init(segments: segments, clusterEmbeddings: embeddings)
    }

    private nonisolated static func segments(from samples: [Float]) async throws -> [ListenCore.DiarizedSegment] {
        let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        try await manager.prepareModels(configuration: configuration)
        let result = try await manager.process(audio: samples)
        return result.segments.compactMap { segment -> ListenCore.DiarizedSegment? in
            let start = Double(segment.startTimeSeconds)
            let end = Double(segment.endTimeSeconds)
            guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
            return .init(startSec: start, endSec: end, clusterLabel: segment.speakerId)
        }
    }

    private func loadEmbedder() async throws -> CampPlusEmbedder {
        if let embedder { return try await embedder.value }
        let task = Task { try await CampPlusEmbedder.load() }
        embedder = task
        do { return try await task.value }
        catch {
            embedder = nil
            throw error
        }
    }
}
