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

    @Test(arguments: [false, true])
    func rollingRevisionUsesTheStrongestDraftOverlapForManualLabels(neighborIDUsed: Bool) async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let store = MeetingStore(paths: try temp.make())
        let id = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom,
                                              sttEngine: "local").meetingID
        let manual = TranscriptTurn(isFinal: false, startSec: 1, endSec: 2, track: .mic, speaker: "Assigned",
                                    speakerSource: .manual, text: "First", speakerCluster: "mic:cluster:A")
        let neighbor = TranscriptTurn(isFinal: false, startSec: 0, endSec: 1, track: .mic, speaker: "Speaker B",
                                      speakerSource: .diarizer, text: "Second", speakerCluster: "mic:cluster:B")
        _ = try await store.replaceLiveTurns([neighbor, manual], on: .mic, in: id)
        let leading = TranscriptTurn(isFinal: false, startSec: 0, endSec: 0.4, track: .mic, speaker: "Me",
                                     speakerSource: .trackDefault, text: "Leading", speakerCluster: "mic:live:draft")
        let revised = TranscriptTurn(isFinal: false, startSec: neighborIDUsed ? 0.4 : 0, endSec: 1.02,
                                     track: .mic, speaker: "Me",
                                     speakerSource: .trackDefault, text: "Revised", speakerCluster: "mic:live:draft")
        let trailing = TranscriptTurn(isFinal: false, startSec: 1.02, endSec: 2, track: .mic, speaker: "Me",
                                      speakerSource: .trackDefault, text: "Trailing", speakerCluster: "mic:live:draft")
        _ = try await store.replaceLiveTurns(neighborIDUsed ? [leading, revised, trailing] : [revised, trailing],
                                             on: .mic, in: id)

        let details = try #require(try await store.details(for: id, privacyMode: false))
        #expect(details.turns.first?.turnID == neighbor.turnID)
        #expect(details.turns.map(\.speaker) == (neighborIDUsed ? ["Speaker B", "Speaker B", "Assigned"]
                                                                : ["Speaker B", "Assigned"]))
        #expect(details.turns.last?.speakerSource == .manual)
    }

    @Test
    func reopeningRejectsTurnDeletionAfterEnd() async throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let store = MeetingStore(paths: paths)
        let id = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom,
                                              sttEngine: "local").meetingID
        let turn = TranscriptTurn(startSec: 0, endSec: 1, track: .mic, speaker: "Me",
                                  speakerSource: .trackDefault, text: "Recorded", speakerCluster: "mic:me")
        try await store.appendTurn(turn, to: id)
        try await store.finalizeMeeting(id)

        let journal = paths.meetingDirectory(id: id, privacyMode: false).appendingPathComponent("live.jsonl")
        let events = try Data(contentsOf: journal).split(separator: 10)
        let deletion = LiveEvent(seq: events.count + 1, ts: Date(),
                                 payload: .replaceTurns(.init(removedTurnIDs: [turn.turnID], turns: [])))
        let handle = try FileHandle(forWritingTo: journal)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: MeetingStore.encoder().encode(deletion) + Data([10]))

        let reopened = MeetingStore(paths: paths)
        await #expect(throws: MeetingStoreError.invalidJournal) {
            try await reopened.details(for: id, privacyMode: false)
        }
    }
}
