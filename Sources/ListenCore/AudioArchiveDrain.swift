import Dispatch
import Foundation
import Synchronization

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
        var speechGate: PCM16SpeechGate?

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
                    speechGate?.append(pcm)
                    try pcm.withUnsafeBufferPointer { try writer.append($0, now: now) }
                    if !untilEmpty { budget -= count }
                }
            }
            try writer.flushIfDue(now: now)
        }
    }

    private let queue = DispatchQueue(label: "Listen audio writer", qos: .userInitiated)
    private let timer: any DispatchSourceTimer
    let initialOffsets: [AudioTrack: Int]
    private var mic: Track
    private var system: Track?
    private var failure: (any Error)?
    private let hasFailed = Atomic<Bool>(false)
    private var samples = [Float](repeating: 0, count: 4_096)
    private var pcm: [Int16] = []

    convenience init(paths: StoragePaths, id: MeetingID, micFeed: CaptureFeed, systemEnabled: Bool,
                     appending: Bool, minimumStartSec: Double) throws {
        func openTrack(_ track: WavChunkWriter.Track) throws -> WavChunkWriter {
            do { return try WavChunkWriter(paths: paths, id: id, track: track, appending: appending) }
            catch let error as POSIXError where appending && error.code == .ENOENT {
                return try WavChunkWriter(paths: paths, id: id, track: track)
            }
        }
        let mic = try openTrack(.mic)
        let system = systemEnabled ? try openTrack(.system) : nil
        var start = 0
        if appending {
            let samples = (minimumStartSec * Double(WavChunkWriter.sampleRate)).rounded(.up)
            guard samples.isFinite, samples >= 0, samples <= Double((UInt32.max - 36) / 2) else {
                throw WavChunkWriter.WriterError.fileTooLarge
            }
            // Tracks start the new segment together, including when retention removed older audio.
            start = max(mic.existingDataBytes, system?.existingDataBytes ?? 0, Int(samples) * 2)
            try mic.padWithSilence(to: start)
            try system?.padWithSilence(to: start)
        }
        let offsets: [AudioTrack: Int] = systemEnabled ? [.mic: start, .system: start] : [.mic: start]
        self.init(micWriter: mic, micFeed: micFeed, systemWriter: system, initialOffsets: offsets)
    }

    init(micWriter: WavChunkWriter, micFeed: CaptureFeed, systemWriter: WavChunkWriter? = nil,
         detectSpeech: Bool = false, initialOffsets: [AudioTrack: Int] = [:]) {
        self.initialOffsets = initialOffsets
        mic = Track(writer: micWriter, speechGate: detectSpeech ? PCM16SpeechGate() : nil)
        mic.select(micFeed)
        if let systemWriter { system = Track(writer: systemWriter) }
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(350), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.activate()
    }

    deinit { timer.cancel() }

    func setMicrophoneFeed(_ feed: CaptureFeed?) throws {
        try queue.sync {
            let now = ContinuousClock.now
            try mic.drain(samples: &samples, pcm: &pcm, now: now)
            if let feed, system != nil {
                try system?.drain(samples: &samples, pcm: &pcm, now: now)
                if let peerBytes = system?.writer.writtenDataBytes {
                    let target = max(0, peerBytes - Self.bufferedOutputBytes(for: feed))
                    if target > mic.writer.writtenDataBytes {
                        try mic.writer.padWithSilence(to: target)
                    }
                }
            }
            mic.select(feed)
        }
    }

    func setSystemFeed(_ feed: CaptureFeed?) throws {
        try queue.sync {
            let now = ContinuousClock.now
            try system?.drain(samples: &samples, pcm: &pcm, now: now)
            if let feed, let system {
                try mic.drain(samples: &samples, pcm: &pcm, now: now)
                let target = max(0, mic.writer.writtenDataBytes - Self.bufferedOutputBytes(for: feed))
                if target > system.writer.writtenDataBytes {
                    try system.writer.padWithSilence(to: target)
                }
            }
            system?.select(feed)
        }
    }

    private static func bufferedOutputBytes(for feed: CaptureFeed) -> Int {
        let samples = feed.ring.availableReadCount
        guard samples > 0, feed.rate > 0 else { return 0 }
        let outSamples = Int((Double(samples) * Double(WavChunkWriter.sampleRate) / feed.rate).rounded(.down))
        return max(0, outSamples) * 2
    }

    func checkFailure() throws {
        guard hasFailed.load(ordering: .acquiring) else { return }
        try queue.sync {
            if let failure { throw failure }
        }
    }

    @discardableResult
    func stop() throws -> Bool {
        timer.cancel()
        return try queue.sync {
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
            return mic.speechGate?.hasSpeech ?? false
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
            hasFailed.store(true, ordering: .releasing)
        }
    }
}
