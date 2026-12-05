import Foundation
import Testing
@testable import ListenCore

@Suite
struct CaptureStateMachineTests {
    typealias Machine = CaptureStateMachine
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test
    func testTransitionMatrixRejectsEveryUnlistedEvent() {
        let events: [(String, Machine.Event)] = [
            ("trigger", .trigger), ("dismiss", .dismiss), ("timeout", .promptTimeout),
            ("approve tap", .approve(.tap)), ("approve screen", .approve(.screenCaptureKit)),
            ("approve mic", .approve(.unavailable)), ("manual tap", .manualStart(.tap)),
            ("manual screen", .manualStart(.screenCaptureKit)), ("manual mic", .manualStart(.unavailable)),
            ("device", .outputChanged), ("watchdog", .silenceWatchdog), ("retry", .retryTap),
            ("rebuilt", .tapRebuilt), ("fallback screen", .tapFailed(screenRecordingAllowed: true)),
            ("fallback mic", .tapFailed(screenRecordingAllowed: false)), ("restored", .tapRestored),
            ("stream failed", .screenStreamFailed), ("revoked", .screenPermissionRevoked),
            ("stop", .stop), ("mic fatal", .micFatalError), ("final", .finished(.final)),
            ("failed", .finished(.failed)), ("recording", .finished(.recording)),
            ("finalizing", .finished(.finalizing)),
        ]
        let valid: [Machine.State: [String: Machine.State]] = [
            .idle: ["trigger": .armed, "manual tap": .recordingTap, "manual screen": .recordingSCKit,
                    "manual mic": .degradedMicOnly],
            .armed: ["dismiss": .idle, "timeout": .idle, "approve tap": .recordingTap,
                     "approve screen": .recordingSCKit, "approve mic": .degradedMicOnly],
            .recordingTap: ["device": .reconnectingTap, "watchdog": .reconnectingTap,
                            "stop": .finalizing, "mic fatal": .finalizing],
            .reconnectingTap: ["retry": .reconnectingTap, "stop": .finalizing, "mic fatal": .finalizing],
            .recordingSCKit: ["restored": .recordingTap, "stream failed": .degradedMicOnly,
                             "revoked": .degradedMicOnly, "stop": .finalizing, "mic fatal": .finalizing],
            .degradedMicOnly: ["stop": .finalizing, "mic fatal": .finalizing],
            .finalizing: ["final": .idle, "failed": .idle],
        ]
        for state in Machine.State.allCases {
            for (name, event) in events {
                var machine = fixture(state)
                let expected = valid[state]?[name]
                let accepted = machine.handle(event, at: now)
                #expect(accepted == (expected != nil), "\(state), \(name)")
                #expect(machine.state == (expected ?? state), "\(state), \(name)")
            }
        }
    }

    @Test
    func testReconnectUsesAtMostTwoRetriesAndFiveSeconds() {
        var machine = fixture(.reconnectingTap)
        let prematureFailure = machine.handle(.tapFailed(screenRecordingAllowed: true), at: now)
        #expect(!prematureFailure)
        let firstRetry = machine.handle(.retryTap, at: now)
        #expect(firstRetry)
        let secondRetry = machine.handle(.retryTap, at: now.addingTimeInterval(1))
        #expect(secondRetry)
        #expect(machine.retries == 2)
        let thirdRetry = machine.handle(.retryTap, at: now.addingTimeInterval(2))
        #expect(!thirdRetry)
        var rebuilt = machine
        let rebuiltAtDeadline = rebuilt.handle(.tapRebuilt, at: now.addingTimeInterval(5))
        #expect(rebuiltAtDeadline)
        #expect(rebuilt.state == .recordingTap)
        #expect(rebuilt.reconnectDeadline == nil)

        let fallback = machine.handle(.tapFailed(screenRecordingAllowed: true), at: now.addingTimeInterval(2))
        #expect(fallback)
        #expect(machine.state == .recordingSCKit)
        let revoked = machine.handle(.screenPermissionRevoked, at: now)
        #expect(revoked)
        #expect(machine.state == .degradedMicOnly)

        var expired = fixture(.reconnectingTap)
        let retryBeforeDeadline = expired.handle(.retryTap, at: now)
        #expect(retryBeforeDeadline)
        let afterBudget = now.addingTimeInterval(5.1)
        let retryAfterDeadline = expired.handle(.retryTap, at: afterBudget)
        #expect(!retryAfterDeadline)
        let rebuiltAfterDeadline = expired.handle(.tapRebuilt, at: afterBudget)
        #expect(!rebuiltAfterDeadline)
        let degrade = expired.handle(.tapFailed(screenRecordingAllowed: false), at: afterBudget)
        #expect(degrade)
        #expect(expired.state == .degradedMicOnly)
    }

    @Test
    func testRelaunchAndTerminalOutcomes() {
        for (interrupted, completed) in [(MeetingStatus.recording, MeetingStatus.final), (.finalizing, .failed)] {
            var machine = Machine(recovering: interrupted)
            #expect(machine?.state == .finalizing)
            let finished = machine?.handle(.finished(completed))
            #expect(finished == true)
            #expect(machine?.state == .idle)
            #expect(machine?.completion == completed)
        }
        #expect(Machine(recovering: .final) == nil)
        #expect(Machine(recovering: .failed) == nil)
    }

    private func fixture(_ state: Machine.State) -> Machine {
        var machine = Machine()
        switch state {
        case .idle: break
        case .armed: machine.handle(.trigger, at: now)
        case .recordingTap: machine.handle(.manualStart(.tap), at: now)
        case .recordingSCKit: machine.handle(.manualStart(.screenCaptureKit), at: now)
        case .degradedMicOnly: machine.handle(.manualStart(.unavailable), at: now)
        case .reconnectingTap:
            machine.handle(.manualStart(.tap), at: now)
            machine.handle(.outputChanged, at: now)
        case .finalizing:
            machine.handle(.manualStart(.tap), at: now)
            machine.handle(.stop, at: now)
        }
        return machine
    }
}
