import Darwin
import Foundation
import Testing
@testable import ListenCore

@Suite
struct MeetingStoreTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    @Test
    func archiveValidationAcceptsRegularWAVsAndRejectsRedirectedOrEmptyTracks() throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let id = MeetingID()
        #expect(try paths.archiveTracks(for: id).isEmpty)
        let mic = try WavChunkWriter(paths: paths, id: id, track: .mic)
        let system = try WavChunkWriter(paths: paths, id: id, track: .system)
        let samples: [Int16] = [8_000, -8_000]
        try samples.withUnsafeBufferPointer { try mic.append($0) }
        try mic.close()
        try system.close()

        #expect(try paths.validatedDirectory(mic.url) == mic.url)
        #expect(try paths.archiveTracks(for: id) == [.mic: mic.url])

        try FileManager.default.removeItem(at: system.url)
        try FileManager.default.createSymbolicLink(at: system.url, withDestinationURL: mic.url)
        #expect(throws: StoragePathError.redirectedDirectory) { try paths.archiveTracks(for: id) }
    }

    @Test(arguments: [false, true])
    func testSymlinkedParentAllowsMeetingsAndRejectsInternalLinks(privacyMode: Bool) async throws {
        let temp = TestPaths(parent: URL(fileURLWithPath: "/tmp", isDirectory: true))
        defer { temp.remove() }
        let fileManager = FileManager.default
        let physicalParent = temp.root.appendingPathComponent("physical")
        try fileManager.createDirectory(at: physicalParent, withIntermediateDirectories: true)
        let alias = temp.root.appendingPathComponent("alias")
        try fileManager.createSymbolicLink(at: alias, withDestinationURL: physicalParent)
        let resolved = try #require(physicalParent.path.withCString { realpath($0, nil) })
        let canonicalParent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)

        let paths = try StoragePaths(
            exportRoot: alias.appendingPathComponent("export/nested", isDirectory: true),
            privateRoot: alias.appendingPathComponent("private/nested", isDirectory: true)
        )
        #expect(paths.exportRoot.path == canonicalParent.appendingPathComponent("export/nested").path)
        #expect(paths.privateRoot.path == canonicalParent.appendingPathComponent("private/nested").path)

        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Canonical roots", captureMode: .offlineRoom,
                                                  sttEngine: "local", privacyMode: privacyMode)
        let completed = try await store.finalizeMeeting(started.meetingID)
        let directory = paths.meetingDirectory(id: started.meetingID, privacyMode: privacyMode)
        #expect(completed.status == .final)
        #expect(try readManifest(directory).status == .final)
        #expect(try readEvents(directory).map(\.seq) == [1, 2])

        let redirectedID = MeetingID()
        let redirected = paths.meetingDirectory(id: redirectedID, privacyMode: privacyMode)
        try fileManager.createSymbolicLink(at: redirected, withDestinationURL: directory)
        await #expect(throws: StoragePathError.redirectedDirectory) {
            try await store.startMeeting(id: redirectedID, title: "Redirected", captureMode: .offlineRoom,
                                         sttEngine: "local", privacyMode: privacyMode)
        }
    }

    @Test
    func testAtomicManifestAndMarkdownWithOrderedEvents() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let start = try await store.startMeeting(title: "Example meeting", captureMode: .onlineSolo,
                                                sttEngine: "engine", participants: ["A: B", "O'Neil"], at: epoch)
        let id = start.meetingID
        let directory = paths.meetingDirectory(id: id, privacyMode: false)
        #expect(start.revision == 1)
        #expect(start.status == .recording)
        let initialURL = directory.appendingPathComponent("manifest.json")
        let initialFields = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: initialURL)) as? [String: Any])
        #expect(Set(initialFields.keys) == [
            "schema_version", "meeting_id", "title", "started_at", "ended_at", "privacy_mode",
            "status", "capture_mode", "stt_engine", "participants", "revision", "heartbeat_at",
        ])
        #expect(initialFields["ended_at"] is NSNull)
        let heldOpen = try FileHandle(forReadingFrom: initialURL)
        defer { try? heldOpen.close() }
        try await store.recordHeartbeat(for: id, at: epoch.addingTimeInterval(5))
        let afterHeartbeat = try readManifest(directory)
        #expect(afterHeartbeat.revision == 1)
        #expect(afterHeartbeat.heartbeatAt == epoch.addingTimeInterval(5))
        let oldBytes = try #require(try heldOpen.readToEnd())
        #expect(try MeetingStore.decoder().decode(MeetingManifest.self, from: oldBytes).heartbeatAt == epoch)

        let partial = TranscriptTurn(turnID: "turn-1", isFinal: false, startSec: 0, endSec: 1, track: .mic,
                                     speaker: "Me", speakerSource: .trackDefault, text: "First")
        let final = TranscriptTurn(turnID: "turn-1", startSec: 0, endSec: 2, track: .mic,
                                   speaker: "Me", speakerSource: .trackDefault, text: "First\nmeeting")
        try await store.appendTurn(partial, to: id, at: epoch)
        #expect(try readManifest(directory).revision == 2)
        try await store.appendTurn(final, to: id, at: epoch)
        try await store.appendTurn(final, to: id, at: epoch)
        #expect(try readManifest(directory).revision == 3)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("meeting.md").path))

        let complete = try await store.finalizeMeeting(id, notes: "A note.", at: epoch.addingTimeInterval(10))
        #expect(complete.status == .final)
        #expect(complete.revision == 4)
        #expect(complete.endedAt == epoch.addingTimeInterval(10))
        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown == """
        ---
        source: listen
        document_id: '\(id)'
        title: 'Example meeting'
        meeting_date: '2023-11-14'
        started_at: '2023-11-14T22:13:20Z'
        stt_engine: 'engine'
        participants: ['A: B', 'O''Neil']
        privacy_mode: false
        ---

        ## Notes

        A note.

        ## Transcript

        Me: First meeting

        """)
        let events = try readEvents(directory)
        #expect(events.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(events.map(\.ts) == [epoch, epoch, epoch, epoch, epoch.addingTimeInterval(10)])
        guard case .start(let eventStart) = events[0].payload, case .end(let eventEnd) = events[4].payload else {
            Issue.record("Expected start and end events")
            return
        }
        #expect(eventStart.meetingID == id)
        #expect(eventEnd.totalTurns == 1)
        #expect(eventEnd.status == .final)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(files) == [".active.lock", "manifest.json", "live.jsonl", "meeting.md"])
    }

    @Test
    func testScreenshotsRequireShareIntervalAndHashDistance() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let start = try await store.startMeeting(title: "Private", captureMode: .offlineRoom,
                                                sttEngine: "local", privacyMode: true, at: epoch)
        let id = start.meetingID
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aWZsAAAAASUVORK5CYII="))
        let first = ScreenshotFrame(png: png, differenceHash: 0, appBundle: "viewer")
        let fewBits = ScreenshotFrame(png: png, differenceHash: 0b1111, appBundle: "viewer")
        let manyBits = ScreenshotFrame(png: png, differenceHash: 0b11111, appBundle: "viewer")

        let off = try await store.appendScreenshot(to: id, screenShareActive: false, at: epoch) {
            throw MeetingStoreError.invalidScreenshot
        }
        let saved = try await store.appendScreenshot(to: id, screenShareActive: true, at: epoch) { first }
        let early = try await store.appendScreenshot(to: id, screenShareActive: true, at: epoch.addingTimeInterval(4)) {
            throw MeetingStoreError.invalidScreenshot
        }
        let unchanged = try await store.appendScreenshot(to: id, screenShareActive: true, at: epoch.addingTimeInterval(5)) {
            fewBits
        }
        let changed = try await store.appendScreenshot(to: id, screenShareActive: true, at: epoch.addingTimeInterval(10)) {
            manyBits
        }
        #expect(!off)
        #expect(saved)
        #expect(!early)
        #expect(!unchanged)
        #expect(changed)

        let directory = paths.meetingDirectory(id: id, privacyMode: true)
        let completion = try await store.finalizeMeeting(id)
        #expect(completion.revision == 1)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(try Data(contentsOf: directory.appendingPathComponent("screenshots/shot_0002.png")) == png)
        let events = try readEvents(directory)
        guard case .screenshot(let shot) = events[2].payload else {
            Issue.record("Expected screenshot")
            return
        }
        #expect(shot.path == "screenshots/shot_0002.png")
        #expect(shot.dhash == "000000000000001f")
        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown.contains("privacy_mode: true"))
        #expect(markdown.contains("## Screenshots\n\n![Screenshot](screenshots/shot_0001.png)"))
        #expect(markdown.contains("## Transcript"))
    }

    @Test
    func testRecoveryAcrossRootsTruncatesTornTailAndIsIdempotent() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let standard: URL
        let local: URL
        do {
            let store = MeetingStore(paths: paths)
            let withSpeech = try await store.startMeeting(title: "Interrupted", captureMode: .onlineSolo,
                                                          sttEngine: "engine", at: epoch)
            let withoutSpeech = try await store.startMeeting(title: "Empty", captureMode: .offlineRoom,
                                                             sttEngine: "local", privacyMode: true, at: epoch)
            standard = paths.meetingDirectory(id: withSpeech.meetingID, privacyMode: false)
            local = paths.meetingDirectory(id: withoutSpeech.meetingID, privacyMode: true)
            let oldManifest = try Data(contentsOf: standard.appendingPathComponent("manifest.json"))
            try await store.appendTurn(TranscriptTurn(startSec: 0, endSec: 1, track: .mic, speaker: "Me",
                                                      speakerSource: .trackDefault, text: "Recovered"),
                                       to: withSpeech.meetingID, at: epoch)
            try oldManifest.write(to: standard.appendingPathComponent("manifest.json"))
            var finalizing = try readManifest(local)
            finalizing.status = .finalizing
            try MeetingStore.encoder().encode(finalizing).write(to: local.appendingPathComponent("manifest.json"))
            let journal = try FileHandle(forWritingTo: standard.appendingPathComponent("live.jsonl"))
            _ = try journal.seekToEnd()
            try journal.write(contentsOf: Data("{\"seq\":".utf8))
            try journal.close()
        }

        let recovery = MeetingStore(paths: paths)
        let localOnly = try await recovery.recoverInterruptedMeetings(at: epoch, privateOnly: true)
        #expect(localOnly.map(\.status) == [.failed])
        #expect(try readManifest(standard).status == .recording)
        let remaining = try await MeetingStore.recoverInterruptedMeetings(in: paths, at: epoch)
        #expect(remaining.map(\.status) == [.final])
        #expect(remaining.first?.revision == 2)
        #expect(try readEvents(standard).map(\.seq) == [1, 2, 3])
        #expect(try readEvents(local).map(\.seq) == [1, 2])
        #expect(try String(contentsOf: standard.appendingPathComponent("meeting.md"), encoding: .utf8)
            .hasSuffix("Me: Recovered\n"))
        let repeated = try await MeetingStore.recoverInterruptedMeetings(in: paths)
        #expect(repeated.isEmpty)
    }

    @Test
    func testManifestSymlinkIsRejectedDuringWritesAndRecovery() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Interrupted", captureMode: .offlineRoom,
                                                  sttEngine: "local")
        let directory = paths.meetingDirectory(id: started.meetingID, privacyMode: false)
        let manifest = directory.appendingPathComponent("manifest.json")
        let target = temp.root.appendingPathComponent("outside-manifest.json")
        let original = try Data(contentsOf: manifest)
        try FileManager.default.moveItem(at: manifest, to: target)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: target)

        await #expect(throws: POSIXError(.ELOOP)) {
            try await store.recordHeartbeat(for: started.meetingID)
        }
        await #expect(throws: POSIXError(.ELOOP)) {
            try await MeetingStore.recoverInterruptedMeetings(in: paths)
        }
        #expect(try Data(contentsOf: target) == original)
    }

    private func readManifest(_ directory: URL) throws -> MeetingManifest {
        try MeetingStore.decoder().decode(MeetingManifest.self, from: Data(contentsOf: directory
            .appendingPathComponent("manifest.json")))
    }

    private func readEvents(_ directory: URL) throws -> [LiveEvent] {
        let data = try Data(contentsOf: directory.appendingPathComponent("live.jsonl"))
        #expect(data.last == 10)
        return try data.split(separator: 10).map { try MeetingStore.decoder().decode(LiveEvent.self, from: Data($0)) }
    }
}
