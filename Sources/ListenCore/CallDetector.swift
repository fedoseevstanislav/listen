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

    private struct ProbeWaiter {
        let id: UInt64
        let targetToken: UInt64
        let generation: UInt64
        let continuation: CheckedContinuation<ActiveConferenceCall?, Never>
    }

    internal typealias ProbeExecutor = @Sendable (Bool) async -> (external: Set<AudioObjectID>?, detected: ActiveConferenceCall?)

    private let onChange: @MainActor (Bool) -> Void
    private let onCallChange: (@MainActor (ActiveConferenceCall?) -> Void)?
    private let probeExecutor: ProbeExecutor?
    private var processList: Listener?
    private var testingActive = false
    private var inputs: [AudioObjectID: Listener] = [:]
    private var windowRefreshTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var lifecycleGeneration: UInt64 = 0
    private var probeToken: UInt64 = 0
    private var nextWaiterID: UInt64 = 0
    private var probeWaiters: [ProbeWaiter] = []
    private var needsProbeAgain = false
    private var needsProcessRefresh = false
    private var isMonitoring: Bool { processList != nil || testingActive }
    public private(set) var activeCall: ActiveConferenceCall?
    public var isActive: Bool { activeCall != nil }

    public init(onCallChange: (@MainActor (ActiveConferenceCall?) -> Void)? = nil,
                onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
        self.onCallChange = onCallChange
        self.probeExecutor = nil
    }

    internal init(onCallChange: (@MainActor (ActiveConferenceCall?) -> Void)? = nil,
                  onChange: @escaping @MainActor (Bool) -> Void,
                  probeExecutor: @escaping ProbeExecutor) {
        self.onChange = onChange
        self.onCallChange = onCallChange
        self.probeExecutor = probeExecutor
    }

    deinit {
        windowRefreshTask?.cancel()
        probeTask?.cancel()
    }

    public func start() throws {
        guard !isMonitoring else { return }
        lifecycleGeneration &+= 1
        processList = try Listener(object: AudioObjectID(kAudioObjectSystemObject),
                                   selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in
            Task { @MainActor in self?.scheduleProbe(refreshProcessListeners: true) }
        }
        scheduleProbe(refreshProcessListeners: true)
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
                    self.scheduleProbe(refreshProcessListeners: false)
                }
            }
        }
    }

    internal func startForTesting() {
        guard !isMonitoring else { return }
        lifecycleGeneration &+= 1
        testingActive = true
        scheduleProbe(refreshProcessListeners: true)
    }

    internal func triggerProbeForTesting(refreshProcessListeners: Bool = false) {
        scheduleProbe(refreshProcessListeners: refreshProcessListeners)
    }

    public func stop() {
        lifecycleGeneration &+= 1
        windowRefreshTask?.cancel()
        windowRefreshTask = nil
        probeTask?.cancel()
        probeTask = nil
        needsProbeAgain = false
        needsProcessRefresh = false
        testingActive = false
        processList = nil
        inputs.removeAll()
        let waiters = probeWaiters
        probeWaiters.removeAll()
        updateActiveCall(nil)
        for waiter in waiters {
            waiter.continuation.resume(returning: nil)
        }
    }

    private struct RunningAppSnapshot: Sendable {
        let bundleByPID: [pid_t: String]
        let pidsByBundleID: [String: [pid_t]]
        let zoomApps: [(pid: pid_t, bundleID: String)]
    }

    private static func captureRunningAppSnapshot() -> RunningAppSnapshot {
        var bundleByPID: [pid_t: String] = [:]
        var pidsByBundleID: [String: [pid_t]] = [:]
        var zoomApps: [(pid: pid_t, bundleID: String)] = []
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0, let bundleID = app.bundleIdentifier else { continue }
            bundleByPID[pid] = bundleID
            pidsByBundleID[bundleID, default: []].append(pid)
            if bundleID == ConferenceCallCatalog.zoomBundleID {
                zoomApps.append((pid: pid, bundleID: bundleID))
            }
        }
        return RunningAppSnapshot(bundleByPID: bundleByPID, pidsByBundleID: pidsByBundleID, zoomApps: zoomApps)
    }

    public func probeActiveCall() -> ActiveConferenceCall? {
        let snapshot = Self.captureRunningAppSnapshot()
        return Self.probeActiveCallOffMain(processes: Self.audioProcesses() ?? [], snapshot: snapshot)
    }

    public func probeActiveCallAsync() async -> ActiveConferenceCall? {
        guard !Task.isCancelled else { return activeCall }
        if isMonitoring {
            let generation = lifecycleGeneration
            let targetToken: UInt64
            if probeTask != nil {
                needsProbeAgain = true
                targetToken = probeToken &+ 1
            } else {
                runCoalescedProbe()
                targetToken = probeToken
            }
            nextWaiterID &+= 1
            let waiterID = nextWaiterID
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled || self.lifecycleGeneration != generation {
                        continuation.resume(returning: self.activeCall)
                        return
                    }
                    self.probeWaiters.append(ProbeWaiter(
                        id: waiterID,
                        targetToken: targetToken,
                        generation: generation,
                        continuation: continuation
                    ))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelProbeWaiter(id: waiterID)
                }
            }
        }
        if let probeExecutor {
            return await probeExecutor(false).detected
        }
        let snapshot = Self.captureRunningAppSnapshot()
        return await Task.detached(priority: .utility) {
            Self.probeActiveCallOffMain(processes: Self.audioProcesses() ?? [], snapshot: snapshot)
        }.value
    }

    private func scheduleProbe(refreshProcessListeners: Bool) {
        guard isMonitoring else { return }
        if refreshProcessListeners { needsProcessRefresh = true }
        if probeTask != nil {
            needsProbeAgain = true
            return
        }
        runCoalescedProbe()
    }

    private func runCoalescedProbe() {
        let generation = lifecycleGeneration
        probeToken &+= 1
        let token = probeToken
        let refreshListeners = needsProcessRefresh
        needsProcessRefresh = false
        needsProbeAgain = false
        let snapshot = probeExecutor == nil ? Self.captureRunningAppSnapshot() : nil
        let executor = probeExecutor
        probeTask = Task { [weak self] in
            let result: (external: Set<AudioObjectID>?, detected: ActiveConferenceCall?)
            if let executor {
                result = await executor(refreshListeners)
            } else {
                let capturedSnapshot = snapshot!
                result = await Task.detached(priority: .utility) { () -> (external: Set<AudioObjectID>?, detected: ActiveConferenceCall?) in
                    guard let processes = Self.audioProcesses() else {
                        return (nil, Self.probeActiveCallOffMain(processes: [], snapshot: capturedSnapshot))
                    }
                    let external: Set<AudioObjectID>? = refreshListeners
                        ? Set(processes.filter { Self.externalPID(for: $0) != nil })
                        : nil
                    let detected = Self.probeActiveCallOffMain(processes: processes, snapshot: capturedSnapshot)
                    return (external, detected)
                }.value
            }
            guard let self, self.lifecycleGeneration == generation, self.probeToken == token else { return }
            self.probeTask = nil
            guard !Task.isCancelled, self.isMonitoring else { return }
            var installedNewListeners = false
            if let external = result.external {
                installedNewListeners = self.reconcileInputListeners(external: external)
            }
            self.updateActiveCall(result.detected)
            guard self.lifecycleGeneration == generation,
                  self.probeToken == token,
                  self.isMonitoring else { return }
            self.flushProbeWaiters(completedToken: token, generation: generation)
            if installedNewListeners || self.needsProbeAgain || self.needsProcessRefresh {
                self.scheduleProbe(refreshProcessListeners: false)
            }
        }
    }

    private func flushProbeWaiters(completedToken: UInt64, generation: UInt64) {
        guard !probeWaiters.isEmpty else { return }
        var remaining: [ProbeWaiter] = []
        var ready: [ProbeWaiter] = []
        for waiter in probeWaiters {
            if waiter.generation == generation && waiter.targetToken <= completedToken {
                ready.append(waiter)
            } else {
                remaining.append(waiter)
            }
        }
        probeWaiters = remaining
        let call = activeCall
        for waiter in ready {
            waiter.continuation.resume(returning: call)
        }
    }

    private func cancelProbeWaiter(id: UInt64) {
        guard let idx = probeWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = probeWaiters.remove(at: idx)
        waiter.continuation.resume(returning: activeCall)
    }

    private func reconcileInputListeners(external: Set<AudioObjectID>) -> Bool {
        inputs = inputs.filter { external.contains($0.key) }
        var installedNew = false
        for process in external where inputs[process] == nil {
            if let listener = try? Listener(object: process, selector: kAudioProcessPropertyIsRunningInput, onChange: {
                [weak self] in
                Task { @MainActor in self?.scheduleProbe(refreshProcessListeners: false) }
            }) {
                inputs[process] = listener
                installedNew = true
            }
        }
        return installedNew
    }

    private nonisolated static func probeActiveCallOffMain(
        processes: [AudioObjectID],
        snapshot: RunningAppSnapshot
    ) -> ActiveConferenceCall? {
        var browsers: [(pid: pid_t, bundleID: String)] = []
        for process in processes {
            var running: UInt32 = 0
            guard Self.read(process, kAudioProcessPropertyIsRunningInput, into: &running), running != 0,
                  let pid = Self.externalPID(for: process) else { continue }
            guard let bundleID = snapshot.bundleByPID[pid] ?? Self.audioBundleID(for: process) else { continue }
            if ConferenceCallCatalog.isBrowser(bundleID) {
                browsers.append((pid, bundleID))
            } else if let browserBundleID = ConferenceCallCatalog.browserBundleID(forHelper: bundleID) {
                // Chromium can open the microphone in a helper while the browser owns the window.
                for browserPID in snapshot.pidsByBundleID[browserBundleID] ?? [] {
                    browsers.append((browserPID, browserBundleID))
                }
            } else if let call = ConferenceCallCatalog.match(bundleID: bundleID) {
                return call
            }
        }

        let zoomApps = snapshot.zoomApps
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
            for title in titles[app.pid, default: []] {
                if let call = ConferenceCallCatalog.matchActiveMeetingWindow(
                    bundleID: app.bundleID, windowTitle: title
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

    private nonisolated static func onScreenWindowTitles() -> [pid_t: [String]] {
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

    private nonisolated static func externalPID(for process: AudioObjectID) -> pid_t? {
        var pid = pid_t(0)
        guard read(process, kAudioProcessPropertyPID, into: &pid), pid > 0, pid != getpid() else { return nil }
        return pid
    }

    private nonisolated static func audioBundleID(for process: AudioObjectID) -> String? {
        var bundle: Unmanaged<CFString>?
        guard read(process, kAudioProcessPropertyBundleID, into: &bundle) else { return nil }
        return bundle.map { $0.takeRetainedValue() as String }
    }

    private nonisolated static func audioProcesses() -> [AudioObjectID]? {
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

    private func updateActiveCall(_ detected: ActiveConferenceCall?) {
        guard detected != activeCall else { return }
        let generation = lifecycleGeneration
        activeCall = detected
        onCallChange?(detected)
        guard lifecycleGeneration == generation, activeCall == detected else { return }
        onChange(detected != nil)
    }

    private nonisolated static func read<Value>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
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
