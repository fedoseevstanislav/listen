import Foundation
import Testing
@testable import ListenCore

@Suite("MeetingLifecycleEvent")
struct MeetingLifecycleEventTests {
    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(event: MeetingLifecycleEvent, manifestExists: Bool, markdownExists: Bool)] = []

        func record(_ event: MeetingLifecycleEvent, manifestURL: URL, markdownURL: URL) {
            let fm = FileManager.default
            let entry = (event, fm.fileExists(atPath: manifestURL.path), fm.fileExists(atPath: markdownURL.path))
            lock.lock()
            stored.append(entry)
            lock.unlock()
        }

        var entries: [(event: MeetingLifecycleEvent, manifestExists: Bool, markdownExists: Bool)] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    private func makePaths() throws -> (StoragePaths, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("listen-lifecycle-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = try StoragePaths(
            exportRoot: root.appendingPathComponent("export", isDirectory: true),
            privateRoot: root.appendingPathComponent("private", isDirectory: true)
        )
        return (paths, root)
    }

    @Test("userInfo round-trips schema fields with fractional-second timestamps and zero sensitive content")
    func userInfoRoundTrip() {
        let id = MeetingID()
        let timestamp = Date(timeIntervalSince1970: 1_767_000_000.375)
        let event = MeetingLifecycleEvent(
            kind: .titled,
            meetingID: id,
            status: .final,
            revision: 4,
            titleSource: .automatic,
            timestamp: timestamp
        )
        let info = event.userInfo
        #expect(Set(info.keys) == ["schemaVersion", "kind", "meetingID", "status", "revision", "titleSource", "timestamp"])
        #expect(info["title"] == nil)
        #expect(info["notes"] == nil)
        #expect(info["transcript"] == nil)

        let decoded = MeetingLifecycleEvent.from(userInfo: info)
        #expect(decoded == event)

        var wholeSecondInfo = info
        wholeSecondInfo["timestamp"] = "2025-12-29T08:00:00Z"
        #expect(MeetingLifecycleEvent.from(userInfo: wholeSecondInfo)?.timestamp == Date(timeIntervalSince1970: 1_766_995_200))

        var badVersion = info
        badVersion["schemaVersion"] = 99
        #expect(MeetingLifecycleEvent.from(userInfo: badVersion) == nil)
    }

    @Test("Standard mode emits finalized, titled, and updated after durable disk writes")
    func standardLifecycleSequence() async throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }

        let box = EventBox()
        let store = MeetingStore(paths: paths) { event in
            let dir = paths.meetingDirectory(id: event.meetingID, privacyMode: false)
            box.record(
                event,
                manifestURL: dir.appendingPathComponent("manifest.json"),
                markdownURL: dir.appendingPathComponent("meeting.md")
            )
        }

        let started = try await store.startMeeting(
            title: "Meeting", captureMode: .onlineSolo, sttEngine: "test", privacyMode: false, titleSource: .placeholder
        )
        let id = started.meetingID
        try await store.appendTurn(
            TranscriptTurn(isFinal: true, startSec: 1, endSec: 3, track: .system, speaker: "Speaker S1",
                           speakerSource: .diarizer, text: "Hello there", speakerCluster: "system:S1"),
            to: id
        )
        // Recording-phase rename & notes must NOT emit finalized/titled/updated events.
        _ = try await store.saveNotes("Draft note", for: id, privacyMode: false)
        #expect(box.entries.isEmpty)

        // Finalize emits .finalized with manifest.json and meeting.md already on disk.
        let finalized = try await store.finalizeMeeting(id, notes: "Final note", status: .final)
        #expect(box.entries.count == 1)
        #expect(box.entries[0].event.kind == .finalized)
        #expect(box.entries[0].event.meetingID == id)
        #expect(box.entries[0].event.status == .final)
        #expect(box.entries[0].event.revision == finalized.revision)
        #expect(box.entries[0].manifestExists)
        #expect(box.entries[0].markdownExists)

        // Automatic title emits .titled with titleSource == .automatic.
        let titled = try await store.applyAutomaticTitle("Quarterly Review", to: id, privacyMode: false)
        #expect(box.entries.count == 2)
        #expect(box.entries[1].event.kind == .titled)
        #expect(box.entries[1].event.titleSource == .automatic)
        #expect(box.entries[1].event.revision == titled.revision)

        // Manual rename emits .titled with titleSource == .manual.
        let renamed = try await store.renameMeeting(id: id, privacyMode: false, title: "Q4 Strategy Review")
        #expect(box.entries.count == 3)
        #expect(box.entries[2].event.kind == .titled)
        #expect(box.entries[2].event.titleSource == .manual)
        #expect(box.entries[2].event.revision == renamed.revision)

        // Speaker relabel emits .updated.
        let relabeled = try await store.relabelSpeaker(
            in: id, privacyMode: false, clusterLabel: "system:S1", name: "Participant A"
        )
        #expect(box.entries.count == 4)
        #expect(box.entries[3].event.kind == .updated)
        #expect(box.entries[3].event.revision == relabeled.manifest.revision)

        // Completed notes save emits .updated.
        let noted = try await store.saveNotes("Final note + follow-ups", for: id, privacyMode: false)
        #expect(box.entries.count == 5)
        #expect(box.entries[4].event.kind == .updated)
        #expect(box.entries[4].event.revision == noted.revision)
    }

    @Test("Privacy mode and failed meetings emit zero lifecycle events")
    func privacyAndFailedEmitNothing() async throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }

        let box = EventBox()
        let store = MeetingStore(paths: paths) { event in
            let dir = paths.meetingDirectory(id: event.meetingID, privacyMode: false)
            box.record(
                event,
                manifestURL: dir.appendingPathComponent("manifest.json"),
                markdownURL: dir.appendingPathComponent("meeting.md")
            )
        }

        // Private meeting through full lifecycle: must emit ZERO events.
        let priv = try await store.startMeeting(
            title: "Private", captureMode: .onlineSolo, sttEngine: "test", privacyMode: true, titleSource: .placeholder
        )
        try await store.appendTurn(
            TranscriptTurn(isFinal: true, startSec: 1, endSec: 2, track: .system, speaker: "Speaker S1",
                           speakerSource: .diarizer, text: "Confidential", speakerCluster: "system:S1"),
            to: priv.meetingID
        )
        _ = try await store.finalizeMeeting(priv.meetingID, notes: "Private note", status: .final)
        _ = try await store.applyAutomaticTitle("Secret Title", to: priv.meetingID, privacyMode: true)
        _ = try await store.renameMeeting(id: priv.meetingID, privacyMode: true, title: "Renamed Secret")
        _ = try await store.relabelSpeaker(in: priv.meetingID, privacyMode: true, clusterLabel: "system:S1", name: "Participant B")
        _ = try await store.saveNotes("Updated private note", for: priv.meetingID, privacyMode: true)
        #expect(box.entries.isEmpty)

        // Failed standard meeting: must emit ZERO events.
        let failed = try await store.startMeeting(
            title: "Failed", captureMode: .onlineSolo, sttEngine: "test", privacyMode: false
        )
        _ = try await store.finalizeMeeting(failed.meetingID, notes: "", status: .failed)
        #expect(box.entries.isEmpty)
    }
}
