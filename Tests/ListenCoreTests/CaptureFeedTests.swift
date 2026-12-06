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
        #expect(release > 0 && release < onset)
        for _ in 0..<15 { _ = meter.update(from: feed) }
        #expect(meter.update(from: feed) == 0)
    }

    @Test
    func inactiveEngineHasNoMeterTick() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let engine = AudioCaptureEngine(paths: try fixture.make())
        #expect(await engine.takeRecordingLevels(for: MeetingID()) == nil)
    }
}
