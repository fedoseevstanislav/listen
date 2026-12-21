import AppKit
import CoreAudio
import CoreGraphics
import Dispatch
import Foundation

public struct ActiveConferenceCall: Equatable, Sendable {
    public let appName: String
    public let bundleID: String

    public init(appName: String, bundleID: String) {
        self.appName = appName
        self.bundleID = bundleID
    }

    fileprivate var isIdentified: Bool { appName != ConferenceCallCatalog.genericBrowserCallName }
}

public enum ConferenceCallCatalog {
    fileprivate static let zoomBundleID = "us.zoom.xos"
    fileprivate static let genericBrowserCallName = "Browser Call"
    private static let nativeApps = [
        zoomBundleID: "Zoom",
        "us.zoom.aomhost": "Zoom",
        "us.zoom.cpthost": "Zoom",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.microsoft.teams": "Microsoft Teams",
        "com.apple.facetime": "FaceTime",
        "cisco-systems.spark": "Webex",
        "com.cisco.webexmeetingsapp": "Webex",
        "com.cisco.webex.meetings": "Webex",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.hnc.discord": "Discord",
        "ru.keepcoder.telegram": "Telegram",
        "net.whatsapp.whatsapp": "WhatsApp",
        "com.loom.desktop": "Loom",
        "com.skype.skype": "Skype",
        "ru.yandex.desktop.telemost": "Yandex Telemost",
    ]
    private static let browsers: Set<String> = [
        "com.google.chrome", "com.apple.safari", "company.thebrowser.browser",
        "com.brave.browser", "org.mozilla.firefox", "com.microsoft.edgemac",
        "com.operasoftware.opera", "com.vivaldi.vivaldi", "ai.perplexity.comet", "com.openai.atlas",
        "ru.yandex.desktop.yandex-browser", "company.thebrowser.dia",
    ]
    private static let zoomMeetingTerms = ["zoom meeting", "zoom webinar"]

    /// Matches a process already known to be using the microphone.
    public static func match(bundleID: String, windowTitles: [String] = []) -> ActiveConferenceCall? {
        if let appName = nativeApps[bundleID.lowercased()] {
            return ActiveConferenceCall(appName: appName, bundleID: bundleID)
        }
        guard isBrowser(bundleID) else { return nil }
        let appName = windowTitles.lazy.compactMap(browserMeetingName).first ?? genericBrowserCallName
        return ActiveConferenceCall(appName: appName, bundleID: bundleID)
    }

    public static func matchActiveMeetingWindow(bundleID: String, windowTitle: String) -> ActiveConferenceCall? {
        guard bundleID.lowercased() == zoomBundleID else { return nil }
        let title = windowTitle.lowercased()
        guard zoomMeetingTerms.contains(where: { title.contains($0) }) else { return nil }
        return ActiveConferenceCall(appName: "Zoom", bundleID: bundleID)
    }

    private static func browserMeetingName(_ windowTitle: String) -> String? {
        let title = windowTitle.lowercased()
        if title.contains("google meet") || title.contains("meet.google.com")
            || title.hasPrefix("meet - ") || title.hasPrefix("meet – ") { return "Google Meet" }
        if zoomMeetingTerms.contains(where: { title.contains($0) }) || title.contains("zoom workplace") {
            return "Zoom"
        }
        if title.contains("microsoft teams") { return "Microsoft Teams" }
        if title.contains("huddle") || title.contains("slack") { return "Slack" }
        if title.contains("whereby") { return "Whereby" }
        if title.contains("riverside") { return "Riverside" }
        if title.contains("telemost") || title.contains("телемост") { return "Yandex Telemost" }
        return nil
    }

    fileprivate static func isBrowser(_ bundleID: String) -> Bool {
        browsers.contains(bundleID.lowercased())
    }

    static func browserBundleID(forHelper bundleID: String) -> String? {
        guard let helper = bundleID.range(of: ".helper", options: .caseInsensitive),
              helper.upperBound == bundleID.endIndex || bundleID[helper.upperBound] == "." else { return nil }
        let browser = String(bundleID[..<helper.lowerBound])
        return isBrowser(browser) ? browser : nil
    }
}

public struct CallEndMonitor: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case countdown(appName: String, secondsRemaining: Int)
        case shouldStop(appName: String)
    }

    public let graceDuration: TimeInterval
    public let countdownDuration: TimeInterval
    public let genericCallArmDuration: TimeInterval
    public private(set) var observedCallApp: String?
    public private(set) var suppressed = false
    public var isAwaitingEnd: Bool { endedSince != nil }
    private var endedSince: Date?
    private var genericCallSince: Date?

    public init(graceDuration: TimeInterval = 10, countdownDuration: TimeInterval = 10,
                genericCallArmDuration: TimeInterval = 15) {
        self.graceDuration = graceDuration
        self.countdownDuration = countdownDuration
        self.genericCallArmDuration = genericCallArmDuration
    }

    public mutating func reset() {
        observedCallApp = nil
        genericCallSince = nil
        cancelPendingEnd()
        suppressed = false
    }

    public mutating func cancelPendingEnd() {
        endedSince = nil
    }

    public mutating func suspendObservation() {
        genericCallSince = nil
        cancelPendingEnd()
    }

    public mutating func suppressForCurrentRecording() {
        suppressed = true
        cancelPendingEnd()
    }

    public mutating func update(activeCall: ActiveConferenceCall?, at now: Date) -> Action {
        if let call = activeCall {
            if call.isIdentified {
                observedCallApp = call.appName
                genericCallSince = nil
            } else if observedCallApp == nil {
                let since = genericCallSince ?? now
                genericCallSince = since
                if now.timeIntervalSince(since) >= genericCallArmDuration {
                    observedCallApp = call.appName
                }
            }
            cancelPendingEnd()
            return .none
        }
        genericCallSince = nil
        guard !suppressed, let appName = observedCallApp else { return .none }
        guard let endedSince else {
            self.endedSince = now
            return .none
        }
        let elapsed = now.timeIntervalSince(endedSince)
        guard elapsed >= graceDuration else { return .none }
        let countdownElapsed = elapsed - graceDuration
        guard countdownElapsed < countdownDuration else { return .shouldStop(appName: appName) }
        let remaining = max(1, Int(ceil(countdownDuration - countdownElapsed)))
        return .countdown(appName: appName, secondsRemaining: remaining)
    }
}

public struct MeetingPrompt: Equatable, Sendable {
    public let event: CalendarEvent?
    public let expiresAt: Date
    public var title: String { event?.title ?? "Microphone in use" }
}

public struct MeetingTriggerCoordinator: Sendable {
    public let leadWindow: TimeInterval
    public private(set) var prompt: MeetingPrompt?
    private var handledEvents: [String: Date] = [:]
    private(set) var handledCall = false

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
            if let updated = prompt, updated.event != nil, date >= updated.expiresAt { consumePrompt() }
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
            prompt = MeetingPrompt(event: nil, expiresAt: .distantFuture)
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

/// Detects conference calls without opening an input stream.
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
    private let onCallChange: (@MainActor (ActiveConferenceCall?) -> Void)?
    private var processList: Listener?
    private var inputs: [AudioObjectID: Listener] = [:]
    private var windowRefreshTask: Task<Void, Never>?
    public private(set) var activeCall: ActiveConferenceCall?
    public var isActive: Bool { activeCall != nil }

    public init(onCallChange: (@MainActor (ActiveConferenceCall?) -> Void)? = nil,
                onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
        self.onCallChange = onCallChange
    }

    deinit {
        windowRefreshTask?.cancel()
    }

    public func start() throws {
        guard processList == nil else { return }
        processList = try Listener(object: AudioObjectID(kAudioObjectSystemObject),
                                   selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in
            Task { @MainActor in self?.refreshProcesses() }
        }
        refreshProcesses()
        // Window titles and muted Zoom windows can change without a CoreAudio event.
        windowRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                let active = self?.activeCall != nil
                let interval: Duration = active ? .seconds(2) : .seconds(6)
                let tolerance: Duration = active ? .milliseconds(250) : .seconds(1)
                do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let browserActive = self.activeCall.map { ConferenceCallCatalog.isBrowser($0.bundleID) } ?? false
                if browserActive || self.activeCall?.appName == "Zoom" || !Self.runningZoomApplications().isEmpty {
                    self.refreshActivity()
                }
            }
        }
    }

    public func stop() {
        windowRefreshTask?.cancel()
        windowRefreshTask = nil
        processList = nil
        inputs.removeAll()
        refreshActivity()
    }

    public func probeActiveCall() -> ActiveConferenceCall? {
        probeActiveCall(processes: Self.audioProcesses() ?? [])
    }

    private func probeActiveCall(processes: [AudioObjectID]) -> ActiveConferenceCall? {
        var browsers: [(pid: pid_t, bundleID: String)] = []
        for process in processes {
            var running: UInt32 = 0
            guard Self.read(process, kAudioProcessPropertyIsRunningInput, into: &running), running != 0,
                  let pid = Self.externalPID(for: process) else { continue }
            let appBundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            guard let bundleID = appBundleID ?? Self.audioBundleID(for: process) else { continue }
            if ConferenceCallCatalog.isBrowser(bundleID) {
                browsers.append((pid, bundleID))
            } else if let browserBundleID = ConferenceCallCatalog.browserBundleID(forHelper: bundleID) {
                // Chromium can open the microphone in a helper while the browser owns the window.
                for browser in NSRunningApplication.runningApplications(withBundleIdentifier: browserBundleID) {
                    browsers.append((browser.processIdentifier, browser.bundleIdentifier ?? browserBundleID))
                }
            } else if let call = ConferenceCallCatalog.match(bundleID: bundleID) {
                return call
            }
        }

        let zoomApps = Self.runningZoomApplications()
        guard !browsers.isEmpty || !zoomApps.isEmpty else { return nil }
        let titles = Self.onScreenWindowTitles()
        var browserFallback: ActiveConferenceCall?
        for browser in browsers {
            guard let call = ConferenceCallCatalog.match(bundleID: browser.bundleID,
                                                         windowTitles: titles[browser.pid, default: []]) else {
                continue
            }
            if call.isIdentified { return call }
            browserFallback = browserFallback ?? call
        }
        for app in zoomApps {
            for title in titles[app.processIdentifier, default: []] {
                if let call = ConferenceCallCatalog.matchActiveMeetingWindow(
                    bundleID: app.bundleIdentifier ?? ConferenceCallCatalog.zoomBundleID, windowTitle: title
                ) {
                    return call
                }
            }
        }
        return browserFallback
    }

    private static func runningZoomApplications() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: ConferenceCallCatalog.zoomBundleID)
    }

    private static func onScreenWindowTitles() -> [pid_t: [String]] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] ?? []
        var titles: [pid_t: [String]] = [:]
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let title = window[kCGWindowName as String] as? String else { continue }
            titles[pid, default: []].append(title)
        }
        return titles
    }

    private static func externalPID(for process: AudioObjectID) -> pid_t? {
        var pid = pid_t(0)
        guard read(process, kAudioProcessPropertyPID, into: &pid), pid > 0, pid != getpid() else { return nil }
        return pid
    }

    private static func audioBundleID(for process: AudioObjectID) -> String? {
        var bundle: Unmanaged<CFString>?
        guard read(process, kAudioProcessPropertyBundleID, into: &bundle) else { return nil }
        return bundle.map { $0.takeRetainedValue() as String }
    }

    private func refreshProcesses() {
        guard processList != nil, let processes = Self.audioProcesses() else { return }
        let external = Set(processes.filter { Self.externalPID(for: $0) != nil })
        inputs = inputs.filter { external.contains($0.key) }
        for process in external where inputs[process] == nil {
            inputs[process] = try? Listener(object: process, selector: kAudioProcessPropertyIsRunningInput) {
                [weak self] in
                Task { @MainActor in self?.refreshActivity() }
            }
        }
        updateActiveCall(probeActiveCall(processes: processes))
    }

    private static func audioProcesses() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        if !processes.isEmpty {
            let status = processes.withUnsafeMutableBufferPointer {
                AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
            }
            guard status == noErr else { return nil }
        }
        return Array(processes.prefix(Int(size) / stride))
    }

    private func refreshActivity() {
        let detected = processList == nil ? nil : probeActiveCall()
        updateActiveCall(detected)
    }

    private func updateActiveCall(_ detected: ActiveConferenceCall?) {
        guard detected != activeCall else { return }
        activeCall = detected
        onCallChange?(detected)
        onChange(detected != nil)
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
