import Foundation
import Testing
@testable import ListenCore

@Suite
struct ArchiveTranscriberTests {
    private actor Speech: STTProvider {
        nonisolated let id = "fixture"
        nonisolated let isCloud: Bool
        private(set) var inputs: [Data] = []
        private(set) var captureModes: [CaptureMode] = []

        init(cloud: Bool = false) { isCloud = cloud }

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) throws -> [TranscriptTurn] {
            let pcm = Data(try Data(contentsOf: wavURL).dropFirst(WavChunkWriter.headerByteCount))
            inputs.append(pcm)
            captureModes.append(captureMode)
            if isCloud { return [turn(track, 0.3, 0.4, "Cloud")] }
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

    private actor ContinuationSpeech: STTProvider {
        nonisolated let id = "continuation-fixture"
        nonisolated let isCloud: Bool
        private(set) var inputs: [AudioTrack: Data] = [:]
        private(set) var privacyModes: [Bool] = []

        init(cloud: Bool) { isCloud = cloud }

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) throws -> [TranscriptTurn] {
            inputs[track, default: Data()].append(try Data(contentsOf: wavURL).dropFirst(44))
            privacyModes.append(privacyMode)
            return [TranscriptTurn(startSec: 0.25, endSec: 0.75, track: track, speaker: "Speaker",
                                   speakerSource: .trackDefault, text: "Continued",
                                   words: [.init(startSec: 0.25, endSec: 0.75, text: "Continued")])]
        }
    }

    @Test(arguments: [false, true], [false, true])
    func continuationKeepsOriginalMeetingAndTranscribesOnlyAppendedSamples(privacy: Bool, recover: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let resumedAt = date.addingTimeInterval(100)
        let stoppedAt = resumedAt.addingTimeInterval(20)
        let notes = "Keep the original notes."
        let title = "Quarterly planning"
        let speech = ContinuationSpeech(cloud: !privacy)
        let prior = TranscriptTurn(startSec: 0.5, endSec: 1, track: .mic, speaker: "Original",
                                   speakerSource: .manual, text: "Original discussion", speakerCluster: "mic:original")
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let newPNG = png + Data([1])
        let first = MeetingStore(paths: paths)
        _ = try await first.startMeeting(id: id, title: title, captureMode: .onlineSharedMic,
            sttEngine: speech.id, privacyMode: privacy, titleSource: .manual, at: date)
        try await first.appendTurn(prior, to: id, at: date.addingTimeInterval(1))
        try await first.appendScreenshot(to: id, screenShareActive: true, at: date.addingTimeInterval(2)) {
            ScreenshotFrame(png: png, differenceHash: 0, appBundle: "meeting")
        }
        for track in WavChunkWriter.Track.allCases {
            let writer = try WavChunkWriter(paths: paths, id: id, track: track)
            try append(seconds: 0..<3, to: writer, at: .now)
            try writer.close()
        }
        let completed = try await first.finalizeMeeting(id, notes: notes, status: recover ? .failed : .final,
                                                       at: date.addingTimeInterval(3))
        let sweeper = AudioArchiveSweeper(paths: paths, store: try VoiceprintStore(paths: paths))
        try await sweeper.registerExistingArchive(meetingID: id, retention: .week,
                                                  createdAt: date.addingTimeInterval(-8 * 86_400))

        do {
            let store = MeetingStore(paths: paths)
            let meeting = try await store.reopenMeeting(id: id, privacyMode: privacy, at: resumedAt)
            #expect(meeting.meetingID == id)
            #expect(meeting.status == .recording)
            #expect(meeting.endedAt == nil)
            #expect(meeting.startedAt == completed.startedAt)
            #expect(meeting.revision == completed.revision + 1)
            #expect(meeting.privacyMode == privacy)
            await #expect(throws: MeetingStoreError.notRecording) {
                try await store.reopenMeeting(id: id, privacyMode: privacy)
            }
            #expect(try await first.recoverInterruptedMeetings(at: stoppedAt).isEmpty)
            try await sweeper.sweepExpired(now: resumedAt)
            let reopened = try #require(try await store.details(for: id, privacyMode: privacy))
            #expect(reopened.turns == [prior])
            #expect(reopened.notes == notes)
            #expect(reopened.screenshotURLs.count == 1)
            try await store.appendScreenshot(to: id, screenShareActive: true, at: resumedAt) {
                ScreenshotFrame(png: newPNG, differenceHash: .max, appBundle: "meeting")
            }

            let mic = CaptureFeed(rate: 16_000)
            let system = CaptureFeed(rate: 16_000)
            let writer = try AudioArchiveDrain(paths: paths, id: id, micFeed: mic, systemEnabled: true,
                                               appending: true, minimumStartSec: prior.endSec)
            #expect(writer.initialOffsets == [.mic: 96_000, .system: 96_000])
            try writer.setSystemFeed(system)
            let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                dispatcher: STTDispatcher(provider: speech), store: store, initialOffsets: writer.initialOffsets)
            #expect(try await worker.transcribeAvailable().isEmpty)
            #expect(await speech.inputs.isEmpty)
            let input = [Float](repeating: 0.5, count: 16_000)
            for feed in [mic, system] {
                _ = input.withUnsafeBufferPointer { feed.write(from: $0.baseAddress!, count: $0.count) }
            }
            try writer.stop()
            for track in WavChunkWriter.Track.allCases {
                let url = paths.audioDirectory(id: id).appendingPathComponent(track.rawValue)
                let bytes = try Data(contentsOf: url)
                #expect(bytes.prefix(44) == WavChunkWriter.header(dataBytes: 128_000))
                #expect(bytes.count == 128_044)
            }
            if privacy {
                let cloud = ContinuationSpeech(cloud: true)
                let blocked = ArchiveTranscriber(paths: paths, meeting: meeting,
                    dispatcher: STTDispatcher(provider: cloud), store: store, initialOffsets: writer.initialOffsets)
                await #expect(throws: PrivacyModeBlockedError(operation: "STT:continuation-fixture")) {
                    try await blocked.transcribeAvailable(final: true)
                }
                #expect(await cloud.inputs.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
            }
            _ = try await worker.transcribeAvailable(final: true)
            if !recover { _ = try await store.finalizeMeeting(id, at: stoppedAt) }
        }

        let replay = MeetingStore(paths: paths)
        if recover { #expect(try await replay.recoverInterruptedMeetings(at: stoppedAt).count == 1) }
        let details = try #require(try await replay.details(for: id, privacyMode: privacy))
        #expect(details.manifest.status == .final)
        #expect(details.manifest.endedAt == stoppedAt)
        #expect(details.manifest.title == title)
        #expect(details.manifest.titleSource == .manual)
        #expect(details.notes == notes)
        #expect(details.turns.first == prior)
        #expect(details.turns.map(\.startSec) == [0.5, 3.25, 3.25])
        #expect(details.turns.dropFirst().allSatisfy { $0.isFinal && $0.words?.first?.endSec == 3.75 })
        #expect(Set(details.turns.dropFirst().map(\.track)) == [.mic, .system])
        #expect(try details.screenshotURLs.map { try Data(contentsOf: $0) } == [png, newPNG])
        let appendPCM = Array(repeating: Int16(16_384), count: 16_000).withUnsafeBytes { Data($0) }
        let inputs = await speech.inputs
        #expect(inputs == [.mic: appendPCM, .system: appendPCM])
        #expect(await speech.privacyModes == [privacy, privacy])
        #expect(FileManager.default.fileExists(atPath: paths.exportRoot.path) == !privacy)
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
    func cloudWaitsForTwentyTwoSecondsBeforeUsingATrailingValley() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = Speech(cloud: true)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: speech.id)
        let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                                       dispatcher: STTDispatcher(provider: speech), store: store)
        let clock = ContinuousClock.now
        let writer = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic, now: clock)
        let sampleRate = WavChunkWriter.sampleRate
        let earlyPause = (13 * sampleRate)..<(14 * sampleRate)
        let cut = 25 * sampleRate + sampleRate / 2
        // This pause is short enough that 300 ms of upload padding reaches the cut on both sides.
        let halfPause = sampleRate / 5
        let laterPause = (cut - halfPause)..<(cut + halfPause)
        let samples = (0..<(27 * sampleRate)).map { index in
            earlyPause.contains(index) || laterPause.contains(index) ? Int16(0) : Int16(1_000)
        }

        let beforeReady = 22 * sampleRate - EnergyVAD.frameSamples
        try Array(samples.prefix(beforeReady)).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(2))
        }
        #expect(try await worker.transcribeAvailable().isEmpty)
        #expect(await speech.inputs.isEmpty)

        try Array(samples[beforeReady..<(24 * sampleRate)]).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(4))
        }
        #expect(try await worker.transcribeAvailable().isEmpty)
        #expect(await speech.inputs.isEmpty)

        try Array(samples.dropFirst(24 * sampleRate)).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(6))
        }
        #expect(try await worker.transcribeAvailable().map(\.startSec) == [0.3])
        let firstChunk = Array(samples.prefix(cut)).withUnsafeBytes { Data($0) }
        #expect(await speech.inputs == [firstChunk])

        try writer.close()
        _ = try await worker.transcribeAvailable(final: true)
        let secondChunk = Array(samples.dropFirst(cut)).withUnsafeBytes { Data($0) }
        #expect(await speech.inputs == [firstChunk, secondChunk])
    }

    @Test
    func cloudFindsValleyInTrailingTenSecondsAndTrimsBothChunks() async throws {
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
        let samples: [Int16] = (0..<(48 * sampleRate)).map { index in
            let second = index / sampleRate
            return (3..<30).contains(second) || (32..<44).contains(second) ? Int16(1_000 + second) : 0
        }
        try Array(samples.prefix(40 * sampleRate)).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(2))
        }
        let live = try await worker.transcribeAvailable()
        #expect(live.map(\.startSec) == [3])
        let first = try #require(await speech.inputs.first)
        let pad = 15 * EnergyVAD.frameSamples
        let firstRange = (3 * sampleRate - pad)..<(30 * sampleRate + pad)
        #expect(first == Array(samples[firstRange]).withUnsafeBytes { Data($0) })
        #expect(try await worker.transcribeAvailable().isEmpty)
        try Array(samples.dropFirst(40 * sampleRate)).withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(4))
        }
        try writer.close()
        let final = try await worker.transcribeAvailable(final: true)
        let inputs = await speech.inputs
        #expect(inputs.count == 2)
        let secondRange = (32 * sampleRate - pad)..<(44 * sampleRate + pad)
        #expect(inputs.last == Array(samples[secondRange]).withUnsafeBytes { Data($0) })
        #expect(final.map(\.startSec) == [3, 32])
        let last = try #require(final.last)
        #expect(abs(last.endSec - 32.1) < 0.000_001)
        #expect(last.words?.first?.startSec == last.startSec)
        #expect(last.words?.last?.endSec == last.endSec)
        #expect(final.allSatisfy { $0.isFinal })
        _ = try await worker.transcribeAvailable(final: true)
        #expect(await speech.inputs.count == 2)
    }

    @Test
    func cloudForcesCutAtFortySecondsOfContinuousSpeech() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = Speech(cloud: true)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: speech.id)
        let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                                       dispatcher: STTDispatcher(provider: speech), store: store)
        let clock = ContinuousClock.now
        let writer = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic, now: clock)
        try append(seconds: 0..<39, to: writer, at: clock + .seconds(2))
        #expect(try await worker.transcribeAvailable().isEmpty)
        #expect(await speech.inputs.isEmpty)
        try append(seconds: 39..<40, to: writer, at: clock + .seconds(4))
        #expect(try await worker.transcribeAvailable().map(\.startSec) == [0.3])
        try append(seconds: 40..<41, to: writer, at: clock + .seconds(6))
        try writer.close()
        let turns = try await worker.transcribeAvailable(final: true)
        let inputs = await speech.inputs
        #expect(inputs.map(\.count) == [40, 1].map { $0 * FlushedWAV.bytesPerSecond })
        #expect(turns.map(\.startSec) == [0.3, 40.3])
        #expect(turns.map(\.endSec) == [0.4, 40.4])
    }

    @Test(arguments: [1, 2, 3, 4, 5, 6], [false, true])
    func cloudRequiresSustainedSpeech(voicedFrames: Int, final: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = Speech(cloud: true)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: speech.id)
        let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                                       dispatcher: STTDispatcher(provider: speech), store: store)
        let clock = ContinuousClock.now
        let writer = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic, now: clock)
        let sampleRate = WavChunkWriter.sampleRate
        let duration = final ? 2 : 22
        let voice = sampleRate..<(sampleRate + voicedFrames * EnergyVAD.frameSamples)
        let samples = (0..<(duration * sampleRate)).map { voice.contains($0) ? Int16(12_000) : 0 }
        try samples.withUnsafeBufferPointer { try writer.append($0, now: clock + .seconds(2)) }
        if final { try writer.close() }

        let turns = try await worker.transcribeAvailable(final: final)
        let shouldUpload = voicedFrames >= 5
        let inputs = await speech.inputs
        #expect(turns.map(\.startSec) == (shouldUpload ? [1] : []))
        let paddedBytes = (voicedFrames + 30) * EnergyVAD.frameSamples * 2
        #expect(inputs.map(\.count) == (shouldUpload ? [paddedBytes] : []))
        if !final {
            try writer.close()
            _ = try await worker.transcribeAvailable(final: true)
            #expect(await speech.inputs == inputs)
        }
    }

    @Test
    func cloudCompactsInteriorSilenceAndSplitsTurnsAcrossSplicedGaps() throws {
        let bytesPerSec = FlushedWAV.bytesPerSecond
        let sampleRate = WavChunkWriter.sampleRate
        // 30s chunk: speech at 2..5s, 15s interior silence (5..20s), speech at 20..23s.
        var samples = [Int16](repeating: 0, count: 30 * sampleRate)
        for i in (2 * sampleRate)..<(5 * sampleRate) { samples[i] = 12_000 }
        for i in (20 * sampleRate)..<(23 * sampleRate) { samples[i] = 12_000 }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let vad = EnergyVAD()
        let energies = vad.frameEnergies(in: pcm)
        let threshold = Double(vad.threshold * vad.threshold)

        let compacted = try #require(SpeechCompactor.compact(
            pcm: pcm,
            energies: energies,
            frameCount: energies.count,
            threshold: threshold,
            cut: pcm.count,
            baseOffsetBytes: 10 * bytesPerSec
        ))
        // Two islands: [1.7..5.3s] (3.6s) + [19.7..23.3s] (3.6s) = 7.2s uploaded instead of 21.6s!
        #expect(compacted.segments.count == 2)
        #expect(compacted.pcm.count == Int((7.2 * Double(bytesPerSec)).rounded()))
        #expect(abs(compacted.segments[0].originalStartSec - 11.7) < 0.01)
        #expect(abs(compacted.segments[1].originalStartSec - 29.7) < 0.01)

        // Single returned turn spanning both islands must split cleanly so it never bridges the 15s silence gap.
        let bridgedTurn = TranscriptTurn(
            turnID: "bridged-1",
            startSec: 0.3,
            endSec: 6.9,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "First island. Second island.",
            words: [
                TranscriptWord(startSec: 0.3, endSec: 0.9, text: "First"),
                TranscriptWord(startSec: 1.0, endSec: 1.5, text: "island."),
                TranscriptWord(startSec: 3.9, endSec: 4.5, text: "Second"),
                TranscriptWord(startSec: 4.6, endSec: 5.2, text: "island."),
            ]
        )
        let remapped = SpeechCompactor.remapTurns(
            [bridgedTurn],
            segments: compacted.segments,
            track: .mic,
            needsDiarization: false
        )
        #expect(remapped.count == 2)
        #expect(remapped[0].text == "First island.")
        #expect(abs(remapped[0].startSec - 12.0) < 0.02)
        #expect(abs(remapped[0].endSec - 13.2) < 0.02)
        #expect(remapped[1].text == "Second island.")
        #expect(abs(remapped[1].startSec - 30.0) < 0.02)
        #expect(abs(remapped[1].endSec - 31.3) < 0.02)

        // Wordless turn ending right on the splice boundary (3.6s) must stay in segment 0, never jumping to segment 1.
        let boundaryTurn = TranscriptTurn(
            turnID: "boundary-1",
            startSec: 0.3,
            endSec: 3.6,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Ends at splice.",
            words: nil
        )
        let remappedBoundary = SpeechCompactor.remapTurns(
            [boundaryTurn],
            segments: compacted.segments,
            track: .mic,
            needsDiarization: false
        )
        #expect(remappedBoundary.count == 1)
        #expect(abs(remappedBoundary[0].startSec - 12.0) < 0.02)
        #expect(abs(remappedBoundary[0].endSec - 15.3) < 0.02)

        // Wordless turn spanning across the spliced gap must split rather than bridge the removed 15s silence.
        let wordlessBridged = TranscriptTurn(
            turnID: "wordless-1",
            startSec: 0.3,
            endSec: 6.9,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Alpha beta gamma delta",
            words: nil
        )
        let remappedWordless = SpeechCompactor.remapTurns(
            [wordlessBridged],
            segments: compacted.segments,
            track: .mic,
            needsDiarization: false
        )
        #expect(remappedWordless.count == 2)
        #expect(remappedWordless[0].text == "Alpha beta")
        #expect(abs(remappedWordless[0].startSec - 12.0) < 0.02)
        #expect(abs(remappedWordless[0].endSec - 15.3) < 0.02)
        #expect(remappedWordless[1].text == "gamma delta")
        #expect(abs(remappedWordless[1].startSec - 29.7) < 0.02)
        #expect(abs(remappedWordless[1].endSec - 33.0) < 0.02)

        // Non-monotonic word timestamps must still yield turn bounds enclosing every word in the slice.
        let nonMonotonic = TranscriptTurn(
            turnID: "nonmono-1",
            startSec: 0.3,
            endSec: 2.0,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Mid Early Late Mid2",
            words: [
                TranscriptWord(startSec: 0.8, endSec: 1.0, text: "Mid"),
                TranscriptWord(startSec: 0.3, endSec: 0.5, text: "Early"),
                TranscriptWord(startSec: 1.8, endSec: 2.2, text: "Late"),
                TranscriptWord(startSec: 1.1, endSec: 1.3, text: "Mid2"),
            ]
        )
        let remappedNonMono = SpeechCompactor.remapTurns(
            [nonMonotonic],
            segments: compacted.segments,
            track: .mic,
            needsDiarization: false
        )
        #expect(remappedNonMono.count == 1)
        #expect(abs(remappedNonMono[0].startSec - 12.0) < 0.02)
        #expect(abs(remappedNonMono[0].endSec - 13.9) < 0.02)
    }

    @Test
    func cloudCompactorPreservesShortIslandsAndSkipsCopyWhenUnchanged() throws {
        let bytesPerSec = FlushedWAV.bytesPerSecond
        let sampleRate = WavChunkWriter.sampleRate
        let vad = EnergyVAD()
        let threshold = Double(vad.threshold * vad.threshold)

        // 1) Short 3-frame (60ms) backchannel at 15s alongside a 2s island at 2..4s must be preserved.
        var samples = [Int16](repeating: 0, count: 20 * sampleRate)
        for i in (2 * sampleRate)..<(4 * sampleRate) { samples[i] = 12_000 }
        let shortStart = 15 * sampleRate
        let shortEnd = shortStart + 3 * EnergyVAD.frameSamples
        for i in shortStart..<shortEnd { samples[i] = 12_000 }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let energies = vad.frameEnergies(in: pcm)
        let compacted = try #require(SpeechCompactor.compact(
            pcm: pcm,
            energies: energies,
            frameCount: energies.count,
            threshold: threshold,
            cut: pcm.count,
            baseOffsetBytes: 0
        ))
        #expect(compacted.segments.count == 2)
        #expect(abs(compacted.segments[1].originalStartSec - 14.7) < 0.02)

        // 2) Continuous speech covering the whole chunk returns the exact unchanged buffer with 1 segment.
        let fullSamples = [Int16](repeating: 12_000, count: 4 * sampleRate)
        let fullPCM = fullSamples.withUnsafeBytes { Data($0) }
        let fullEnergies = vad.frameEnergies(in: fullPCM)
        let unchanged = try #require(SpeechCompactor.compact(
            pcm: fullPCM,
            energies: fullEnergies,
            frameCount: fullEnergies.count,
            threshold: threshold,
            cut: fullPCM.count,
            baseOffsetBytes: 5 * bytesPerSec
        ))
        #expect(unchanged.segments.count == 1)
        #expect(unchanged.pcm == fullPCM)
        #expect(abs(unchanged.segments[0].originalStartSec - 5.0) < 0.001)
        #expect(abs(unchanged.segments[0].durationSec - 4.0) < 0.001)

        // 3) Malformed oversized `cut > pcm.count` clamps safely without out-of-bounds trapping.
        let shortPCM = [Int16](repeating: 12_000, count: 6 * EnergyVAD.frameSamples).withUnsafeBytes { Data($0) }
        let oversizedEnergies = [Double](repeating: threshold * 10, count: 50)
        let safeCompacted = try #require(SpeechCompactor.compact(
            pcm: shortPCM,
            energies: oversizedEnergies,
            frameCount: oversizedEnergies.count,
            threshold: threshold,
            cut: shortPCM.count * 10,
            baseOffsetBytes: 0
        ))
        #expect(safeCompacted.pcm.count == shortPCM.count)

        // 4) Non-zero startIndex Data slice requiring trimming copies the exact expected bytes without trapping.
        let prefixBytes = 128
        let paddedData = Data(repeating: 0x55, count: prefixBytes) + pcm
        let slicedPCM = paddedData[prefixBytes..<paddedData.count]
        #expect(slicedPCM.startIndex == prefixBytes)
        let slicedCompacted = try #require(SpeechCompactor.compact(
            pcm: slicedPCM,
            energies: energies,
            frameCount: energies.count,
            threshold: threshold,
            cut: slicedPCM.count,
            baseOffsetBytes: 0
        ))
        #expect(slicedCompacted.segments == compacted.segments)
        #expect(slicedCompacted.pcm == compacted.pcm)
    }

    @Test
    func cloudCompactorHandlesThreeSegmentBoundaryDriftAndSparseWordlessTurns() throws {
        // 0.8 + 0.9 == 1.7000000000000002 in IEEE-754; canonical interior boundary must map 1.7 cleanly.
        let segments = [
            SpeechCompactor.Segment(compactStartSec: 0.0, originalStartSec: 1.0, durationSec: 0.8),
            SpeechCompactor.Segment(compactStartSec: 0.8, originalStartSec: 10.0, durationSec: 0.9),
            SpeechCompactor.Segment(compactStartSec: 1.7, originalStartSec: 30.0, durationSec: 5.0),
        ]
        let startAtBoundary = SpeechCompactor.remapTimestamp(1.7, segments: segments, isEnd: false)
        #expect(startAtBoundary.segmentIndex == 2)
        #expect(abs(startAtBoundary.time - 30.0) < 0.000_001)

        let endAtBoundary = SpeechCompactor.remapTimestamp(1.7, segments: segments, isEnd: true)
        #expect(endAtBoundary.segmentIndex == 1)
        #expect(abs(endAtBoundary.time - 10.9) < 0.000_001)

        // Zero-duration word, mismatched-word, and wordless turns right at interior splice 1.7 must preserve [30.0, 30.0].
        let zeroWordTurn = TranscriptTurn(
            turnID: "zero-word",
            startSec: 1.7,
            endSec: 1.7,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Ping",
            words: [TranscriptWord(startSec: 1.7, endSec: 1.7, text: "Ping")]
        )
        let mismatchedWordTurn = TranscriptTurn(
            turnID: "zero-turn-positive-word",
            startSec: 1.7,
            endSec: 1.7,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Mismatch",
            words: [TranscriptWord(startSec: 1.7, endSec: 1.9, text: "Mismatch")]
        )
        let zeroWordlessTurn = TranscriptTurn(
            turnID: "zero-wordless",
            startSec: 1.7,
            endSec: 1.7,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Pong",
            words: nil
        )
        let remappedZero = SpeechCompactor.remapTurns(
            [zeroWordTurn, mismatchedWordTurn, zeroWordlessTurn],
            segments: segments,
            track: .mic,
            needsDiarization: false
        )
        #expect(remappedZero.count == 3)
        #expect(abs(remappedZero[0].startSec - 30.0) < 0.000_001)
        #expect(abs(remappedZero[0].endSec - 30.0) < 0.000_001)
        #expect(abs(try #require(remappedZero[0].words?.first).endSec - 30.0) < 0.000_001)
        #expect(abs(remappedZero[1].startSec - 30.0) < 0.000_001)
        #expect(abs(remappedZero[1].endSec - 30.0) < 0.000_001)
        #expect(abs(try #require(remappedZero[1].words?.first).endSec - 30.0) < 0.000_001)
        #expect(abs(remappedZero[2].startSec - 30.0) < 0.000_001)
        #expect(abs(remappedZero[2].endSec - 30.0) < 0.000_001)

        // Two-token wordless turn overlapping [0.1s, 0.9s, 5.0s] must prioritize the dominant segments (1 and 2) in order.
        let sparseWordless = TranscriptTurn(
            turnID: "sparse-1",
            startSec: 0.7,
            endSec: 6.7,
            track: .mic,
            speaker: "Me",
            speakerSource: .trackDefault,
            text: "Hello world",
            words: nil
        )
        let remapped = SpeechCompactor.remapTurns(
            [sparseWordless],
            segments: segments,
            track: .mic,
            needsDiarization: false
        )
        #expect(remapped.count == 2)
        #expect(remapped[0].text == "Hello")
        #expect(abs(remapped[0].startSec - 10.0) < 0.001)
        #expect(abs(remapped[0].endSec - 10.9) < 0.001)
        #expect(remapped[1].text == "world")
        #expect(abs(remapped[1].startSec - 30.0) < 0.001)
        #expect(abs(remapped[1].endSec - 35.0) < 0.001)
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

    @Test
    func updateCaptureModeAppliesToSubsequentChunks() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = Speech(cloud: true)
        let meeting = try await store.startMeeting(title: "Room", captureMode: .onlineSolo, sttEngine: speech.id)
        let base = ContinuousClock.Instant.now
        let writer = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic, now: base)
        try append(seconds: 0..<40, to: writer, at: base + .seconds(2))

        let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                                        dispatcher: STTDispatcher(provider: speech), store: store)
        _ = try await worker.transcribeAvailable(final: false)
        await worker.updateCaptureMode(.onlineSharedMic)
        try append(seconds: 40..<45, to: writer, at: base + .seconds(4))
        try writer.close()
        _ = try await worker.transcribeAvailable(final: true)

        let modes = await speech.captureModes
        #expect(modes == [.onlineSolo, .onlineSharedMic])
    }

    @Test
    func cloudTimeoutPreservesOffsetAndRecoversOnNextPass() async throws {
        actor FlakyCloudSpeech: STTProvider {
            let id = "flaky-cloud"
            let isCloud = true
            private var attempts = 0
            private(set) var calls = 0

            func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                            privacyMode: Bool) async throws -> [TranscriptTurn] {
                calls += 1
                attempts += 1
                if attempts == 1 {
                    throw AssemblyAIError.pollingTimedOut
                }
                return [TranscriptTurn(startSec: 0.3, endSec: 0.4, track: track, speaker: "Me",
                                       speakerSource: .trackDefault, text: "Recovered")]
            }
        }

        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let speech = FlakyCloudSpeech()
        let meeting = try await store.startMeeting(title: "Timeout", captureMode: .offlineRoom, sttEngine: speech.id)
        let clock = ContinuousClock.now
        let writer = try WavChunkWriter(paths: paths, id: meeting.meetingID, track: .mic, now: clock)
        try append(seconds: 0..<40, to: writer, at: clock + .seconds(2))

        let worker = ArchiveTranscriber(paths: paths, meeting: meeting,
                                        dispatcher: STTDispatcher(provider: speech), store: store)
        await #expect(throws: AssemblyAIError.pollingTimedOut) {
            _ = try await worker.transcribeAvailable(final: false)
        }

        // Next pass retries the exact same chunk and succeeds without losing audio.
        let turns = try await worker.transcribeAvailable(final: false)
        #expect(turns.map(\.text) == ["Recovered"])
        #expect(turns.map(\.startSec) == [0.3])
        #expect(await speech.calls == 2)
        try writer.close()
    }

    private func append(seconds: Range<Int>, to writer: WavChunkWriter, at time: ContinuousClock.Instant) throws {
        let samples = seconds.flatMap { Array(repeating: Int16(1_000 + $0), count: WavChunkWriter.sampleRate) }
        try samples.withUnsafeBufferPointer { try writer.append($0, now: time) }
    }
}
