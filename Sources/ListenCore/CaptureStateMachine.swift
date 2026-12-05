import Foundation

public struct CaptureStateMachine: Sendable {
    public enum State: CaseIterable, Sendable {
        case idle, armed, recordingTap, reconnectingTap, recordingSCKit, degradedMicOnly, finalizing
    }

    public enum SystemSource: CaseIterable, Sendable {
        case tap, screenCaptureKit, unavailable
    }

    public enum Event: Sendable {
        case trigger
        case dismiss, promptTimeout
        case approve(SystemSource), manualStart(SystemSource)
        case outputChanged, silenceWatchdog
        case retryTap
        case tapRebuilt, tapFailed(screenRecordingAllowed: Bool)
        case tapRestored, screenStreamFailed, screenPermissionRevoked
        case stop, micFatalError
        case finished(MeetingStatus)
    }

    public static let maximumTapRetries = 2
    public static let reconnectBudget: TimeInterval = 5

    public private(set) var state: State = .idle
    public private(set) var retries = 0
    public private(set) var reconnectDeadline: Date?
    public private(set) var completion: MeetingStatus?

    public init() {}

    public init?(recovering status: MeetingStatus) {
        guard let state = Self.recoveryState(for: status) else { return nil }
        self.state = state
    }

    public static func recoveryState(for status: MeetingStatus) -> State? {
        switch status {
        case .recording, .finalizing: .finalizing
        case .final, .failed: nil
        }
    }

    public func canRetryTap(at date: Date) -> Bool {
        guard state == .reconnectingTap, let reconnectDeadline else { return false }
        return retries < Self.maximumTapRetries && date < reconnectDeadline
    }

    @discardableResult
    public mutating func handle(_ event: Event, at date: Date = Date()) -> Bool {
        switch (state, event) {
        case (.idle, .trigger):
            state = .armed
        case (.armed, .dismiss), (.armed, .promptTimeout):
            state = .idle
        case (.idle, .manualStart(let source)), (.armed, .approve(let source)):
            completion = nil
            state = Self.recordingState(for: source)
        case (.recordingTap, .outputChanged), (.recordingTap, .silenceWatchdog):
            retries = 0
            reconnectDeadline = date.addingTimeInterval(Self.reconnectBudget)
            state = .reconnectingTap
        case (.reconnectingTap, .retryTap):
            guard canRetryTap(at: date) else { return false }
            retries += 1
        case (.reconnectingTap, .tapRebuilt):
            guard retries > 0, let deadline = reconnectDeadline, date <= deadline else { return false }
            state = .recordingTap
            reconnectDeadline = nil
        case (.reconnectingTap, .tapFailed(let screenRecordingAllowed)):
            guard !canRetryTap(at: date) else { return false }
            state = screenRecordingAllowed ? .recordingSCKit : .degradedMicOnly
            reconnectDeadline = nil
        case (.recordingSCKit, .tapRestored):
            state = .recordingTap
        case (.recordingSCKit, .screenStreamFailed), (.recordingSCKit, .screenPermissionRevoked):
            state = .degradedMicOnly
        case (.recordingTap, .stop), (.reconnectingTap, .stop),
             (.recordingSCKit, .stop), (.degradedMicOnly, .stop),
             (.recordingTap, .micFatalError), (.reconnectingTap, .micFatalError),
             (.recordingSCKit, .micFatalError), (.degradedMicOnly, .micFatalError):
            state = .finalizing
            reconnectDeadline = nil
        case (.finalizing, .finished(let status)) where status == .final || status == .failed:
            completion = status
            state = .idle
        default:
            return false
        }
        return true
    }

    private static func recordingState(for source: SystemSource) -> State {
        switch source {
        case .tap: .recordingTap
        case .screenCaptureKit: .recordingSCKit
        case .unavailable: .degradedMicOnly
        }
    }
}
