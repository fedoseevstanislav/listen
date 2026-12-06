import CoreML
import FluidAudio

public struct FluidAudioVAD: Sendable {
    private let manager: VadManager

    public init(threshold: Float = 0.5, cachedModelsOnly: Bool = false) async throws {
        let config = VadConfig(defaultThreshold: threshold, computeUnits: .cpuAndNeuralEngine)
        if cachedModelsOnly {
            let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .vad)
            let url = directory.appendingPathComponent(ModelNames.VAD.sileroVadFile)
            let model = try MLModel(contentsOf: url, configuration: MLModelConfigurationUtils.defaultConfiguration())
            manager = VadManager(config: config, vadModel: model)
        } else {
            manager = try await VadManager(config: config)
        }
    }

    public func detect(in samples: [Float]) async throws -> [Bool] {
        guard !samples.isEmpty else { return [] }
        return try await manager.process(samples).map(\.isVoiceActive)
    }
}
