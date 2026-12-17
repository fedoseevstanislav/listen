import CoreAudio
import AudioToolbox
import Foundation
import Synchronization

struct CoreAudioStatusError: Error, Sendable {
    let status: OSStatus

    static func check(_ status: OSStatus) throws {
        if status != noErr { throw Self(status: status) }
    }
}

private final class PropertyChangeFlag: Sendable {
    let changed = Atomic<Bool>(false)
}

private let audioDevicePropertyChanged: AudioObjectPropertyListenerProc = { _, _, _, context in
    if let context {
        Unmanaged<PropertyChangeFlag>.fromOpaque(context).takeUnretainedValue()
            .changed.store(true, ordering: .releasing)
    }
    return noErr
}

final class AudioDeviceMonitor {
    private struct Listener {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let context: UnsafeMutableRawPointer

        init(object: AudioObjectID, selector: AudioObjectPropertySelector, flag: PropertyChangeFlag) throws {
            var address = Self.address(selector)
            context = Unmanaged.passRetained(flag).toOpaque()
            let status = AudioObjectAddPropertyListener(object, &address, audioDevicePropertyChanged, context)
            if status != noErr {
                Unmanaged<PropertyChangeFlag>.fromOpaque(context).release()
                throw CoreAudioStatusError(status: status)
            }
            self.object = object
            self.selector = selector
        }

        func remove() {
            var address = Self.address(selector)
            let status = AudioObjectRemovePropertyListener(object, &address, audioDevicePropertyChanged, context)
            // Only release when CoreAudio confirms removal or the object is gone; releasing otherwise risks use-after-free.
            if status == noErr || status == kAudioHardwareBadObjectError {
                Unmanaged<PropertyChangeFlag>.fromOpaque(context).release()
            }
        }

        static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        }
    }

    private let flag = PropertyChangeFlag()
    private let defaultDeviceSelector: AudioObjectPropertySelector
    private let defaultDevice: Listener
    private var nominalRate: Listener?

    init(defaultDeviceSelector: AudioObjectPropertySelector) throws {
        self.defaultDeviceSelector = defaultDeviceSelector
        defaultDevice = try Listener(object: AudioObjectID(kAudioObjectSystemObject),
                                     selector: defaultDeviceSelector, flag: flag)
        refresh()
    }

    static func defaultOutput() throws -> AudioDeviceMonitor {
        try AudioDeviceMonitor(defaultDeviceSelector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    static func defaultInput() throws -> AudioDeviceMonitor {
        try AudioDeviceMonitor(defaultDeviceSelector: kAudioHardwarePropertyDefaultInputDevice)
    }

    deinit {
        nominalRate?.remove()
        defaultDevice.remove()
    }

    func consumeChange() -> Bool {
        guard flag.changed.exchange(false, ordering: .acquiring) else { return false }
        refresh()
        return true
    }

    private func refresh() {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = Listener.address(defaultDeviceSelector)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            nominalRate?.remove()
            nominalRate = nil
            return
        }
        if nominalRate?.object != device {
            nominalRate?.remove()
            nominalRate = try? Listener(object: device, selector: kAudioDevicePropertyNominalSampleRate, flag: flag)
        }
    }
}

private final class TapInput: Sendable {
    let feed: CaptureFeed
    let nonSilentBuffers = Atomic<UInt64>(0)
    let timestampGeneration = Atomic<UInt64>(0)
    let hostTime = Atomic<UInt64>(0)
    let sampleTime = Atomic<UInt64>(0)

    init(rate: Double, pause: CapturePause) { feed = CaptureFeed(rate: rate, pause: pause) }
}

private let listenTapIOProc: AudioDeviceIOProc = { _, _, input, inputTime, _, _, context in
    guard let context, input.pointee.mNumberBuffers > 0 else { return noErr }
    let state = Unmanaged<TapInput>.fromOpaque(context).takeUnretainedValue()
    let buffer = input.pointee.mBuffers
    guard let data = buffer.mData, buffer.mNumberChannels == 1 else { return noErr }
    let samples = UnsafePointer(data.assumingMemoryBound(to: Float.self))
    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
    if state.feed.write(from: samples, count: count) > 0 {
        state.nonSilentBuffers.wrappingAdd(1, ordering: .relaxed)
    }

    let time = inputTime.pointee
    if time.mFlags.contains(.hostTimeValid), time.mFlags.contains(.sampleTimeValid) {
        state.timestampGeneration.wrappingAdd(1, ordering: .sequentiallyConsistent)
        state.hostTime.store(time.mHostTime, ordering: .sequentiallyConsistent)
        state.sampleTime.store(time.mSampleTime.bitPattern, ordering: .sequentiallyConsistent)
        state.timestampGeneration.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }
    return noErr
}

final class ProcessTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var input: TapInput?
    private var running = false
    private var previousClock: (host: UInt64, sample: Double)?
    private var observedNonSilentBuffers: UInt64 = 0
    private var silenceBegan: ContinuousClock.Instant?

    var feed: CaptureFeed {
        // A successful initializer sets the callback context before starting the device.
        input!.feed
    }

    init(pause: CapturePause) throws {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        description.name = "Listen system audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        do {
            try CoreAudioStatusError.check(AudioHardwareCreateProcessTap(description, &tap))
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            try CoreAudioStatusError.check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format))
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32, format.mBytesPerFrame == 4,
                  format.mChannelsPerFrame == 1, format.mSampleRate.isFinite,
                  (8_000...384_000).contains(format.mSampleRate) else {
                throw AudioCaptureError.unsupportedFormat
            }
            let source = TapInput(rate: format.mSampleRate, pause: pause)
            input = source
            let configuration: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Listen system input",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true],
                ],
            ]
            try CoreAudioStatusError.check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &aggregate))
            try CoreAudioStatusError.check(AudioDeviceCreateIOProcID(
                aggregate, listenTapIOProc, Unmanaged.passUnretained(source).toOpaque(), &ioProc
            ))
            guard let ioProc else { throw AudioCaptureError.unsupportedFormat }
            try CoreAudioStatusError.check(AudioDeviceStart(aggregate, ioProc))
            running = true
        } catch {
            tearDown()
            throw error
        }
    }

    deinit { tearDown() }

    func clockRateChanged() -> Bool {
        guard let input else { return false }
        let first = input.timestampGeneration.load(ordering: .sequentiallyConsistent)
        let host = input.hostTime.load(ordering: .sequentiallyConsistent)
        let sample = Double(bitPattern: input.sampleTime.load(ordering: .sequentiallyConsistent))
        let last = input.timestampGeneration.load(ordering: .sequentiallyConsistent)
        guard first == last, first.isMultiple(of: 2), host > 0 else { return false }
        guard let previousClock, host >= previousClock.host else {
            previousClock = (host, sample)
            return false
        }
        let elapsed = Double(AudioConvertHostTimeToNanos(host - previousClock.host)) / 1_000_000_000
        guard elapsed >= 0.5 else { return false }
        self.previousClock = (host, sample)
        let measuredRate = (sample - previousClock.sample) / elapsed
        return abs(measuredRate - input.feed.rate) > input.feed.rate * 0.05
    }

    func silenceWatchdogFired(expectsSystemAudio: Bool, now: ContinuousClock.Instant) -> Bool {
        guard let input else { return false }
        let total = input.nonSilentBuffers.load(ordering: .relaxed)
        defer { observedNonSilentBuffers = total }
        guard expectsSystemAudio else {
            silenceBegan = nil
            return false
        }
        if total != observedNonSilentBuffers || silenceBegan == nil {
            silenceBegan = now
        }
        guard let silenceBegan else { return false }
        return now - silenceBegan >= .seconds(5)
    }

    private func tearDown() {
        if let ioProc {
            if running { AudioDeviceStop(aggregate, ioProc) }
            AudioDeviceDestroyIOProcID(aggregate, ioProc)
            self.ioProc = nil
        }
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
