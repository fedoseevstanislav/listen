@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Dispatch
import Foundation
@preconcurrency import ScreenCaptureKit
import Synchronization

public enum AudioCaptureError: Error, Equatable, Sendable {
    case alreadyRecording
    case microphoneDenied
    case microphoneStopped
    case unsupportedFormat
    case noScreen
}

private final class MicrophoneConfiguration: Sendable {
    let changed = Atomic<Bool>(false)
}

final class MicrophoneSource {
    private let engine = AVAudioEngine()
    private let configuration = MicrophoneConfiguration()
    private var observer: (any NSObjectProtocol)?
    let feed: CaptureFeed

    init(pause: CapturePause? = nil) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              format.channelCount > 0, (8_000...384_000).contains(format.sampleRate) else {
            throw AudioCaptureError.unsupportedFormat
        }
        let feed = CaptureFeed(rate: format.sampleRate, pause: pause)
        self.feed = feed
        input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            feed.write(from: channels[0], count: Int(buffer.frameLength))
        }
    }

    var needsRestart: Bool { configuration.changed.load(ordering: .acquiring) || !engine.isRunning }

    func start() throws {
        try engine.start()
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [configuration] _ in
            configuration.changed.store(true, ordering: .releasing)
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }
}

private final class ScreenAudioSink: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let feed: CaptureFeed
    let pause: CapturePause
    let failed = Atomic<Bool>(false)
    let accepting = Atomic<Bool>(true)

    init(pause: CapturePause) {
        self.pause = pause
        feed = CaptureFeed(rate: 48_000, pause: pause)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        failed.store(true, ordering: .releasing)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio, !pause.isPaused, sampleBuffer.isValid,
              accepting.load(ordering: .acquiring) else { return }
        do {
            try sampleBuffer.withAudioBufferList { buffers, _ in
                guard let buffer = buffers.first, let data = buffer.mData, buffer.mNumberChannels == 1 else {
                    failed.store(true, ordering: .releasing)
                    return
                }
                feed.write(from: data.assumingMemoryBound(to: Float.self),
                           count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
            }
        } catch {
            failed.store(true, ordering: .releasing)
        }
    }
}

private final class ScreenAudioSource: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Listen ScreenCaptureKit audio")
    private let stream: SCStream
    private let sink: ScreenAudioSink

    var feed: CaptureFeed { sink.feed }
    var failed: Bool { sink.failed.load(ordering: .acquiring) }

    init(display: SCDisplay, pause: CapturePause) throws {
        let sink = ScreenAudioSink(pause: pause)
        self.sink = sink
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        configuration.excludesCurrentProcessAudio = true
        let filter = SCContentFilter(display: display, excludingWindows: [])
        stream = SCStream(filter: filter, configuration: configuration, delegate: sink)
        try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: queue)
    }

    static func start(pause: CapturePause) async throws -> ScreenAudioSource {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else {
            throw AudioCaptureError.noScreen
        }
        let source = try ScreenAudioSource(display: display, pause: pause)
        try await source.stream.startCapture()
        return source
    }

    func deactivate() {
        sink.accepting.store(false, ordering: .releasing)
        queue.sync {}
    }

    func stop() async {
        deactivate()
        try? stream.removeStreamOutput(sink, type: .audio)
        try? await stream.stopCapture()
    }
}

public actor AudioCaptureEngine {
    public private(set) var machine = CaptureStateMachine()
    private var paths: StoragePaths
    private var session: MeetingID?
    private let pause = CapturePause()
    private var micMeter = AudioMeterLevel(decay: 0.20, peakWeight: 0.15)
    private var systemMeter = AudioMeterLevel(decay: 0.20, peakWeight: 0.15)
    private var mic: MicrophoneSource?
    private var tap: ProcessTap?
    private var screen: ScreenAudioSource?
    private var outputMonitor: OutputDeviceMonitor?
    private var drain: AudioArchiveDrain?
    private var polling: Task<Void, Never>?
    private var captureFailure: (any Error)?
    private var stopWaiters: [CheckedContinuation<MeetingStatus, any Error>] = []
    private var expectsSystemAudio = false
    private var systemEnabled = false
    private var starting = false
    private var micRecoveryDeadline: ContinuousClock.Instant?
    private var micRetryAt: ContinuousClock.Instant?
    private var triggers = MeetingTriggerCoordinator()

    public init(paths: StoragePaths) {
        self.paths = paths
    }

    deinit { polling?.cancel() }

    public func configureStorage(_ paths: StoragePaths) {
        guard session == nil, !starting else { return }
        self.paths = paths
    }

    public func setSystemAudioExpected(_ expected: Bool) {
        expectsSystemAudio = expected
    }

    public func takeRecordingLevels(for id: MeetingID) -> (mic: Double, system: Double)? {
        guard session == id else { return nil }
        guard !pause.isPaused else { return (0, 0) }
        return (micMeter.update(from: mic?.feed),
                systemMeter.update(from: tap?.feed ?? screen?.feed))
    }

    public func setPaused(_ paused: Bool, for id: MeetingID) -> ContinuousClock.Instant? {
        guard session == id, !starting else { return nil }
        if paused { pause.set(true) }
        let transition = ContinuousClock.now
        _ = mic?.feed.takeLevels()
        _ = (tap?.feed ?? screen?.feed)?.takeLevels()
        micMeter = AudioMeterLevel(decay: 0.20, peakWeight: 0.15)
        systemMeter = AudioMeterLevel(decay: 0.20, peakWeight: 0.15)
        if paused {
            _ = tap?.silenceWatchdogFired(expectsSystemAudio: false, now: transition)
            return transition
        }
        pause.set(false)
        return .now
    }

    public func updateTriggers(events: [CalendarEvent], callActive: Bool, at date: Date = Date()) -> MeetingPrompt? {
        triggers.update(events: events, callActive: callActive, machine: &machine, at: date)
    }

    public var hasHandledCall: Bool { triggers.handledCall }

    public func dismissPrompt() {
        triggers.dismiss(machine: &machine)
    }

    @discardableResult
    public func start(id: MeetingID, mode: CaptureMode = .onlineSolo,
                      appending: Bool = false, minimumStartSec: Double = 0)
        async throws -> (initialOffsets: [AudioTrack: Int], startedAt: ContinuousClock.Instant) {
        guard (machine.state == .idle || machine.state == .armed), !starting else {
            throw AudioCaptureError.alreadyRecording
        }
        starting = true
        defer { starting = false }
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw AudioCaptureError.microphoneDenied }

        pause.set(false)
        let microphone = try MicrophoneSource(pause: pause)
        let systemEnabled = mode.permits(.system)
        let writer = try AudioArchiveDrain(paths: paths, id: id, micFeed: microphone.feed,
                                           systemEnabled: systemEnabled, appending: appending,
                                           minimumStartSec: minimumStartSec)
        try microphone.start()
        let startedAt = ContinuousClock.now
        self.systemEnabled = systemEnabled
        setSystemAudioExpected(systemEnabled)
        session = id
        captureFailure = nil
        mic = microphone
        drain = writer

        do {
            try await startSystemAudio(enabled: systemEnabled, writer: writer, id: id)
        } catch {
            if machine.state == .idle || machine.state == .armed { beginCapture(using: .unavailable) }
            machine.handle(.micFatalError)
            _ = try? await finishCapture(error: error)
            throw error
        }
        guard session == id else { throw captureFailure ?? AudioCaptureError.microphoneStopped }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                guard let self else { break }
                await self.poll(id: id)
            }
        }
        return (writer.initialOffsets, startedAt)
    }

    private func startSystemAudio(enabled: Bool, writer: AudioArchiveDrain, id: MeetingID) async throws {
        if enabled {
            outputMonitor = try? OutputDeviceMonitor()
            if let source = try? ProcessTap(pause: pause) {
                tap = source
                try writer.setSystemFeed(source.feed)
                beginCapture(using: .tap)
            } else if CGPreflightScreenCaptureAccess() {
                beginCapture(using: .screenCaptureKit)
                try await startScreen(for: id)
            } else {
                beginCapture(using: .unavailable)
            }
        } else {
            beginCapture(using: .unavailable)
        }
    }

    private func beginCapture(using source: CaptureStateMachine.SystemSource) {
        if machine.state == .armed {
            triggers.approve(source, machine: &machine)
        } else {
            machine.handle(.manualStart(source))
        }
    }

    @discardableResult
    public func stop() async throws -> MeetingStatus {
        if machine.state == .finalizing {
            // A capture failure may already be closing the screen stream.
            return try await withCheckedThrowingContinuation { stopWaiters.append($0) }
        }
        if let captureFailure { throw captureFailure }
        guard machine.handle(.stop) else { return machine.completion ?? .failed }
        return try await finishCapture(error: nil)
    }

    private func poll(id: MeetingID) async {
        guard session == id else { return }
        do {
            try drain?.checkFailure()
            try repairMicrophoneIfNeeded()
            guard systemEnabled else { return }
            let outputChanged = outputMonitor?.consumeChange() ?? false
            let now = CaptureStateMachineClock.now
            switch machine.state {
            case .recordingTap:
                if outputChanged || tap?.clockRateChanged() == true {
                    machine.handle(.outputChanged, at: now)
                } else if !pause.isPaused,
                          tap?.silenceWatchdogFired(expectsSystemAudio: expectsSystemAudio, now: .now) == true {
                    machine.handle(.silenceWatchdog, at: now)
                }
                if machine.state == .reconnectingTap {
                    tap = nil
                    try drain?.setSystemFeed(nil)
                    try await reconnect(id: id)
                }
            case .reconnectingTap:
                try await reconnect(id: id)
            case .recordingSCKit:
                if !CGPreflightScreenCaptureAccess() || screen?.failed == true {
                    machine.handle(CGPreflightScreenCaptureAccess() ? .screenStreamFailed : .screenPermissionRevoked)
                    let previous = screen
                    screen = nil
                    previous?.deactivate()
                    try drain?.setSystemFeed(nil)
                    await previous?.stop()
                } else if outputChanged, let restored = try? ProcessTap(pause: pause) {
                    let previous = screen
                    screen = nil
                    previous?.deactivate()
                    try drain?.setSystemFeed(restored.feed)
                    tap = restored
                    machine.handle(.tapRestored)
                    await previous?.stop()
                }
            case .idle, .armed, .degradedMicOnly, .finalizing: break
            }
        } catch {
            guard session == id, machine.handle(.micFatalError) else { return }
            _ = try? await finishCapture(error: error)
        }
    }

    private func repairMicrophoneIfNeeded() throws {
        if let mic, !mic.needsRestart { return }
        let now = ContinuousClock.now
        if micRecoveryDeadline == nil {
            micRecoveryDeadline = now.advanced(by: .seconds(5))
            mic = nil
            try drain?.setMicrophoneFeed(nil)
        }
        if let deadline = micRecoveryDeadline, now >= deadline {
            throw AudioCaptureError.microphoneStopped
        }
        if let retryAt = micRetryAt, now < retryAt { return }
        do {
            let replacement = try MicrophoneSource(pause: pause)
            try replacement.start()
            mic = replacement
        } catch {
            micRetryAt = now.advanced(by: .milliseconds(500))
            return
        }
        try drain?.setMicrophoneFeed(mic?.feed)
        micRecoveryDeadline = nil
        micRetryAt = nil
    }

    private func reconnect(id: MeetingID) async throws {
        let now = CaptureStateMachineClock.now
        if machine.handle(.retryTap, at: now),
           let restored = try? ProcessTap(pause: pause),
           machine.handle(.tapRebuilt, at: CaptureStateMachineClock.now) {
            try drain?.setSystemFeed(restored.feed)
            tap = restored
            return
        }
        let allowed = CGPreflightScreenCaptureAccess()
        if machine.handle(.tapFailed(screenRecordingAllowed: allowed), at: CaptureStateMachineClock.now), allowed {
            try await startScreen(for: id)
        }
    }

    private func startScreen(for id: MeetingID) async throws {
        let source: ScreenAudioSource
        do {
            source = try await ScreenAudioSource.start(pause: pause)
        } catch {
            if session == id { machine.handle(.screenStreamFailed) }
            return
        }
        guard session == id, machine.state == .recordingSCKit else {
            await source.stop()
            return
        }
        screen = source
        try drain?.setSystemFeed(source.feed)
    }

    private func finishCapture(error: (any Error)?) async throws -> MeetingStatus {
        session = nil
        micMeter = AudioMeterLevel(decay: 0.20, peakWeight: 0.15)
        systemMeter = AudioMeterLevel(decay: 0.20, peakWeight: 0.15)
        polling?.cancel()
        polling = nil
        outputMonitor = nil
        tap = nil
        mic = nil
        micRecoveryDeadline = nil
        micRetryAt = nil
        setSystemAudioExpected(false)
        let previous = screen
        screen = nil
        previous?.deactivate()
        var failure = error
        do { try drain?.stop() } catch { failure = failure ?? error }
        drain = nil
        await previous?.stop()
        captureFailure = failure
        let status: MeetingStatus = failure == nil ? .final : .failed
        machine.handle(.finished(status))
        let result: Result<MeetingStatus, any Error> = if let failure { .failure(failure) } else { .success(status) }
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
        return try result.get()
    }
}

private enum CaptureStateMachineClock {
    // Reconnect deadlines use monotonic uptime so wall-clock adjustments cannot extend the budget.
    static var now: Date { Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime) }
}
