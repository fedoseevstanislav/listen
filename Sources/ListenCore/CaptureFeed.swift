import Foundation
import Synchronization

final class CapturePause: Sendable {
    private let paused = Atomic<Bool>(false)

    var isPaused: Bool { paused.load(ordering: .acquiring) }

    func set(_ value: Bool) {
        paused.store(value, ordering: .releasing)
    }
}

final class CaptureFeed: Sendable {
    let rate: Double
    let ring: SPSCRingBuffer<Float>
    private let meter = Atomic<UInt64>(0)
    private let pause: CapturePause?

    init(rate: Double, pause: CapturePause? = nil) {
        self.rate = rate
        self.pause = pause
        ring = SPSCRingBuffer(capacity: max(4_096, Int(rate * 4)))
    }

    // Called by the ring's single producer. The meter owns no sample storage.
    @discardableResult
    func write(from samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0, pause?.isPaused != true else { return 0 }
        ring.write(from: samples, count: count)
        var energy: Double = 0
        var peak: Float = 0
        for index in 0..<count {
            let sample = samples[index]
            guard sample.isFinite else { continue }
            let magnitude = min(1, abs(sample))
            peak = max(peak, magnitude)
            energy += Double(magnitude) * Double(magnitude)
        }
        let rms = Float((energy / Double(count)).squareRoot())
        // Keep short bursts until the reader takes the next snapshot. Positive Float bit patterns sort by magnitude.
        let pending = meter.load(ordering: .relaxed)
        let rmsBits = UInt64(rms.bitPattern)
        let peakBits = peak.bitPattern
        let combined = max(rmsBits, pending >> 32) << 32
            | UInt64(max(peakBits, UInt32(truncatingIfNeeded: pending)))
        if !meter.compareExchange(expected: pending, desired: combined, ordering: .relaxed).exchanged {
            // The reader cleared the slot after the load. With one producer there is nothing left to merge.
            meter.store(rmsBits << 32 | UInt64(peakBits), ordering: .relaxed)
        }
        return peak
    }

    func takeLevels() -> (rms: Float, peak: Float) {
        // A stalled or detached source contributes no stale level on the next tick.
        let bits = meter.exchange(0, ordering: .relaxed)
        guard pause?.isPaused != true else { return (0, 0) }
        return (Float(bitPattern: UInt32(bits >> 32)), Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
    }
}

struct AudioMeterLevel {
    private let decay: Double
    private let peakWeight: Float
    private var value: Double = 0

    init(decay: Double = 0.65, peakWeight: Double = 0.6) {
        self.decay = decay
        self.peakWeight = Float(peakWeight)
    }

    mutating func update(from feed: CaptureFeed?) -> Double {
        let (rms, peak) = feed?.takeLevels() ?? (0, 0)
        let level = Double(max(rms, peak * peakWeight)).squareRoot()
        let next = max(level, value * decay)
        value = next < 0.01 ? 0 : next
        return value
    }
}

public struct VoiceWaveMeter: Sendable {
    private static let defaultFloorDB: Double = -50
    private static let minFloorDB: Double = -56
    private static let maxFloorDB: Double = -26
    private static let gateMarginDB: Double = 6.0
    private static let floorAdaptMarginDB: Double = 10.0
    private static let dynamicRangeDB: Double = 28.0
    private static let responseExponent: Double = 0.80

    /// History ordered from oldest to newest.
    public private(set) var bars: [Double]
    public private(set) var currentLevel: Double = 0
    private var noiseFloorDB = VoiceWaveMeter.defaultFloorDB

    public init(barCount: Int = 9) {
        bars = Array(repeating: 0, count: max(1, barCount))
    }

    public mutating func reset() {
        bars = Array(repeating: 0, count: bars.count)
        currentLevel = 0
        noiseFloorDB = Self.defaultFloorDB
    }

    @discardableResult
    public mutating func push(meterLevel: Double) -> [Double] {
        let clamped = meterLevel.isFinite ? min(max(meterLevel, 0), 1) : 0
        let linear = clamped * clamped // Undo AudioMeterLevel's square root before converting to dB.
        let db = linear > 1e-6 ? 20 * log10(linear) : -120.0
        if db > -90 && db <= noiseFloorDB + Self.floorAdaptMarginDB {
            let alpha = db > noiseFloorDB ? 0.12 : 0.20
            noiseFloorDB = min(Self.maxFloorDB, max(Self.minFloorDB, noiseFloorDB + alpha * (db - noiseFloorDB)))
        }

        let gateDB = noiseFloorDB + Self.gateMarginDB
        let linearNormalized = db <= gateDB ? 0 : min(1, (db - gateDB) / Self.dynamicRangeDB)
        let normalized = linearNormalized > 0 ? pow(linearNormalized, Self.responseExponent) : 0
        currentLevel = normalized
        if bars.count > 1 {
            bars.removeFirst()
            bars.append(normalized)
        } else {
            bars[0] = normalized
        }
        return bars
    }
}
