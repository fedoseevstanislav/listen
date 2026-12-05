public struct EnergyVAD: Sendable {
    public static let frameSamples = 320
    public let threshold: Float

    public init(threshold: Float = 0.01) {
        self.threshold = threshold
    }

    public func isSpeech(_ frame: ArraySlice<Float>) -> Bool {
        guard !frame.isEmpty else { return false }
        let meanSquare = frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count)
        return meanSquare > threshold * threshold
    }

    /// One decision per 20 ms frame of 16 kHz mono PCM, including a final short frame.
    public func detect(in samples: [Float]) -> [Bool] {
        stride(from: 0, to: samples.count, by: Self.frameSamples).map { start in
            isSpeech(samples[start..<min(start + Self.frameSamples, samples.count)])
        }
    }
}
