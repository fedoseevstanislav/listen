import CoreAudio
import Dispatch
import Foundation

public struct MeetingPrompt: Equatable, Sendable {
    public let event: CalendarEvent?
    public let expiresAt: Date
    public var title: String { event?.title ?? "Microphone in use" }
}

public struct MeetingTriggerCoordinator: Sendable {
    public let leadWindow: TimeInterval
    public private(set) var prompt: MeetingPrompt?
    private var handledEvents: [String: Date] = [:]
    private var handledCall = false

    public init(leadWindow: TimeInterval = 60) {
        self.leadWindow = max(0, leadWindow)
    }

    @discardableResult
    public mutating func update(events: [CalendarEvent], callActive: Bool,
                                machine: inout CaptureStateMachine, at date: Date = Date()) -> MeetingPrompt? {
        if !callActive { handledCall = false }
        handledEvents = handledEvents.filter { $0.value > date }
        if let armed = prompt {
            if let previous = armed.event {
                if let updated = events.first(where: { $0.id == previous.id }), !updated.isAllDay,
                   updated.startsAt == previous.startsAt || isInPromptWindow(updated, at: date, callActive: callActive) {
                    prompt = MeetingPrompt(event: updated, expiresAt: updated.endsAt)
                } else {
                    prompt = nil
                }
            }
            if let expiresAt = prompt?.expiresAt, date >= expiresAt { consumePrompt() }
            if prompt == nil || (armed.event == nil && !callActive) {
                machine.handle(.promptTimeout)
                prompt = nil
            }
        }
        guard machine.state == .idle else { return prompt }
        let event = events.filter {
            handledEvents[$0.id] == nil && isInPromptWindow($0, at: date, callActive: callActive)
        }.min { $0.startsAt < $1.startsAt }
        if let event {
            prompt = MeetingPrompt(event: event, expiresAt: event.endsAt)
        } else if callActive, !handledCall {
            prompt = MeetingPrompt(event: nil, expiresAt: date.addingTimeInterval(60))
        }
        if prompt != nil { machine.handle(.trigger) }
        return prompt
    }

    private func isInPromptWindow(_ event: CalendarEvent, at date: Date, callActive: Bool) -> Bool {
        !event.isAllDay && event.endsAt > date && event.startsAt.timeIntervalSince(date) <= leadWindow
            && (event.startsAt >= date.addingTimeInterval(-leadWindow) || callActive)
    }

    public mutating func dismiss(machine: inout CaptureStateMachine) {
        guard machine.handle(.dismiss) else { return }
        consumePrompt()
    }

    public mutating func approve(_ source: CaptureStateMachine.SystemSource,
                                 machine: inout CaptureStateMachine) {
        guard machine.handle(.approve(source)) else { return }
        consumePrompt()
    }

    private mutating func consumePrompt() {
        if let event = prompt?.event { handledEvents[event.id] = event.endsAt }
        handledCall = true
        prompt = nil
    }
}

/// Listens for microphone use by another process without opening an input stream.
@MainActor
public final class CallDetector {
    private final class Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let callback: AudioObjectPropertyListenerBlock

        init(object: AudioObjectID, selector: AudioObjectPropertySelector,
             onChange: @escaping @Sendable () -> Void) throws {
            self.object = object
            var address = CallDetector.property(selector)
            self.address = address
            let callback: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
            self.callback = callback
            try CoreAudioStatusError.check(AudioObjectAddPropertyListenerBlock(object, &address, .main, callback))
        }

        deinit {
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, callback)
        }
    }

    private let onChange: @MainActor (Bool) -> Void
    private var processList: Listener?
    private var inputs: [AudioObjectID: Listener] = [:]
    public private(set) var isActive = false

    public init(onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
    }

    public func start() throws {
        guard processList == nil else { return }
        processList = try Listener(object: AudioObjectID(kAudioObjectSystemObject),
                                   selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in
            Task { @MainActor in self?.refreshProcesses() }
        }
        refreshProcesses()
    }

    public func stop() {
        processList = nil
        inputs.removeAll()
        refreshActivity()
    }

    private func refreshProcesses() {
        guard processList != nil else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = Self.property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return }
        let stride = MemoryLayout<AudioObjectID>.stride
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        if !processes.isEmpty {
            let status = processes.withUnsafeMutableBufferPointer {
                AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
            }
            guard status == noErr else { return }
        }
        let external = Set(processes.prefix(Int(size) / stride).filter { process in
            var pid = pid_t(0)
            return Self.read(process, kAudioProcessPropertyPID, into: &pid)
                && pid != ProcessInfo.processInfo.processIdentifier
        })
        inputs = inputs.filter { external.contains($0.key) }
        for process in external where inputs[process] == nil {
            inputs[process] = try? Listener(object: process, selector: kAudioProcessPropertyIsRunningInput) {
                [weak self] in
                Task { @MainActor in self?.refreshActivity() }
            }
        }
        refreshActivity()
    }

    private func refreshActivity() {
        let active = inputs.keys.contains { process in
            var running: UInt32 = 0
            return Self.read(process, kAudioProcessPropertyIsRunningInput, into: &running) && running != 0
        }
        guard active != isActive else { return }
        isActive = active
        onChange(active)
    }

    private static func read<Value>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                    into value: inout Value) -> Bool {
        var address = property(selector)
        var size = UInt32(MemoryLayout<Value>.size)
        return withUnsafeMutableBytes(of: &value) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!) == noErr
        }
    }

    private nonisolated static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
