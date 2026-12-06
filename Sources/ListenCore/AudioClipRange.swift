import Foundation

public struct AudioClipRange: Equatable, Sendable {
    public static let maxEmbeddingDurationSec = 30.0

    public let startSec: Double
    public let endSec: Double
    public var durationSec: Double { endSec - startSec }
    public var embeddingEndSec: Double { min(endSec, startSec + Self.maxEmbeddingDurationSec) }

    public init(startSec: Double, endSec: Double, totalDurationSec: Double) throws {
        guard startSec.isFinite, endSec.isFinite, totalDurationSec.isFinite, totalDurationSec > 0 else {
            throw VoiceprintStoreError.insufficientSpeech
        }
        let start = min(max(0, startSec), totalDurationSec)
        let end = min(max(0, endSec), totalDurationSec)
        guard end - start >= VoiceprintStore.minSpeechDuration else {
            throw VoiceprintStoreError.insufficientSpeech
        }
        self.startSec = start
        self.endSec = end
    }

    /// Maps second boundaries to source frames, with an exclusive end.
    public func embeddingFrames(sampleRate: Double) -> (offset: Int64, count: Int64)? {
        // A time derived from frame / sampleRate can land one ULP below its original frame.
        guard sampleRate.isFinite, sampleRate > 0,
              let offset = Int64(exactly: (startSec * sampleRate).nextUp.rounded(.down)),
              let end = Int64(exactly: (embeddingEndSec * sampleRate).nextUp.rounded(.down)),
              let maximum = Int64(exactly: (Self.maxEmbeddingDurationSec * sampleRate).rounded(.down)),
              end > offset, maximum > 0 else { return nil }
        return (offset, min(end - offset, maximum))
    }
}
