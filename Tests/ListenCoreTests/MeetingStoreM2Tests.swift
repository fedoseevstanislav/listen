import Darwin
import Foundation
import Testing
@testable import ListenCore

@Suite
struct MeetingStoreM2Tests {
    @Test(arguments: [false, true])
    func liveLockSkipsRecoveryAndReleasesAfterFinalization(privacyMode: Bool) async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let live = MeetingStore(paths: paths)
        let manifest = try await live.startMeeting(title: "Live meeting", captureMode: .offlineRoom,
                                                   sttEngine: "local", privacyMode: privacyMode)
        let id = manifest.meetingID
        let directory = paths.meetingDirectory(id: id, privacyMode: privacyMode)
        let lockURL = directory.appendingPathComponent(".active.lock")
        let fd = open(lockURL.path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }

        #expect(flock(fd, LOCK_EX | LOCK_NB) == -1)
        #expect(errno == EWOULDBLOCK)
        #expect(try await MeetingStore.recoverInterruptedMeetings(in: paths).isEmpty)
        #expect(try await live.details(for: id, privacyMode: privacyMode)?.manifest.status == .recording)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("meeting.md").path))

        try await live.finalizeMeeting(id)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    }

    @Test
    func incompleteTurnsRemainInJournalAndNotesCanBeEdited() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom,
                                                   sttEngine: "local", privacyMode: true)
        let id = meeting.meetingID
        let edited = try await store.saveNotes("- Initial thought", for: id, privacyMode: true)
        #expect(edited.revision == 2)
        try await store.appendTurn(TranscriptTurn(isFinal: false, startSec: 0, endSec: 1, track: .mic,
                                                  speaker: "Me", speakerSource: .trackDefault, text: "Unfinalized"),
                                   to: id)
        try await store.appendTurn(TranscriptTurn(startSec: 2, endSec: 3, track: .mic,
                                                  speaker: "Me", speakerSource: .trackDefault, text: "Finalized"),
                                   to: id)
        let final = try await store.finalizeMeeting(id)
        #expect(final.revision == 4)
        let directory = paths.meetingDirectory(id: id, privacyMode: true)
        let markdownURL = directory.appendingPathComponent("meeting.md")
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        #expect(markdown.contains("- Initial thought"))
        #expect(markdown.contains("Me: Finalized"))
        #expect(!markdown.contains("Unfinalized"))
        let journal = try String(contentsOf: directory.appendingPathComponent("live.jsonl"), encoding: .utf8)
        #expect(journal.contains("Unfinalized"))

        let reopened = MeetingStore(paths: paths)
        let updated = try await reopened.saveNotes("- New note", for: id, privacyMode: true)
        #expect(updated.revision == 5)
        let details = try await reopened.details(for: id, privacyMode: true)
        #expect(details?.notes == "- New note")
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }
}
