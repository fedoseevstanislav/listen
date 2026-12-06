import CoreML
import FluidAudio
import Foundation
import ListenCore

public actor FluidAudioDiarizer: DiarizationProvider {
    private let cachedModelsOnly: Bool
    private var embedder: Task<CampPlusEmbedder, any Error>?

    public init(cachedModelsOnly: Bool = false) {
        self.cachedModelsOnly = cachedModelsOnly
    }

    public func diarize(wavURL: URL, track: AudioTrack) async throws -> ListenCore.DiarizationResult {
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
        guard !samples.isEmpty else { return .init(segments: []) }
        let segments = try await Self.segments(from: samples, cachedModelsOnly: cachedModelsOnly)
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

    private nonisolated static func segments(from samples: [Float], cachedModelsOnly: Bool) async throws
        -> [ListenCore.DiarizedSegment] {
        let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
        if cachedModelsOnly {
            manager.initialize(models: try loadCachedModels())
        } else {
            try await manager.prepareModels(configuration: MLModelConfigurationUtils.defaultConfiguration())
        }
        let result = try await manager.process(audio: samples)
        return result.segments.compactMap { segment -> ListenCore.DiarizedSegment? in
            let start = Double(segment.startTimeSeconds)
            let end = Double(segment.endTimeSeconds)
            guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
            return .init(startSec: start, endSec: end, clusterLabel: segment.speakerId)
        }
    }

    static func loadCachedModels() throws -> OfflineDiarizerModels {
        struct Parameters: Decodable {
            struct Tensor: Decodable {
                let data: String
                enum CodingKeys: String, CodingKey { case data = "data_base64" }
            }
            let tensors: [String: Tensor]
        }
        typealias Names = ModelNames.OfflineDiarizer
        let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .diarizer)
        let data = try Data(contentsOf: directory.appendingPathComponent(Names.pldaParameters))
        let parameters = try JSONDecoder().decode(Parameters.self, from: data)
        guard let psi = parameters.tensors["psi"],
              let bytes = Data(base64Encoded: psi.data, options: .ignoreUnknownCharacters),
              !bytes.isEmpty, bytes.count.isMultiple(of: 4) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let values = bytes.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count, by: 4).map { offset in
                let bits = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                return Double(Float(bitPattern: UInt32(littleEndian: bits)))
            }
        }
        func model(_ file: String, units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
            try MLModel(contentsOf: directory.appendingPathComponent(file),
                        configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: units))
        }
        return try OfflineDiarizerModels(segmentationModel: model(Names.segmentationPath),
            fbankModel: model(Names.fbankPath, units: .cpuOnly), embeddingModel: model(Names.embeddingPath),
            pldaRhoModel: model(Names.pldaRhoPath), pldaPsi: values, compilationDuration: 0)
    }

    private func loadEmbedder() async throws -> CampPlusEmbedder {
        if let embedder { return try await embedder.value }
        let task = Task { [cachedModelsOnly] in
            if cachedModelsOnly {
                return try Self.loadCachedCampPlusEmbedder()
            }
            return try await CampPlusEmbedder.load()
        }
        embedder = task
        do { return try await task.value }
        catch {
            embedder = nil
            throw error
        }
    }

    static func loadCachedCampPlusEmbedder() throws -> CampPlusEmbedder {
        let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .campPlus)
        return CampPlusEmbedder(models: try CampPlusModels.load(from: directory))
    }
}
