import Foundation
import Testing
@testable import ListenCore

@Suite
struct ArchiveTranscriberTests {
    private actor Speech: STTProvider {
        nonisolated let id = "fixture"
        nonisolated let isCloud: Bool
        private(set) var inputs: [Data] = []

        init(cloud: Bool = false) { isCloud = cloud }

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) throws -> [TranscriptTurn] {
            let pcm = Data(try Data(contentsOf: wavURL).dropFirst(WavChunkWriter.headerByteCount))
            inputs.append(pcm)
            if isCloud { return [turn(track, 0, 1, "Cloud")] }
            let start = pcm.withUnsafeBytes { Int($0.loadUnaligned(as: Int16.self)) - 1_000 }
            let count = pcm.count / FlushedWAV.bytesPerSecond
            switch (start, count) {
            case (0, 8): return [turn(track, 0.5, 1, "Draft"), turn(track, 4, 5, "Obsolete")]
            case (0, 16), (0, 32):
                return [turn(track, 0.5, 1, "Revised"), turn(track, 10, 11, "Trailing")]
            case (8, 26): return [turn(track, 2, 3, "Trailing revised"), turn(track, 25, 26, "Last")]
            default:
                Issue.record("Unexpected local audio range")
                return []
            }
        }

        private func turn(_ track: AudioTrack, _ start: Double, _ end: Double, _ text: String) -> TranscriptTurn {
            TranscriptTurn(startSec: start, endSec: end, track: track, speaker: "Me", speakerSource: .trackDefault,
                           text: text, words: [.init(startSec: start, endSec: end, text: text)])
        }
    }

    private struct SplitSpeech: STTProvider {
        let id = "fixture"
        let isCloud = false

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) throws -> [TranscriptTurn] {
            let pcmBytes = try Data(contentsOf: wavURL).count - WavChunkWriter.headerByteCount
            let revised = pcmBytes == 16 * FlushedWAV.bytesPerSecond
            let words: [TranscriptWord] = [
                .init(startSec: 0.5, endSec: 0.8, text: "Start"),
                .init(startSec: 0.9, endSec: 1.2, text: revised ? "there." : "here."),
                .init(startSec: 1.5, endSec: 1.8, text: "Sounds"),
                .init(startSec: 1.9, endSec: 2.2, text: revised ? "great." : "good."),
            ]
            return [TranscriptTurn(startSec: 0.5, endSec: 2.2, track: track, speaker: "Me",
                                   speakerSource: .trackDefault, text: words.map(\.text).joined(separator: " "),
                                   words: words)]
        }
    }

    private struct SplitDiarizer: DiarizationProvider {
        func diarize(wavURL: URL, track: AudioTrack) -> DiarizationResult {
            .init(segments: [.init(startSec: 0, endSec: 1.35, clusterLabel: "A"),
                             .init(startSec: 1.35, endSec: 3, clusterLabel: "B")])
        }
    }

    @Test(arguments: [false, true])
    func localTailRevisesCommitsAndReplaysWithoutDuplicates(stopped: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let speech = Speech()
        let notes = "Keep the recording notes."
        var expected: [TranscriptTurn] = []
        do {
            let store = MeetingStore(paths: paths)
            let recording = try await store.startMeeting(id: id, title: "Meeting", captureMode: .offlineRoom,
                                                         sttEngine: speech.id, privacyMode: true)
            let worker = ArchiveTranscriber(paths: paths, meeting: recording,
                                           dispatcher: STTDispatcher(provider: speech), store: store)
            let clock = ContinuousClock.now
            let writer = try WavChunkWriter(paths: paths, id: id, track: .mic, now: clock)
            try append(seconds: 0..<8, to: writer, at: clock + .seconds(2))
            _ = try await worker.transcribeAvailable()
            let first = try #require(try await store.details(for: id, privacyMode: true))
            #expect(first.turns.map(\.text) == ["Draft", "Obsolete"])
            #expect(first.turns.allSatisfy { !$0.isFinal })
            try await store.saveNotes(notes, for: id, privacyMode: true)
            let group = try #require(first.turns.first?.speakerGroup)
            _ = try await store.relabelSpeaker(in: id, privacyMode: true, clusterLabel: group, name: "Assigned")

            try append(seconds: 8..<16, to: writer, at: clock + .seconds(4))
            _ = try await worker.transcribeAvailable()
            let revision = try #require(try await store.details(for: id, privacyMode: true))
            #expect(revision.turns.map(\.text) == ["Revised", "Trailing"])
            #expect(revision.turns.first?.turnID == first.turns.first?.turnID)
            #expect(revision.turns.first?.speaker == "Assigned")
            #expect(revision.turns.first?.speakerSource == .manual)

            try append(seconds: 16..<32, to: writer, at: clock + .seconds(6))
            _ = try await worker.transcribeAvailable()
            let live = try #require(try await store.details(for: id, privacyMode: true))
            #expect(live.turns.map { $0.isFinal } == [true, false])
            #expect(live.turns.map(\.turnID) == revision.turns.map(\.turnID))

            if stopped {
                try append(seconds: 32..<34, to: writer, at: clock + .seconds(8))
                try writer.close()
                expected = try await worker.transcribeAvailable(final: true)
                #expect(expected.map(\.text) == ["Revised", "Trailing revised", "Last"])
                #expect(expected.map(\.startSec) == [0.5, 10, 33])
                #expect(expected.map { $0.words?.first?.startSec } == [0.5, 10, 33])
                #expect(expected.map { $0.words?.first?.endSec } == [1, 11, 34])
                _ = try await store.finalizeMeeting(id)
            } else {
                try writer.close()
                expected = live.turns.map { $0.withID($0.turnID, isFinal: true) }
                let journal = paths.meetingDirectory(id: id, privacyMode: true).appendingPathComponent("live.jsonl")
                let handle = try FileHandle(forWritingTo: journal)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("{\"seq\":".utf8))
                try handle.close()
            }
        }
        let reopened = MeetingStore(paths: paths)
        if !stopped { #expect(try await reopened.recoverInterruptedMeetings().count == 1) }
        let details = try #require(try await reopened.details(for: id, privacyMode: true))
        #expect(details.turns == expected)
        #expect(details.turns.allSatisfy { $0.isFinal })
        #expect(Set(details.turns.map(\.turnID)).count == details.turns.count)
        #expect(details.notes == notes)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    @Test(arguments: [false, true], [false, true])
    func splitLiveDraftsReviseAndFinalizeWithoutDuplicates(revise: Bool, recover: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let expected: [TranscriptTurn]
        do {
            let store = MeetingStore(paths: paths)
            let speech = SplitSpeech()
            let recording = try await store.startMeeting(id: id, title: "Meeting", captureMode: .offlineRoom,
                                                         sttEngine: speech.id, privacyMode: true)
            let worker = ArchiveTranscriber(paths: paths, meeting: recording,
                                           dispatcher: STTDispatcher(provider: speech), store: store)
            let clock = ContinuousClock.now
            let writer = try WavChunkWriter(paths: paths, id: id, track: .mic, now: clock)
            try append(seconds: 0..<8, to: writer, at: clock + .seconds(2))
            let drafts = try await worker.transcribeAvailable()
            #expect(drafts.count == 1)
            let draft = try #require(drafts.first)
            #expect(!draft.isFinal)

            let resolver = HybridSpeakerResolver(diarizer: SplitDiarizer(), voiceprints: try VoiceprintStore(paths: paths),
                                                 meetings: store)
            let split = try #require(try await resolver.resolveLiveAndApply(to: id, privacyMode: true, paths: paths,
                attendeeHints: [], zoomHints: [], threshold: VoiceprintStore.defaultMatchThreshold)).meeting.turns
            #expect(split.map(\.text) == ["Start here.", "Sounds good."])
            #expect(split.map(\.speaker) == ["Speaker A", "Speaker B"])
            #expect(split.allSatisfy { !$0.isFinal })
            #expect(split.first?.turnID == draft.turnID)
            #expect(Set(split.map(\.turnID)).count == 2)

            if revise {
                try append(seconds: 8..<16, to: writer, at: clock + .seconds(4))
                _ = try await worker.transcribeAvailable()
            }
            let live = try #require(try await store.details(for: id, privacyMode: true))
            let expectedTexts = revise ? ["Start there.", "Sounds great."] : ["Start here.", "Sounds good."]
            #expect(live.turns.map(\.text) == expectedTexts)
            #expect(live.turns.map(\.speaker) == ["Speaker A", "Speaker B"])
            #expect(live.turns.map(\.turnID) == split.map(\.turnID))
            expected = live.turns.map { $0.withID($0.turnID, isFinal: true) }

            try writer.close()
            if !recover { try await store.finalizeMeeting(id) }
        }
        let reopened = MeetingStore(paths: paths)
        if recover { #expect(try await reopened.recoverInterruptedMeetings().count == 1) }
        let details = try #require(try await reopened.details(for: id, privacyMode: true))
        #expect(details.manifest.status == .final)
        #expect(details.turns == expected)
        #expect(details.turns.count == 2)
        #expect(details.turns.allSatisfy { $0.isFinal })
        #expect(Set(details.turns.map(\.turnID)).count == details.turns.count)
    }

    @Test
    func cloudCutsAtSilenceAndUploadsEachSampleOnce() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = Speech(cloud: true)
        let recording = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: speech.id)
        let id = recording.meetingID
        let worker = ArchiveTranscriber(paths: paths, meeting: recording,
                                       dispatcher: STTDispatcher(provider: speech), store: store)
        let clock = ContinuousClock.now
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic, now: clock)
        let sampleRate = WavChunkWriter.sampleRate
        let samples: [Int16] = (0..<(27 * sampleRate)).map { index in
            let second = index / sampleRate
            return second == 13 ? 0 : Int16(1_000 + second)
        }
        try Array(samples.prefix(20 * sampleRate)).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(2))
        }
        _ = try await worker.transcribeAvailable()
        let first = try #require(await speech.inputs.first)
        #expect(first.count == Int(13.5 * Double(FlushedWAV.bytesPerSecond)))
        #expect(first.suffix(1_000).allSatisfy { $0 == 0 })
        try Array(samples.dropFirst(20 * sampleRate)).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(4))
        }
        _ = try await worker.transcribeAvailable()
        #expect(await speech.inputs.count == 1)

        try writer.close()
        let final = try await worker.transcribeAvailable(final: true)
        let inputs = await speech.inputs
        #expect(inputs.count == 2)
        #expect(Data(inputs.joined()) == samples.withUnsafeBytes { Data($0) })
        #expect(final.map(\.startSec) == [0, 13.5])
        #expect(final.allSatisfy { $0.isFinal })
    }

    @Test
    func privateArchiveBlocksInjectedCloudProvider() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = Speech(cloud: true)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom,
                                                   sttEngine: speech.id, privacyMode: true)
        let writer = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic)
        try append(seconds: 0..<2, to: writer, at: .now)
        try writer.close()
        let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                                       dispatcher: STTDispatcher(provider: speech), store: store)
        await #expect(throws: PrivacyModeBlockedError(operation: "STT:fixture")) {
            try await worker.transcribeAvailable(final: true)
        }
        #expect(await speech.inputs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    private func append(seconds: Range<Int>, to writer: WavChunkWriter, at time: ContinuousClock.Instant) throws {
        let samples = seconds.flatMap { Array(repeating: Int16(1_000 + $0), count: WavChunkWriter.sampleRate) }
        try samples.withUnsafeBufferPointer { try writer.append($0, now: time) }
    }
}
