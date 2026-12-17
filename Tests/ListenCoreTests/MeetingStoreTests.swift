import Darwin
import Foundation
import Testing
@testable import ListenCore

@Suite
struct MeetingStoreTests {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    @Test(arguments: [false, true])
    func searchesSavedNotesAndTranscript(privacyMode: Bool) async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Weekly sync", captureMode: .offlineRoom,
                                                   sttEngine: "local", privacyMode: privacyMode)
        let id = started.meetingID
        let turn = TranscriptTurn(turnID: "turn-1", startSec: 0, endSec: 2, track: .mic,
                                  speaker: "Facilitator", speakerSource: .manual, text: "Review the launch plan")
        try await store.appendTurn(turn, to: id)
        let completed = try await store.finalizeMeeting(id, notes: "Check the budget")
        let reopened = MeetingStore(paths: paths)
        #expect(await reopened.meetingContentMatches("BUDGET", in: completed))
        #expect(await reopened.meetingContentMatches("facilitator", in: completed))
        #expect(await reopened.meetingContentMatches("launch plan", in: completed))
        #expect(await !reopened.meetingContentMatches("weekly sync", in: completed))
        #expect(await !reopened.meetingContentMatches("budget", in: started))

        let updated = try await store.saveNotes("Confirm the deadline", for: id, privacyMode: privacyMode)
        #expect(await reopened.meetingContentMatches("deadline", in: updated))
        #expect(await !reopened.meetingContentMatches("budget", in: updated))
    }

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
    func batchesArchiveAvailabilityForFinishedMeetingsInTheirOwnScope(privacyMode: Bool) async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "With audio", captureMode: .offlineRoom,
                                                   sttEngine: "local", privacyMode: privacyMode)
        let silent = try await store.startMeeting(title: "Without audio", captureMode: .offlineRoom,
                                                  sttEngine: "local", privacyMode: privacyMode)
        let mic = try WavChunkWriter(paths: paths, id: started.meetingID, track: .mic)
        let samples: [Int16] = [8_000, -8_000]
        try samples.withUnsafeBufferPointer { try mic.append($0) }
        try mic.close()

        #expect(await store.availableAudioArchives(for: [started, silent]).isEmpty)
        var staleFinished = started
        staleFinished.endedAt = started.startedAt
        staleFinished.status = .final
        #expect(await store.availableAudioArchives(for: [staleFinished]).isEmpty)
        let finished = try await store.finalizeMeeting(started.meetingID)
        let noArchive = try await store.finalizeMeeting(silent.meetingID)
        var wrongScope = MeetingManifest(id: finished.meetingID, title: finished.title, startedAt: finished.startedAt,
            privacyMode: !privacyMode, captureMode: finished.captureMode, sttEngine: finished.sttEngine, participants: [])
        wrongScope.endedAt = finished.endedAt
        wrongScope.status = finished.status

        #expect(await store.availableAudioArchives(for: [finished, noArchive]) == [finished.meetingID])
        #expect(await store.availableAudioArchives(for: [wrongScope]).isEmpty)
        #expect(await store.availableAudioTracks(for: finished) == [.mic])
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
    func markdownCoalescesNearbyTurnsAndKeepsTheSpeakerLineFormat() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let id = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom,
                                              sttEngine: "local", at: epoch).meetingID
        let segments: [(start: Double, end: Double, speaker: String, text: String)] = [
            (0, 1, "Facilitator: Lead", "Find the trans-"),
            (2, 3, "Facilitator: Lead", "transcript—"),
            (13, 14, "Facilitator: Lead", "start here."),
            (15, 16, "Guest", "I found it."),
            (27, 28, "Guest", "Now open it."),
        ]
        let turns = segments.map {
            TranscriptTurn(startSec: $0.start, endSec: $0.end, track: .mic, speaker: $0.speaker,
                           speakerSource: .manual, text: $0.text, speakerCluster: "mic:\($0.speaker)")
        }
        for turn in turns { try await store.appendTurn(turn, to: id, at: epoch) }
        _ = try await store.finalizeMeeting(id, at: epoch.addingTimeInterval(30))

        let directory = paths.meetingDirectory(id: id, privacyMode: false)
        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown.hasSuffix("""
        ## Transcript

        Facilitator꞉ Lead: Find the transcript — start here.
        Guest: I found it.
        Guest: Now open it.

        """))
        #expect(try await store.details(for: id, privacyMode: false)?.turns == turns)
    }

    @Test
    func relabelsAllMatchingLiveTurnsAndOnlyTheSelectedDiarizedCluster() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let id = try await store.startMeeting(title: "Meeting", captureMode: .onlineSharedMic,
                                              sttEngine: "fixture").meetingID
        let turns: [TranscriptTurn] = [
            .init(startSec: 56.9, endSec: 58, track: .system, speaker: "Speaker A", speakerSource: .diarizer,
                  text: "First live turn", speakerCluster: "system:live:56.9:Speaker A"),
            .init(startSec: 60, endSec: 61, track: .system, speaker: "Speaker A", speakerSource: .diarizer,
                  text: "Second live turn", speakerCluster: "system:live:60.0:Speaker A"),
            .init(startSec: 62, endSec: 63, track: .system, speaker: "Speaker B", speakerSource: .diarizer,
                  text: "Other live speaker", speakerCluster: "system:live:62.0:Speaker B"),
            .init(startSec: 64, endSec: 65, track: .mic, speaker: "Speaker A", speakerSource: .diarizer,
                  text: "Other track", speakerCluster: "mic:live:64.0:Speaker A"),
            .init(startSec: 66, endSec: 67, track: .system, speaker: "Speaker A", speakerSource: .diarizer,
                  text: "First diarized cluster", speakerCluster: "system:cluster:S1"),
            .init(startSec: 68, endSec: 69, track: .system, speaker: "Speaker A", speakerSource: .diarizer,
                  text: "Second diarized cluster", speakerCluster: "system:cluster:S2"),
        ]
        for turn in turns { try await store.appendTurn(turn, to: id) }

        let liveCluster = turns[0].speakerGroup
        let live = try await store.relabelSpeaker(in: id, privacyMode: false, clusterLabel: liveCluster, name: "Guest")
        var expected = turns
        for index in 0..<2 {
            expected[index] = turns[index].assigningSpeaker("Guest", source: .manual, cluster: liveCluster)
        }
        #expect(live.turns == expected)

        let diarizedCluster = turns[4].speakerGroup
        let diarized = try await store.relabelSpeaker(in: id, privacyMode: false, clusterLabel: diarizedCluster,
                                                       name: "Facilitator")
        expected[4] = turns[4].assigningSpeaker("Facilitator", source: .manual, cluster: diarizedCluster)
        #expect(diarized.turns == expected)
        _ = try await store.finalizeMeeting(id)
        #expect(try await MeetingStore(paths: paths).details(for: id, privacyMode: false)?.turns == expected)
    }

    @Test(arguments: [false, true])
    func deleteMeetingRemovesOnlyTheSelectedMeetingAndArchive(privacyMode: Bool) async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let fileManager = FileManager.default
        let target = try await store.startMeeting(title: "Target", captureMode: .offlineRoom,
                                                 sttEngine: "local", privacyMode: privacyMode)
        let sibling = try await store.startMeeting(title: "Sibling", captureMode: .offlineRoom,
                                                  sttEngine: "local", privacyMode: privacyMode)
        let targetDirectory = paths.meetingDirectory(id: target.meetingID, privacyMode: privacyMode)
        let screenshots = targetDirectory.appendingPathComponent("screenshots")
        try fileManager.createDirectory(at: screenshots, withIntermediateDirectories: false)
        try Data([1]).write(to: screenshots.appendingPathComponent("shot_0001.png"))
        for meeting in [target, sibling] {
            let mic = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic)
            try mic.close()
            _ = try await store.finalizeMeeting(meeting.meetingID, notes: "Meeting notes")
        }

        try await store.deleteMeeting(id: target.meetingID, privacyMode: !privacyMode)
        #expect(fileManager.fileExists(atPath: paths.audioDirectory(id: target.meetingID).path))

        try await store.deleteMeeting(id: target.meetingID, privacyMode: privacyMode)
        try await store.deleteMeeting(id: target.meetingID, privacyMode: privacyMode)

        let siblingDirectory = paths.meetingDirectory(id: sibling.meetingID, privacyMode: privacyMode)
        #expect(!fileManager.fileExists(atPath: targetDirectory.path))
        #expect(!fileManager.fileExists(atPath: paths.audioDirectory(id: target.meetingID).path))
        #expect(try readManifest(siblingDirectory).meetingID == sibling.meetingID)
        #expect(fileManager.fileExists(atPath: paths.audioDirectory(id: sibling.meetingID).path))
        #expect(try await store.listMeetings().map(\.meetingID) == [sibling.meetingID])
    }

    @Test
    func finalizesOneMeetingWhileAnotherKeepsRecording() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let first = try await store.startMeeting(title: "Planning", captureMode: .offlineRoom,
                                                 sttEngine: "local", at: epoch)
        let firstTurn = TranscriptTurn(turnID: "turn-1", startSec: 0, endSec: 2, track: .mic,
                                       speaker: "Me", speakerSource: .trackDefault, text: "Review the launch plan")
        try await store.appendTurn(firstTurn, to: first.meetingID, at: epoch)

        // Capture for the first meeting has stopped. Its store entry stays open for final STT.
        let second = try await store.startMeeting(title: "Design", captureMode: .offlineRoom,
                                                  sttEngine: "local", at: epoch.addingTimeInterval(10))
        let secondLiveTurn = TranscriptTurn(turnID: "turn-1", isFinal: false, startSec: 0, endSec: 1, track: .mic,
                                            speaker: "Me", speakerSource: .trackDefault, text: "Inspect the prototype")
        try await store.appendTurn(secondLiveTurn, to: second.meetingID, at: epoch.addingTimeInterval(11))
        let firstTail = TranscriptTurn(turnID: "turn-2", startSec: 2, endSec: 4, track: .mic,
                                       speaker: "Me", speakerSource: .trackDefault, text: "Confirm the milestones")
        try await store.appendTurn(firstTail, to: first.meetingID, at: epoch.addingTimeInterval(12))

        let firstEnd = epoch.addingTimeInterval(13)
        let firstNotes = "Check the budget."
        try await store.finalizeMeeting(first.meetingID, notes: firstNotes, status: .failed, at: firstEnd)
        let secondDirectory = paths.meetingDirectory(id: second.meetingID, privacyMode: false)
        let stillRecording = try readManifest(secondDirectory)
        #expect(stillRecording.status == .recording)
        #expect(stillRecording.endedAt == nil)
        #expect(try await store.details(for: second.meetingID, privacyMode: false)?.turns == [secondLiveTurn])
        #expect(!FileManager.default.fileExists(atPath: secondDirectory.appendingPathComponent("meeting.md").path))

        let secondFinalTurn = TranscriptTurn(turnID: "turn-1", startSec: 0, endSec: 3, track: .mic,
                                             speaker: "Me", speakerSource: .trackDefault, text: "Inspect the new prototype")
        try await store.appendTurn(secondFinalTurn, to: second.meetingID, at: epoch.addingTimeInterval(14))
        let secondEnd = epoch.addingTimeInterval(15)
        let secondNotes = "Update the mockups."
        try await store.finalizeMeeting(second.meetingID, notes: secondNotes, status: .final, at: secondEnd)

        let reopened = MeetingStore(paths: paths)
        let expected: [(meeting: MeetingManifest, status: MeetingStatus, endedAt: Date, notes: String,
                        turns: [TranscriptTurn], transcript: String)] = [
            (first, .failed, firstEnd, firstNotes, [firstTurn, firstTail],
             "Me: Review the launch plan Confirm the milestones"),
            (second, .final, secondEnd, secondNotes, [secondFinalTurn], "Me: Inspect the new prototype"),
        ]
        for fixture in expected {
            let id = fixture.meeting.meetingID
            let directory = paths.meetingDirectory(id: id, privacyMode: false)
            let manifest = try readManifest(directory)
            #expect(manifest.meetingID == id)
            #expect(manifest.title == fixture.meeting.title)
            #expect(manifest.status == fixture.status)
            #expect(manifest.endedAt == fixture.endedAt)
            let persisted = try await reopened.details(for: id, privacyMode: false)
            let details = try #require(persisted)
            #expect(details.notes == fixture.notes)
            #expect(details.turns == fixture.turns)
            let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
            #expect(markdown.hasSuffix("## Notes\n\n\(fixture.notes)\n\n## Transcript\n\n\(fixture.transcript)\n"))
        }
    }

    @Test(arguments: [false, true])
    func listMeetingsSkipsMalformedSiblingManifest(privacyMode: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let healthy = try await store.startMeeting(title: "Healthy", captureMode: .offlineRoom,
                                                   sttEngine: "local", privacyMode: privacyMode)
        try await store.finalizeMeeting(healthy.meetingID, notes: "Saved notes")
        let broken = paths.meetingDirectory(id: MeetingID(), privacyMode: privacyMode)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: false)
        try Data("incomplete JSON".utf8).write(to: broken.appendingPathComponent("manifest.json"))

        #expect(try await store.listMeetings().map(\.meetingID) == [healthy.meetingID])
    }

    @Test(arguments: [false, true])
    func deleteMeetingRefusesRedirectedDirectories(privacyMode: Bool) async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let fileManager = FileManager.default
        let meeting = try await store.startMeeting(title: "Keep", captureMode: .offlineRoom,
                                                  sttEngine: "local", privacyMode: privacyMode)
        let id = meeting.meetingID
        _ = try await store.finalizeMeeting(id)
        let directory = paths.meetingDirectory(id: id, privacyMode: privacyMode)
        let redirectedID = MeetingID()
        let redirectedDirectory = paths.meetingDirectory(id: redirectedID, privacyMode: privacyMode)
        try fileManager.createSymbolicLink(at: redirectedDirectory, withDestinationURL: directory)

        await #expect(throws: StoragePathError.redirectedDirectory) {
            try await store.deleteMeeting(id: redirectedID, privacyMode: privacyMode)
        }

        let archive = paths.audioDirectory(id: id)
        try fileManager.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: archive, withDestinationURL: directory)
        await #expect(throws: StoragePathError.redirectedDirectory) {
            try await store.deleteMeeting(id: id, privacyMode: privacyMode)
        }
        #expect(try readManifest(directory).meetingID == id)
        #expect(try fileManager.destinationOfSymbolicLink(atPath: redirectedDirectory.path) == directory.path)
        #expect(try fileManager.destinationOfSymbolicLink(atPath: archive.path) == directory.path)
    }

    @Test
    func deleteMeetingRefusesAnActiveRecording() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let otherStore = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Recording", captureMode: .offlineRoom, sttEngine: "local")
        for deletingStore in [store, otherStore] {
            await #expect(throws: POSIXError(.EBUSY)) {
                try await deletingStore.deleteMeeting(id: meeting.meetingID, privacyMode: false)
            }
        }
        let final = try await store.finalizeMeeting(meeting.meetingID)
        #expect(final.status == .final)
    }

    @Test
    func calendarEventIDSurvivesManifestRoundTrip() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Calendar meeting", captureMode: .offlineRoom,
            sttEngine: "local", participants: ["Participant"], titleSource: .calendar, calendarEventID: "event-1")
        _ = try await store.finalizeMeeting(meeting.meetingID)
        let directory = paths.meetingDirectory(id: meeting.meetingID, privacyMode: false)
        let persisted = try readManifest(directory)
        #expect(persisted.calendarEventID == "event-1")
        #expect(persisted.calendarAttendeeNames == ["Participant"])
        #expect(persisted.titleSource == .calendar)
        #expect(persisted.participants == ["Participant"])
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

    @Test
    func renameSpeakerUpdatesCompletedAndActiveMeetingsAndSkipsUnmatched() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)

        // Completed meeting with matching speaker
        let completed = try await store.startMeeting(title: "Completed Call", captureMode: .onlineSolo,
                                                     sttEngine: "fixture")
        _ = try await store.replaceLiveTurns([
            TranscriptTurn(turnID: "t1", startSec: 0, endSec: 3, track: .mic, speaker: "Me",
                           speakerSource: .trackDefault, text: "Hello."),
            TranscriptTurn(turnID: "t2", startSec: 4, endSec: 8, track: .system, speaker: "Duplicate Guest",
                           speakerSource: .voiceprint, text: "Hi there.", speakerCluster: "system:cluster:1"),
        ], on: .system, in: completed.meetingID)
        _ = try await store.finalizeMeeting(completed.meetingID)

        // Unmatched rename returns nil without changing revision
        let beforeRev = try readManifest(paths.meetingDirectory(id: completed.meetingID, privacyMode: false)).revision
        let untouched = try await store.renameSpeaker(in: completed.meetingID, privacyMode: false,
                                                      from: "Nobody", to: "Canonical Guest")
        #expect(untouched == nil)
        #expect(try readManifest(paths.meetingDirectory(id: completed.meetingID, privacyMode: false)).revision == beforeRev)

        // Case-insensitive rename updates turns, manifest participants, and meeting.md
        let updated = try #require(try await store.renameSpeaker(in: completed.meetingID, privacyMode: false,
                                                                 from: "duplicate guest", to: "Canonical Guest"))
        #expect(updated.manifest.participants == ["Me", "Canonical Guest"])
        let renamedTurn = try #require(updated.turns.first(where: { $0.turnID == "t2" }))
        #expect(renamedTurn.speaker == "Canonical Guest")
        #expect(renamedTurn.speakerSource == .manual)
        #expect(renamedTurn.speakerCluster == "system:cluster:1")
        let md = try String(contentsOf: paths.meetingDirectory(id: completed.meetingID, privacyMode: false)
            .appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(md.contains("Canonical Guest: Hi there."))
        #expect(!md.contains("Duplicate Guest"))

        // Active meeting unmatched rename returns nil without creating/rewriting meeting.md
        let active = try await store.startMeeting(title: "Live Call", captureMode: .onlineSolo, sttEngine: "fixture")
        _ = try await store.replaceLiveTurns([
            TranscriptTurn(turnID: "a1", startSec: 1, endSec: 4, track: .system, speaker: "Duplicate Guest",
                           speakerSource: .manual, text: "Live line.", speakerCluster: "system:live:1"),
        ], on: .system, in: active.meetingID)
        let activeDir = paths.meetingDirectory(id: active.meetingID, privacyMode: false)
        let activeMD = activeDir.appendingPathComponent("meeting.md")
        let hadMarkdownBefore = FileManager.default.fileExists(atPath: activeMD.path)
        let activeUntouched = try await store.renameSpeaker(in: active.meetingID, privacyMode: false,
                                                            from: "Nobody", to: "Canonical Guest")
        #expect(activeUntouched == nil)
        #expect(FileManager.default.fileExists(atPath: activeMD.path) == hadMarkdownBefore)

        // Active meeting rename succeeds
        let activeUpdated = try #require(try await store.renameSpeaker(in: active.meetingID, privacyMode: false,
                                                                       from: "Duplicate Guest", to: "Canonical Guest"))
        #expect(activeUpdated.turns.first?.speaker == "Canonical Guest")
        #expect(activeUpdated.manifest.participants == ["Canonical Guest"])
        #expect(try String(contentsOf: activeMD, encoding: .utf8).contains("Canonical Guest: Live line."))
    }

    @Test
    func defaultCaptureModeEnablesSharedMicForInPersonRoomsWithoutActiveCall() {
        #expect(CaptureMode.defaultForRecording(sharedMicrophoneRoom: false, hasActiveCall: false) == .onlineSharedMic)
        #expect(CaptureMode.defaultForRecording(sharedMicrophoneRoom: false, hasActiveCall: true) == .onlineSolo)
        #expect(CaptureMode.defaultForRecording(sharedMicrophoneRoom: true, hasActiveCall: true) == .onlineSharedMic)
        #expect(CaptureMode.defaultForRecording(sharedMicrophoneRoom: true, hasActiveCall: false) == .onlineSharedMic)
        #expect(!CaptureMode.onlineSolo.isSharedMicrophone)
        #expect(CaptureMode.onlineSharedMic.isSharedMicrophone)
        #expect(CaptureMode.offlineRoom.isSharedMicrophone)
    }

    @Test
    func updateCaptureModePersistsAcrossActiveAndCompletedMeetings() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Room Sync", captureMode: .onlineSolo, sttEngine: "fixture")

        let liveUpdated = try await store.updateCaptureMode(.onlineSharedMic, in: started.meetingID, privacyMode: false)
        #expect(liveUpdated.captureMode == .onlineSharedMic)
        #expect(liveUpdated.revision == started.revision + 1)
        let liveDetails = try await store.details(for: started.meetingID, privacyMode: false)
        #expect(liveDetails?.manifest.captureMode == .onlineSharedMic)

        _ = try await store.finalizeMeeting(started.meetingID)
        let postUpdated = try await store.updateCaptureMode(.onlineSolo, in: started.meetingID, privacyMode: false)
        #expect(postUpdated.captureMode == .onlineSolo)

        let reloaded = try await MeetingStore(paths: paths).details(for: started.meetingID, privacyMode: false)
        #expect(reloaded?.manifest.captureMode == .onlineSolo)
    }

    @Test
    func soloMicResolutionDoesNotPropagateManualLabelToOtherMicTurns() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Room", captureMode: .onlineSharedMic, sttEngine: "fixture")
        let t1 = TranscriptTurn(turnID: "t1", startSec: 0, endSec: 3, track: .mic, speaker: "Alex",
                                speakerSource: .manual, text: "Hello from Alex.", speakerCluster: "mic:cluster:S1")
        let t2 = TranscriptTurn(turnID: "t2", startSec: 4, endSec: 7, track: .mic, speaker: "Mic Speaker S2",
                                speakerSource: .diarizer, text: "Hello from me.", speakerCluster: "mic:cluster:S2")
        _ = try await store.replaceLiveTurns([t1, t2], on: .mic, in: started.meetingID)
        _ = try await store.finalizeMeeting(started.meetingID)
        _ = try await store.updateCaptureMode(.onlineSolo, in: started.meetingID, privacyMode: false)

        let replacements: [String: [TranscriptTurn]] = [
            "t1": [t1.assigningSpeaker("Me", source: .trackDefault, cluster: "mic:me")],
            "t2": [t2.assigningSpeaker("Me", source: .trackDefault, cluster: "mic:me")],
        ]
        let updated = try await store.applyResolvedSpeakers(replacements, to: started.meetingID, privacyMode: false)
        #expect(updated.turns.first { $0.turnID == "t1" }?.speaker == "Alex")
        #expect(updated.turns.first { $0.turnID == "t1" }?.speakerSource == .manual)
        #expect(updated.turns.first { $0.turnID == "t2" }?.speaker == "Me")
        #expect(updated.turns.first { $0.turnID == "t2" }?.speakerSource == .trackDefault)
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
