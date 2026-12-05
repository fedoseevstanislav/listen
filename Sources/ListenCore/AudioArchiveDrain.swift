import Dispatch
import Foundation

/// All mutable state and WAV handles are confined to the writer queue.
final class AudioArchiveDrain: @unchecked Sendable {
    private struct Resampler {
        let step: Double
        var remaining: Double
        var integral: Double = 0

        init(rate: Double) {
            step = rate / Double(WavChunkWriter.sampleRate)
            remaining = step
        }

        mutating func convert(_ input: ArraySlice<Float>, into pcm: inout [Int16]) {
            for value in input {
                var width = 1.0
                let sample = value.isFinite ? Double(value) : 0
                // Average contributions over each 16 kHz output interval, keeping phase across drains.
                while width >= remaining {
                    integral += sample * remaining
                    let unit = max(-1, min(1, integral / step))
                    let scale = unit < 0 ? 32_768.0 : 32_767.0
                    pcm.append(Int16((unit * scale).rounded()))
                    width -= remaining
                    remaining = step
                    integral = 0
                }
                remaining -= width
                integral += sample * width
            }
        }
    }

    private struct Track {
        let writer: WavChunkWriter
        var feed: CaptureFeed?
        var resampler: Resampler?

        mutating func select(_ feed: CaptureFeed?) {
            self.feed = feed
            resampler = feed.map { Resampler(rate: $0.rate) }
        }

        mutating func drain(samples: inout [Float], pcm: inout [Int16],
                            now: ContinuousClock.Instant, untilEmpty: Bool = false) throws {
            if let feed {
                // Bound one timer tick even if a producer keeps refilling the ring.
                var budget = feed.ring.capacity
                while budget > 0 {
                    let count = samples.withUnsafeMutableBufferPointer {
                        feed.ring.read(into: $0.baseAddress!, count: min($0.count, budget))
                    }
                    if count == 0 { break }
                    pcm.removeAll(keepingCapacity: true)
                    resampler?.convert(samples.prefix(count), into: &pcm)
                    try pcm.withUnsafeBufferPointer { try writer.append($0, now: now) }
                    if !untilEmpty { budget -= count }
                }
            }
            try writer.flushIfDue(now: now)
        }
    }

    private let queue = DispatchQueue(label: "Listen audio writer", qos: .userInitiated)
    private let timer: any DispatchSourceTimer
    private var mic: Track
    private var system: Track?
    private var failure: (any Error)?
    private var samples = [Float](repeating: 0, count: 4_096)
    private var pcm: [Int16] = []

    init(paths: StoragePaths, id: MeetingID, micFeed: CaptureFeed, systemEnabled: Bool) throws {
        mic = Track(writer: try WavChunkWriter(paths: paths, id: id, track: .mic))
        mic.select(micFeed)
        if systemEnabled {
            system = Track(writer: try WavChunkWriter(paths: paths, id: id, track: .system))
        }
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.activate()
    }

    deinit { timer.cancel() }

    func setMicrophoneFeed(_ feed: CaptureFeed?) throws {
        try queue.sync {
            try mic.drain(samples: &samples, pcm: &pcm, now: .now, untilEmpty: true)
            mic.select(feed)
        }
    }

    func setSystemFeed(_ feed: CaptureFeed?) throws {
        try queue.sync {
            try system?.drain(samples: &samples, pcm: &pcm, now: .now)
            system?.select(feed)
        }
    }

    func checkFailure() throws {
        try queue.sync {
            if let failure { throw failure }
        }
    }

    func stop() throws {
        timer.cancel()
        try queue.sync {
            var firstError = failure
            do {
                try mic.drain(samples: &samples, pcm: &pcm, now: .now, untilEmpty: true)
                try system?.drain(samples: &samples, pcm: &pcm, now: .now, untilEmpty: true)
            } catch {
                firstError = firstError ?? error
            }
            do { try mic.writer.close() } catch { firstError = firstError ?? error }
            do { try system?.writer.close() } catch { firstError = firstError ?? error }
            if let firstError { throw firstError }
        }
    }

    private func tick() {
        guard failure == nil else { return }
        do {
            let now = ContinuousClock.now
            try mic.drain(samples: &samples, pcm: &pcm, now: now)
            try system?.drain(samples: &samples, pcm: &pcm, now: now)
        } catch {
            failure = error
        }
    }
}
