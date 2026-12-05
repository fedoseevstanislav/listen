import FluidAudio

public struct FluidAudioVAD: Sendable {
    private let manager: VadManager

    public init(threshold: Float = 0.5) async throws {
        manager = try await VadManager(
            config: VadConfig(defaultThreshold: threshold, computeUnits: .cpuAndNeuralEngine)
        )
    }

    public func detect(in samples: [Float]) async throws -> [Bool] {
        guard !samples.isEmpty else { return [] }
        return try await manager.process(samples).map(\.isVoiceActive)
    }
}
