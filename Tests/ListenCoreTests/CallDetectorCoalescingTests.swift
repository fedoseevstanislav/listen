import CoreAudio
import Foundation
import Testing
@testable import ListenCore

private actor ProbeGate {
    private var nextIndex = 0
    private var enteredWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var enteredCount = 0
    private var releaseWaiters: [Int: CheckedContinuation<ActiveConferenceCall?, Never>] = [:]
    private var preReleased: [Int: ActiveConferenceCall?] = [:]

    func execute() async -> (external: Set<AudioObjectID>?, detected: ActiveConferenceCall?) {
        let index = nextIndex
        nextIndex += 1
        enteredCount += 1
        if let waiters = enteredWaiters.removeValue(forKey: enteredCount) {
            for waiter in waiters { waiter.resume() }
        }
        if let result = preReleased.removeValue(forKey: index) {
            return (nil, result)
        }
        let detected = await withCheckedContinuation { continuation in
            releaseWaiters[index] = continuation
        }
        return (nil, detected)
    }

    func waitUntilStarted(count: Int) async {
        if enteredCount >= count { return }
        await withCheckedContinuation { continuation in
            enteredWaiters[count, default: []].append(continuation)
        }
    }

    func release(index: Int, result: ActiveConferenceCall?) {
        if let waiter = releaseWaiters.removeValue(forKey: index) {
            waiter.resume(returning: result)
        } else {
            preReleased[index] = result
        }
    }

    func startedCount() -> Int {
        enteredCount
    }
}

@Suite("CallDetector coalescing")
struct CallDetectorCoalescingTests {
    @Test("probeActiveCallAsync returns once its target probe finishes even under continuous re-scheduling")
    @MainActor
    func asyncProbeDoesNotStarveUnderContinuousRescheduling() async {
        let gate = ProbeGate()
        let zoom = ActiveConferenceCall(appName: "Zoom", bundleID: "us.zoom.xos")
        let meet = ActiveConferenceCall(appName: "Google Meet", bundleID: "com.google.chrome")

        let detector = CallDetector(onChange: { _ in }, probeExecutor: { _ in
            await gate.execute()
        })
        detector.startForTesting()
        await gate.waitUntilStarted(count: 1)

        // Start probeActiveCallAsync while probe #0 is in flight; its target is probe #1.
        let asyncProbeTask = Task { @MainActor in
            await detector.probeActiveCallAsync()
        }
        await Task.yield()

        // Continuously fire CoreAudio-style re-probes while probe #0 and probe #1 are in flight.
        detector.triggerProbeForTesting()
        await gate.release(index: 0, result: nil)
        await gate.waitUntilStarted(count: 2)

        // Queue yet another probe while probe #1 (the waiter's target) is running.
        detector.triggerProbeForTesting()
        await gate.release(index: 1, result: zoom)

        // Caller must receive probe #1's result immediately without waiting for probe #2.
        let returned = await asyncProbeTask.value
        #expect(returned == zoom)
        #expect(detector.activeCall == zoom)

        // Probe #2 was still kicked off in the background; let it finish cleanly.
        await gate.waitUntilStarted(count: 3)
        await gate.release(index: 2, result: meet)
        // Drain one main-actor turn and stop cleanly.
        await Task.yield()
        detector.stop()
    }

    @Test("stop resumes waiting probeActiveCallAsync with nil and ignores stale probe completion")
    @MainActor
    func stopResumesWaitersAndIgnoresLateProbe() async {
        let gate = ProbeGate()
        let zoom = ActiveConferenceCall(appName: "Zoom", bundleID: "us.zoom.xos")
        var observedCalls: [ActiveConferenceCall?] = []
        var observedActive: [Bool] = []

        let detector = CallDetector(
            onCallChange: { observedCalls.append($0) },
            onChange: { observedActive.append($0) },
            probeExecutor: { _ in await gate.execute() }
        )
        detector.startForTesting()
        await gate.waitUntilStarted(count: 1)

        let asyncProbeTask = Task { @MainActor in
            await detector.probeActiveCallAsync()
        }
        await Task.yield()

        detector.stop()
        let returned = await asyncProbeTask.value
        #expect(returned == nil)
        #expect(detector.activeCall == nil)

        // Releasing the stale probe after stop must not resurrect activeCall or emit callbacks.
        await gate.release(index: 0, result: zoom)
        await Task.yield()
        #expect(detector.activeCall == nil)
        #expect(observedCalls.isEmpty)
        #expect(observedActive.isEmpty)
    }

    @Test("callback-driven stop and restart keeps restarted probe intact")
    @MainActor
    func callbackDrivenStopRestartStaysIntact() async {
        let gate = ProbeGate()
        let zoom = ActiveConferenceCall(appName: "Zoom", bundleID: "us.zoom.xos")
        let meet = ActiveConferenceCall(appName: "Google Meet", bundleID: "com.google.chrome")
        var restarted = false
        var observedCalls: [ActiveConferenceCall?] = []
        var observedActive: [Bool] = []
        var detectorRef: CallDetector?

        let detector = CallDetector(
            onCallChange: { call in
                observedCalls.append(call)
                if call == zoom, !restarted {
                    restarted = true
                    detectorRef?.stop()
                    detectorRef?.startForTesting()
                }
            },
            onChange: { observedActive.append($0) },
            probeExecutor: { _ in await gate.execute() }
        )
        detectorRef = detector
        detector.startForTesting()
        await gate.waitUntilStarted(count: 1)

        // Waiter registered during probe #0 gets drained as nil when callback calls stop().
        let waiterTask = Task { @MainActor in
            await detector.probeActiveCallAsync()
        }
        await Task.yield()

        await gate.release(index: 0, result: zoom)
        let waiterResult = await waiterTask.value
        #expect(waiterResult == nil)
        // Re-entrant stop/restart inside onCallChange must not emit a stale trailing onChange(true).
        #expect(observedCalls == [zoom, nil])
        #expect(observedActive == [false])

        // The restarted detector must have launched probe #1 cleanly and apply its result.
        await gate.waitUntilStarted(count: 2)
        await gate.release(index: 1, result: meet)

        // Wait until the restarted probe's result is applied via a fresh async probe or spin yield.
        for _ in 0..<20 where detector.activeCall != meet {
            await Task.yield()
        }
        #expect(detector.activeCall == meet)
        #expect(observedCalls == [zoom, nil, meet])
        #expect(observedActive == [false, true])
        #expect(await gate.startedCount() == 2)
        detector.stop()
        #expect(observedActive == [false, true, false])
    }

    @Test("cancelling probeActiveCallAsync resumes cleanly without leaking or breaking the in-flight probe")
    @MainActor
    func cancelledAsyncProbeResumesCleanly() async {
        let gate = ProbeGate()
        let zoom = ActiveConferenceCall(appName: "Zoom", bundleID: "us.zoom.xos")

        let detector = CallDetector(onChange: { _ in }, probeExecutor: { _ in
            await gate.execute()
        })
        detector.startForTesting()
        await gate.waitUntilStarted(count: 1)

        let cancelledTask = Task { @MainActor in
            await detector.probeActiveCallAsync()
        }
        await Task.yield()
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult == nil)

        // Release both probe #0 and the queued follow-up probe #1; detector must finish cleanly.
        await gate.release(index: 0, result: nil)
        await gate.waitUntilStarted(count: 2)
        await gate.release(index: 1, result: zoom)
        for _ in 0..<20 where detector.activeCall != zoom {
            await Task.yield()
        }
        #expect(detector.activeCall == zoom)
        detector.stop()
    }
}
