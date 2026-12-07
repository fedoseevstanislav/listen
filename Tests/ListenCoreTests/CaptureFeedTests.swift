import Foundation
import Testing
@testable import ListenCore

@Suite
struct CaptureFeedTests {
    @Test
    func writesNormalizedRMSAndPeakWithoutChangingArchiveSamples() {
        let feed = CaptureFeed(rate: 16_000)
        let samples: [Float] = [0, -0.5, 0.5, 0]
        _ = samples.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        let levels = feed.takeLevels()
        #expect(abs(levels.rms - Float(0.125).squareRoot()) < 0.000_001)
        #expect(levels.peak == 0.5)

        var captured = [Float](repeating: 0, count: samples.count)
        let count = captured.withUnsafeMutableBufferPointer { feed.ring.read(into: $0.baseAddress!, count: $0.count) }
        #expect(count == samples.count)
        #expect(captured == samples)
    }

    @Test
    func meterRetainsBurstsUntilReadAndDecaysOnSilence() {
        let feed = CaptureFeed(rate: 48_000)
        let samples: [Float] = [-2, 2, .infinity, .nan]
        let silence: [Float] = [0, 0, 0, 0]
        _ = samples.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        _ = silence.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        let active = feed.takeLevels()
        #expect(abs(active.rms - Float(0.5).squareRoot()) < 0.000_001)
        #expect(active.peak == 1)
        let silent = feed.takeLevels()
        #expect(silent.rms == 0)
        #expect(silent.peak == 0)

        var meter = AudioMeterLevel()
        _ = samples.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        let onset = meter.update(from: feed)
        #expect(onset > 0 && onset <= 1)
        _ = silence.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        let release = meter.update(from: feed)
        #expect(release == onset * 0.65)
        #expect(release > 0 && release < onset)
        for _ in 0..<15 { _ = meter.update(from: feed) }
        #expect(meter.update(from: feed) == 0)
    }

    @Test
    func dictationMeterReachesNoiseFloorOnExpectedSilentPoll() {
        let feed = CaptureFeed(rate: 16_000)
        for (onset, silentPolls) in [(0.38, 4), (1.0, 5)] {
            var meter = AudioMeterLevel(decay: 0.50)
            let samples = [Float(onset * onset)]
            _ = samples.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
            #expect(abs(meter.update(from: feed) - onset) < 0.000_001)
            for _ in 1..<silentPolls {
                #expect(meter.update(from: feed) > 0.04)
            }
            #expect(meter.update(from: feed) <= 0.04)
        }
    }

    @Test
    func inactiveEngineHasNoMeterTick() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let engine = AudioCaptureEngine(paths: try fixture.make())
        let id = MeetingID()
        #expect(await engine.takeRecordingLevels(for: id) == nil)
        #expect(await engine.setPaused(true, for: id) == nil)
        #expect(await engine.setPaused(false, for: id) == nil)
    }

    @Test
    func sharedPauseDropsSamplesAndLevelsFromBothTracks() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let pause = CapturePause()
        let mic = CaptureFeed(rate: 16_000, pause: pause)
        let system = CaptureFeed(rate: 16_000, pause: pause)
        let drain = try AudioArchiveDrain(paths: paths, id: id, micFeed: mic, systemEnabled: true,
                                          appending: false, minimumStartSec: 0)
        try drain.setSystemFeed(system)

        let before = [Float](repeating: 0.5, count: 320)
        let after = [Float](repeating: -0.5, count: 480)
        for feed in [mic, system] {
            #expect(before.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) } == 0.5)
        }
        pause.set(true)
        for feed in [mic, system] {
            #expect(after.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) } == 0)
            let levels = feed.takeLevels()
            #expect(levels.rms == 0)
            #expect(levels.peak == 0)
        }
        pause.set(false)
        for feed in [mic, system] {
            #expect(feed.takeLevels().peak == 0)
            #expect(after.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) } == 0.5)
        }
        try drain.stop()

        for track in WavChunkWriter.Track.allCases {
            let url = paths.audioDirectory(id: id).appendingPathComponent(track.rawValue)
            let bytes = try Data(contentsOf: url)
            let samples = bytes.dropFirst(WavChunkWriter.headerByteCount).withUnsafeBytes {
                Array($0.bindMemory(to: Int16.self))
            }
            #expect(bytes.prefix(44) == WavChunkWriter.header(dataBytes: 1_600))
            #expect(samples == Array(repeating: 16_384, count: 320) + Array(repeating: -16_384, count: 480))
        }
    }
}
