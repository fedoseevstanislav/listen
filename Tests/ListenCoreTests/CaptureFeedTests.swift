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
    func captureMetersUseConfiguredPeakWeight() {
        let feed = CaptureFeed(rate: 16_000)
        var samples = [Float](repeating: 0, count: 100)
        samples[0] = 1

        var defaultMeter = AudioMeterLevel()
        _ = samples.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        #expect(defaultMeter.update(from: feed) == Double(Float(0.6)).squareRoot())

        var dictationMeter = AudioMeterLevel(decay: 0.0, peakWeight: 0.15)
        _ = samples.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        #expect(dictationMeter.update(from: feed) == Double(Float(0.15)).squareRoot())
        #expect(dictationMeter.update(from: feed) == 0)
    }

    @Test
    func quietRoomRemainsAtZero() {
        let zeros = [Double](repeating: 0, count: 9)
        for db in [-55.0, -60.0] {
            var meter = VoiceWaveMeter()
            let quiet = meterLevel(db: db)
            for _ in 0..<30 {
                let bars = meter.push(meterLevel: quiet)
                #expect(bars == zeros)
                #expect(meter.currentLevel == 0)
            }
        }
    }

    @Test
    func steadyAmbientNoiseSettlesWithinTenTicks() {
        var meter = VoiceWaveMeter(barCount: 7)
        let ambient = meterLevel(db: -42)
        meter.push(meterLevel: ambient)
        #expect(meter.currentLevel > 0)

        for _ in 1..<10 {
            meter.push(meterLevel: ambient)
        }
        #expect(meter.currentLevel == 0)
        #expect(meter.bars == Array(repeating: 0, count: 7))
    }

    @Test
    func softAndNormalSpeechBreakThroughWithoutRaisingTheFloor() {
        var meter = VoiceWaveMeter()
        let soft = meterLevel(db: -36)
        let bars = meter.push(meterLevel: soft)
        let onset = meter.currentLevel
        #expect(bars.last == onset)
        #expect(onset > 0.30 && onset < 0.50)
        #expect(abs(onset - pow(8.0 / 28.0, 0.80)) < 0.000_001)

        for _ in 0..<30 {
            meter.push(meterLevel: soft)
            #expect(meter.currentLevel == onset)
        }

        meter.push(meterLevel: meterLevel(db: -28))
        #expect((0.55..<0.75).contains(meter.currentLevel))
        meter.push(meterLevel: meterLevel(db: -18))
        #expect((0.85..<1.0).contains(meter.currentLevel))
        meter.push(meterLevel: meterLevel(db: -14))
        #expect(meter.currentLevel == 1)
    }

    @Test
    func speechPulseRollsFromNewestToOldestThenExits() {
        var meter = VoiceWaveMeter()
        meter.push(meterLevel: meterLevel(db: -28))
        let pulse = meter.currentLevel
        let quiet = meterLevel(db: -55)
        let zeros = [Double](repeating: 0, count: 9)
        #expect(pulse > 0)
        for index in zeros.indices.reversed() {
            var expected = zeros
            expected[index] = pulse
            #expect(meter.bars == expected)
            meter.push(meterLevel: quiet)
            #expect(meter.currentLevel == 0)
        }
        #expect(meter.bars == zeros)
    }

    @Test
    func invalidInputsBecomeZeroAndFiniteInputsClampInASingleSlot() {
        var meter = VoiceWaveMeter(barCount: 0)
        #expect(meter.bars == [0])
        for invalid in [Double.nan, .infinity, -.infinity, -1] {
            let loud = meter.push(meterLevel: 2)
            #expect(loud == [1])
            let quiet = meter.push(meterLevel: invalid)
            #expect(quiet == [0])
            #expect(meter.currentLevel == 0)
        }
    }

    @Test
    func resetClearsHistoryAndRestoresTheDefaultFloor() {
        var meter = VoiceWaveMeter(barCount: 7)
        let ambient = meterLevel(db: -42)
        let speech = meterLevel(db: -28)
        meter.push(meterLevel: speech)
        let initialSpeechLevel = meter.currentLevel
        for _ in 0..<10 {
            meter.push(meterLevel: ambient)
        }
        meter.push(meterLevel: speech)
        #expect(meter.currentLevel > 0 && meter.currentLevel < initialSpeechLevel)

        meter.reset()
        #expect(meter.bars == Array(repeating: 0, count: 7))
        #expect(meter.currentLevel == 0)
        meter.push(meterLevel: speech)
        #expect(meter.currentLevel == initialSpeechLevel)
    }

    private func meterLevel(db: Double) -> Double {
        pow(10, db / 20).squareRoot()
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

    @Test
    func microphoneStallWatchdogDetectsSilentStallsAndResetsAcrossPauseAndRebuild() {
        let start = ContinuousClock.now
        var watchdog = MicrophoneStallWatchdog(stallTimeout: .seconds(3))
        watchdog.reset(callbacks: 0, now: start)

        // Advancing callback counts never trigger a stall even across long intervals.
        let active1 = watchdog.isStalled(callbacks: 1, paused: false, now: start + .seconds(2))
        let active2 = watchdog.isStalled(callbacks: 2, paused: false, now: start + .seconds(4))
        #expect(!active1)
        #expect(!active2)

        // Pausing resets the stall timer so unpausing does not immediately trigger.
        let whilePaused = watchdog.isStalled(callbacks: 2, paused: true, now: start + .seconds(10))
        let rightAfterResume = watchdog.isStalled(callbacks: 2, paused: false, now: start + .seconds(12))
        #expect(!whilePaused)
        #expect(!rightAfterResume)

        // Stalled callbacks for >= 3 seconds while unpaused trigger recovery.
        let stalledAfterThreeSeconds = watchdog.isStalled(callbacks: 2, paused: false, now: start + .seconds(13))
        #expect(stalledAfterThreeSeconds)

        // Reset after rebuild clears the stall state.
        watchdog.reset(callbacks: 0, now: start + .seconds(13))
        let rebuildingBeforeTimeout = watchdog.isStalled(callbacks: 0, paused: false, now: start + .seconds(15))
        let stalledAgain = watchdog.isStalled(callbacks: 0, paused: false, now: start + .seconds(16))
        #expect(!rebuildingBeforeTimeout)
        #expect(stalledAgain)
    }

    @Test
    func microphoneRecoveryPolicyBacksOffWithoutAbortingCapture() {
        let start = ContinuousClock.now
        var policy = MicrophoneRecoveryPolicy()
        #expect(!policy.isRecovering)
        #expect(!policy.shouldAttempt(at: start))

        policy.beginRecovery()
        #expect(policy.isRecovering)
        #expect(policy.shouldAttempt(at: start))

        // First 10 failures back off by 500 ms.
        var clock = start
        for attempt in 1...MicrophoneRecoveryPolicy.fastRetryAttempts {
            policy.recordFailure(at: clock)
            #expect(policy.attempts == attempt)
            #expect(!policy.shouldAttempt(at: clock + .milliseconds(499)))
            #expect(policy.shouldAttempt(at: clock + .milliseconds(500)))
            clock = clock + .milliseconds(500)
        }

        // Subsequent failures back off by 2 s and continue retrying indefinitely past 5 seconds.
        policy.recordFailure(at: clock)
        #expect(policy.attempts == MicrophoneRecoveryPolicy.fastRetryAttempts + 1)
        #expect(!policy.shouldAttempt(at: clock + .milliseconds(1_999)))
        #expect(policy.shouldAttempt(at: clock + .seconds(2)))
        #expect(policy.shouldAttempt(at: clock + .seconds(60)))

        // A new input-device change during backoff resets the retry timer for an immediate attempt.
        policy.beginRecovery()
        #expect(policy.attempts == 0)
        #expect(policy.shouldAttempt(at: clock + .milliseconds(10)))

        policy.reset()
        #expect(!policy.isRecovering)
        #expect(policy.attempts == 0)
    }

    @Test
    func reconnectingMicOrSystemFeedPadsSilenceToStayAlignedWithPeerTrack() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let mic1 = CaptureFeed(rate: 16_000)
        let system1 = CaptureFeed(rate: 16_000)
        let drain = try AudioArchiveDrain(paths: paths, id: id, micFeed: mic1, systemEnabled: true,
                                          appending: false, minimumStartSec: 0)
        try drain.setSystemFeed(system1)

        let intro = [Float](repeating: 0.25, count: 160)
        let gap = [Float](repeating: 0.5, count: 480)
        let resumed = [Float](repeating: -0.25, count: 320)

        for feed in [mic1, system1] {
            _ = intro.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
        }
        // Detach mic while system continues capturing.
        try drain.setMicrophoneFeed(nil)
        _ = gap.withUnsafeBufferPointer { system1.write(from: $0.baseAddress!, count: $0.count) }

        // Reconnect mic with 100 samples already pre-buffered -> mic.wav must only pad 380 silent samples
        // so that after draining those 100 pre-buffered samples, mic.wav and sys.wav stay sample-aligned.
        let prebuffered = [Float](repeating: 0.75, count: 100)
        let mic2 = CaptureFeed(rate: 16_000)
        _ = prebuffered.withUnsafeBufferPointer { mic2.write(from: $0.baseAddress!, count: $0.count) }
        try drain.setMicrophoneFeed(mic2)
        _ = resumed.withUnsafeBufferPointer { mic2.write(from: $0.baseAddress!, count: $0.count) }
        _ = resumed.withUnsafeBufferPointer { system1.write(from: $0.baseAddress!, count: $0.count) }

        // Now detach system while mic continues capturing, then reconnect system with 100 pre-buffered samples.
        try drain.setSystemFeed(nil)
        _ = gap.withUnsafeBufferPointer { mic2.write(from: $0.baseAddress!, count: $0.count) }
        let system2 = CaptureFeed(rate: 16_000)
        _ = prebuffered.withUnsafeBufferPointer { system2.write(from: $0.baseAddress!, count: $0.count) }
        try drain.setSystemFeed(system2)
        _ = intro.withUnsafeBufferPointer { mic2.write(from: $0.baseAddress!, count: $0.count) }
        _ = intro.withUnsafeBufferPointer { system2.write(from: $0.baseAddress!, count: $0.count) }

        try drain.stop()

        let micURL = paths.audioDirectory(id: id).appendingPathComponent(WavChunkWriter.Track.mic.rawValue)
        let sysURL = paths.audioDirectory(id: id).appendingPathComponent(WavChunkWriter.Track.system.rawValue)
        let micSamples = try Data(contentsOf: micURL).dropFirst(WavChunkWriter.headerByteCount).withUnsafeBytes {
            Array($0.bindMemory(to: Int16.self))
        }
        let sysSamples = try Data(contentsOf: sysURL).dropFirst(WavChunkWriter.headerByteCount).withUnsafeBytes {
            Array($0.bindMemory(to: Int16.self))
        }

        let expectedMic = Array(repeating: Int16(8_192), count: 160)
            + Array(repeating: Int16(0), count: 380)
            + Array(repeating: Int16(24_575), count: 100)
            + Array(repeating: Int16(-8_192), count: 320)
            + Array(repeating: Int16(16_384), count: 480)
            + Array(repeating: Int16(8_192), count: 160)
        let expectedSys = Array(repeating: Int16(8_192), count: 160)
            + Array(repeating: Int16(16_384), count: 480)
            + Array(repeating: Int16(-8_192), count: 320)
            + Array(repeating: Int16(0), count: 380)
            + Array(repeating: Int16(24_575), count: 100)
            + Array(repeating: Int16(8_192), count: 160)

        #expect(micSamples.count == 1_600)
        #expect(sysSamples.count == 1_600)
        #expect(micSamples == expectedMic)
        #expect(sysSamples == expectedSys)
    }
}
