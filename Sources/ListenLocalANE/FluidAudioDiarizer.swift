import CoreML
import FluidAudio
import Foundation
import ListenCore

public actor FluidAudioDiarizer: DiarizationProvider {
    private let cachedModelsOnly: Bool
    private var manager: PreparedManager?
    private var embedder: CampPlusEmbedder?
    private var processing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(cachedModelsOnly: Bool = false) {
        self.cachedModelsOnly = cachedModelsOnly
    }

    public func diarize(wavURL: URL, track: AudioTrack) async throws -> ListenCore.DiarizationResult {
        // An actor can reenter while Core ML is running. Keep each pass exclusive.
        if processing {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            processing = true
        }
        defer {
            if waiters.isEmpty { processing = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
        guard !samples.isEmpty else { return .init(segments: []) }
        let manager = try await loadManager()
        try Task.checkCancellation()
        let segments = try await manager.segments(from: samples)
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

    private func loadManager() async throws -> PreparedManager {
        if let manager { return manager }
        let loaded = try await PreparedManager.load(cachedModelsOnly: cachedModelsOnly)
        manager = loaded
        return loaded
    }

    // The manager stays private to the provider, which serializes every call.
    private struct PreparedManager: @unchecked Sendable {
        let manager: OfflineDiarizerManager

        static func load(cachedModelsOnly: Bool) async throws -> Self {
            let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
            if cachedModelsOnly {
                manager.initialize(models: try FluidAudioDiarizer.loadCachedModels())
            } else {
                try await manager.prepareModels(configuration: MLModelConfigurationUtils.defaultConfiguration())
            }
            return Self(manager: manager)
        }

        func segments(from samples: [Float]) async throws -> [ListenCore.DiarizedSegment] {
            let result = try await manager.process(audio: samples)
            return result.segments.compactMap { segment -> ListenCore.DiarizedSegment? in
                let start = Double(segment.startTimeSeconds)
                let end = Double(segment.endTimeSeconds)
                guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
                return .init(startSec: start, endSec: end, clusterLabel: segment.speakerId)
            }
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
        if let embedder { return embedder }
        let loaded = if cachedModelsOnly { try Self.loadCachedCampPlusEmbedder() }
                     else { try await CampPlusEmbedder.load() }
        embedder = loaded
        return loaded
    }

    static func loadCachedCampPlusEmbedder() throws -> CampPlusEmbedder {
        let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .campPlus)
        return CampPlusEmbedder(models: try CampPlusModels.load(from: directory))
    }
}
