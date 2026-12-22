import Foundation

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

    func containsSpeech(in pcm: Data) -> Bool {
        let limit = Double(threshold * threshold)
        return pcm.withUnsafeBytes { bytes in
            let sampleCount = bytes.count / 2
            for start in stride(from: 0, to: sampleCount, by: Self.frameSamples) {
                let end = min(start + Self.frameSamples, sampleCount)
                var energy = 0.0
                for index in start..<end {
                    let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * index, as: Int16.self)))
                    energy += sample * sample
                }
                if energy / Double(end - start) / (32_768 * 32_768) > limit {
                    return true
                }
            }
            return false
        }
    }

    func frameEnergies(in pcm: Data) -> [Double] {
        pcm.withUnsafeBytes { bytes in
            let sampleCount = bytes.count / 2
            return stride(from: 0, to: sampleCount, by: Self.frameSamples).map { start in
                let end = min(start + Self.frameSamples, sampleCount)
                var energy = 0.0
                for index in start..<end {
                    let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * index, as: Int16.self)))
                    energy += sample * sample
                }
                return energy / Double(end - start) / (32_768 * 32_768)
            }
        }
    }
}

// Buffer one frame so the speech decision is independent of the writer's drain boundaries.
struct PCM16SpeechGate {
    private let vad = EnergyVAD()
    private var frame: [Float] = []
    private var detected = false

    var hasSpeech: Bool { detected || vad.isSpeech(frame[...]) }

    mutating func append(_ samples: [Int16]) {
        guard !detected else { return }
        for sample in samples {
            frame.append(Float(sample) / 32_768)
            if frame.count == EnergyVAD.frameSamples {
                detected = vad.isSpeech(frame[...])
                frame.removeAll(keepingCapacity: true)
                if detected { return }
            }
        }
    }
}
