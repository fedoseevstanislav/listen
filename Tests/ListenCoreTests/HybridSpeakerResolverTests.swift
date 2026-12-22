import Foundation
import Testing
@testable import ListenCore

@Suite
struct HybridSpeakerResolverTests {
    private static let vector: [Float] = [1] + Array(repeating: 0, count: VoiceprintStore.dim - 1)

    private struct ScriptedDiarizer: DiarizationProvider {
        let result: @Sendable (URL) async throws -> DiarizationResult

        func diarize(wavURL: URL, track: AudioTrack) async throws -> DiarizationResult {
            try await result(wavURL)
        }
    }

    @Test
    func splitsTimedTurnIntoTwoSpeakersAndPersistsAfterEnd() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let voiceprints = try VoiceprintStore(paths: paths)
        let me = try await voiceprints.selfProfile()
        let guest = try await voiceprints.createProfile(displayName: "Guest")
        let other: [Float] = [0, 1] + Array(repeating: 0, count: VoiceprintStore.dim - 2)
        try await voiceprints.enrollSample(profileID: me.id, vector: Self.vector, durationSec: 3)
        try await voiceprints.enrollSample(profileID: guest.id, vector: other, durationSec: 3)
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [.init(startSec: 0, endSec: 4, clusterLabel: "A"),
                             .init(startSec: 4, endSec: 8, clusterLabel: "B")],
                  clusterEmbeddings: ["A": (Self.vector, 4), "B": (other, 4)])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints, meetings: store)
        let words: [TranscriptWord] = [
            .init(startSec: 1, endSec: 1.4, text: "Our"),
            .init(startSec: 1.5, endSec: 2, text: "plan."),
            .init(startSec: 4.2, endSec: 4.5, text: "Sounds"),
            .init(startSec: 4.6, endSec: 5.2, text: "good."),
        ]
        let turn = TranscriptTurn(startSec: 1, endSec: 5.2, track: .mic, speaker: "Me",
                                  speakerSource: .trackDefault, text: "Our plan. Sounds good.", words: words)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: "fixture")
        let id = meeting.meetingID
        try await store.appendTurn(turn, to: id)
        try await store.finalizeMeeting(id, notes: "Keep the note.")
        let resolved = try #require(try await resolver.resolveAndApply(to: id, privacyMode: false,
                                                                      tracks: [.mic: fixture.root], zoomHints: []))
        let pieces = resolved.meeting.turns
        #expect(pieces.map(\.speaker) == ["Me", "Guest"])
        #expect(pieces.map(\.speakerSource) == [.voiceprint, .voiceprint])
        #expect(pieces.map(\.speakerCluster) == ["mic:cluster:A", "mic:cluster:B"])
        #expect(pieces.map(\.startSec) == [1, 4.2])
        #expect(pieces.map(\.endSec) == [2, 5.2])
        #expect(pieces.map(\.text) == ["Our plan.", "Sounds good."])
        #expect(pieces.map { $0.words ?? [] } == [Array(words.prefix(2)), Array(words.suffix(2))])
        #expect(pieces.first?.turnID == turn.turnID)
        #expect(Set(pieces.map(\.turnID)).count == 2)
        let reopened = try #require(try await MeetingStore(paths: paths).details(for: id, privacyMode: false))
        #expect(reopened.turns == pieces)
        #expect(reopened.notes == "Keep the note.")
    }

    @Test(arguments: [3.99, 4.0])
    func autoMatchesClearVoiceprintOnlyWithFourSecondsOfSpeech(durationSec: Double) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let top = try await voiceprints.createProfile(displayName: "First Speaker")
        let runnerUp = try await voiceprints.createProfile(displayName: "Second Speaker")
        for (profile, score) in [(top, Float(0.65)), (runnerUp, 0.59)] {
            let embedding = [score, (1 - score * score).squareRoot()]
                + Array(repeating: 0, count: VoiceprintStore.dim - 2)
            try await voiceprints.enrollSample(profileID: profile.id, vector: embedding, durationSec: 2)
        }
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [.init(startSec: 0, endSec: durationSec, clusterLabel: "S1")],
                  clusterEmbeddings: ["S1": (Self.vector, durationSec)])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths))
        let output = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: turns())
        let embedding = try #require(output.clusterEmbeddings["system:cluster:S1"])
        #expect(embedding.vector == Self.vector)
        #expect(embedding.durationSec == durationSec)
        if durationSec == 4.0 {
            #expect(output.turns[1].speaker == top.displayName)
            #expect(output.turns[1].speakerSource == .voiceprint)
        } else {
            #expect(output.turns[1].speaker == "Speaker S1")
            #expect(output.turns[1].speakerSource == .diarizer)
            let hinted = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: turns(),
                                                    attendeeHints: ["Guest"], zoomHints: [])
            #expect(hinted.turns[1].speaker == "Guest")
            #expect(hinted.turns[1].speakerSource == .calendarAttendee)
        }
    }

    @Test
    func shortSingleWordDiarizerJitterDoesNotSplit() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [.init(startSec: 0, endSec: 0.9, clusterLabel: "A"),
                             .init(startSec: 0.9, endSec: 1.15, clusterLabel: "B"),
                             .init(startSec: 1.15, endSec: 3, clusterLabel: "A")])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: MeetingStore(paths: paths))
        let words: [TranscriptWord] = [
            .init(startSec: 0.1, endSec: 0.3, text: "We"),
            .init(startSec: 0.4, endSec: 0.7, text: "can"),
            .init(startSec: 0.92, endSec: 1.13, text: "just"),
            .init(startSec: 1.2, endSec: 1.55, text: "wait"),
            .init(startSec: 1.6, endSec: 2, text: "here."),
        ]
        let turn = TranscriptTurn(startSec: 0.1, endSec: 2, track: .mic, speaker: "Me",
                                  speakerSource: .trackDefault, text: "We can just wait here.", words: words)
        let resolution = try await resolver.resolve(mode: .offlineRoom, tracks: [.mic: fixture.root], turns: [turn])
        #expect(resolution.turns == [turn.assigningSpeaker("Speaker A", source: .diarizer, cluster: "mic:cluster:A")])
    }

    @Test
    func gapTurnsUseNearestClusterAndKeepManualLabels() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [.init(startSec: 1, endSec: 3, clusterLabel: "S1"),
                             .init(startSec: 7, endSec: 9, clusterLabel: "S2")])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: MeetingStore(paths: paths))
        let turns: [TranscriptTurn] = [
            .init(startSec: 0, endSec: 0.25, track: .mic, speaker: "Speaker A", speakerSource: .diarizer, text: "Hi."),
            .init(startSec: 3.25, endSec: 3.5, track: .mic, speaker: "Speaker B", speakerSource: .diarizer,
                  text: "Mm-hmm."),
            .init(startSec: 4.75, endSec: 5.25, track: .mic, speaker: "Speaker A", speakerSource: .diarizer,
                  text: "All right.", words: [.init(startSec: 4.75, endSec: 5, text: "All"),
                                              .init(startSec: 5, endSec: 5.25, text: "right.")]),
            .init(startSec: 6.5, endSec: 6.75, track: .mic, speaker: "Speaker B", speakerSource: .diarizer, text: "Okay."),
            .init(startSec: 6.75, endSec: 7, track: .mic, speaker: "Assigned", speakerSource: .manual, text: "Yes."),
            .init(startSec: 9.25, endSec: 9.5, track: .mic, speaker: "Speaker A", speakerSource: .diarizer, text: "Bye."),
        ]

        let resolution = try await resolver.resolve(mode: .offlineRoom, tracks: [.mic: fixture.root], turns: turns)
        #expect(resolution.turns == [
            turns[0].assigningSpeaker("Speaker S1", source: .diarizer, cluster: "mic:cluster:S1"),
            turns[1].assigningSpeaker("Speaker S1", source: .diarizer, cluster: "mic:cluster:S1"),
            turns[2].assigningSpeaker("Speaker S1", source: .diarizer, cluster: "mic:cluster:S1"),
            turns[3].assigningSpeaker("Speaker S2", source: .diarizer, cluster: "mic:cluster:S2"),
            turns[4].assigningSpeaker("Assigned", source: .manual, cluster: "mic:cluster:S2"),
            turns[5].assigningSpeaker("Speaker S2", source: .diarizer, cluster: "mic:cluster:S2"),
        ])
    }

    @Test
    func livePassReadsOnlyFlushedAudioAndKeepsConcurrentRelabelAndNotes() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .offlineRoom, sttEngine: "fixture",
                                                   privacyMode: true)
        let id = meeting.meetingID
        let clock = ContinuousClock.now
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic, now: clock)
        let audio = [Int16](repeating: 8_000, count: WavChunkWriter.sampleRate)
        try audio.withUnsafeBufferPointer {
            try writer.append($0, now: clock + .seconds(1))
            try writer.append($0, now: clock + .seconds(2))
            try writer.append($0, now: clock + .seconds(2))
        }
        let first = TranscriptTurn(startSec: 0, endSec: 0.8, track: .mic, speaker: "Me",
                                   speakerSource: .trackDefault, text: "First", speakerCluster: "provisional-A")
        let words: [TranscriptWord] = [
            .init(startSec: 1, endSec: 1.15, text: "Second"),
            .init(startSec: 1.2, endSec: 1.4, text: "speaker."),
            .init(startSec: 1.5, endSec: 1.7, text: "Third"),
            .init(startSec: 1.8, endSec: 2, text: "speaker."),
        ]
        let second = TranscriptTurn(startSec: 1, endSec: 2, track: .mic, speaker: "Me",
                                    speakerSource: .trackDefault, text: "Second speaker. Third speaker.",
                                    speakerCluster: "provisional-B", words: words)
        try await store.appendTurn(first, to: id)
        try await store.appendTurn(second, to: id)
        let diarizer = ScriptedDiarizer { snapshot in
            #expect(snapshot.lastPathComponent.hasPrefix(".speakers-"))
            let size = try Data(contentsOf: snapshot).count
            #expect(size == WavChunkWriter.headerByteCount + 2 * FlushedWAV.bytesPerSecond)
            _ = try await store.relabelSpeaker(in: id, privacyMode: true, clusterLabel: first.speakerGroup, name: "Assigned")
            _ = try await store.saveNotes("Keep the notes.", for: id, privacyMode: true)
            return .init(segments: [.init(startSec: 0, endSec: 1, clusterLabel: "A"),
                                    .init(startSec: 1, endSec: 1.5, clusterLabel: "B"),
                                    .init(startSec: 1.5, endSec: 2, clusterLabel: "C")])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: store)
        let result = try #require(try await resolver.resolveLiveAndApply(to: id, privacyMode: true, paths: paths,
            attendeeHints: [], zoomHints: [], threshold: VoiceprintStore.defaultMatchThreshold))
        #expect(result.meeting.turns.prefix(2).map(\.turnID) == [first.turnID, second.turnID])
        #expect(Set(result.meeting.turns.map(\.turnID)).count == 3)
        #expect(result.meeting.turns.map(\.speaker) == ["Assigned", "Speaker B", "Speaker C"])
        #expect(result.meeting.turns.map(\.speakerSource) == [.manual, .diarizer, .diarizer])
        #expect(result.meeting.notes == "Keep the notes.")
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
        try writer.close()
        try await store.finalizeMeeting(id)
        let reopened = try #require(try await MeetingStore(paths: paths).details(for: id, privacyMode: true))
        #expect(reopened.turns == result.meeting.turns)
        #expect(reopened.notes == result.meeting.notes)
    }

    private actor Diarizer: DiarizationProvider {
        enum Failure: Error { case unavailable }

        private(set) var tracks: [AudioTrack] = []
        private let hasSecondMicSpeaker: Bool
        private let hasMicSegment: Bool
        private let systemFails: Bool

        init(hasSecondMicSpeaker: Bool = false, hasMicSegment: Bool = true, systemFails: Bool = false) {
            self.hasSecondMicSpeaker = hasSecondMicSpeaker
            self.hasMicSegment = hasMicSegment
            self.systemFails = systemFails
        }

        func diarize(wavURL: URL, track: AudioTrack) throws -> DiarizationResult {
            tracks.append(track)
            if track == .system, systemFails { throw Failure.unavailable }
            if track == .mic, !hasMicSegment { return .init(segments: []) }
            var segments = [DiarizedSegment(startSec: 0, endSec: 4, clusterLabel: "S1")]
            if track == .mic, hasSecondMicSpeaker {
                segments.append(.init(startSec: 4, endSec: 7, clusterLabel: "S2"))
            }
            return .init(segments: segments,
                         clusterEmbeddings: ["S1": (HybridSpeakerResolverTests.vector, 4)])
        }
    }

    @Test
    func missingAudioSkipsOnlyTracksThatNeedDiarization() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let diarizer = Diarizer()
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: MeetingStore(paths: paths))
        let resolution = try await resolver.resolve(mode: .onlineSolo, tracks: [:], turns: turns())
        #expect(resolution.skippedTracks == [.system])
        #expect(resolution.failedTracks.isEmpty)
        #expect(await diarizer.tracks.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func finalizationPublishesMicSpeakersEvenWhenTheSystemTrackIsUnusable(hasMicSegment: Bool,
                                                                         hasSystemTurn: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let diarizer = Diarizer(hasMicSegment: hasMicSegment, systemFails: true)
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: store)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .onlineSharedMic,
                                                   sttEngine: "fixture", privacyMode: true)
        let id = meeting.meetingID
        let samples = [Int16](repeating: 8_000, count: WavChunkWriter.sampleRate * 3)
        for track in WavChunkWriter.Track.allCases {
            let writer = try WavChunkWriter(paths: paths, id: id, track: track)
            try samples.withUnsafeBufferPointer { try writer.append($0) }
            try writer.close()
        }
        let input = Array(turns().prefix(hasSystemTurn ? 2 : 1))
        for turn in input { try await store.appendTurn(turn, to: id) }

        let resolution = try await resolver.resolve(mode: meeting.captureMode, tracks: paths.archiveTracks(for: id),
                                                     turns: input)
        #expect(await diarizer.tracks == (hasSystemTurn ? [.mic, .system] : [.mic]))
        #expect(resolution.failedTracks == (hasSystemTurn ? [.system] : []))
        #expect(resolution.turns.first?.speakerGroup == (hasMicSegment ? "mic:cluster:S1" : "mic:Unknown"))
        _ = try await store.applyResolvedSpeakers(resolution.turns, to: id, privacyMode: true)
        _ = try await store.finalizeMeeting(id, notes: "Keep this note.")

        let reopened = try #require(try await MeetingStore(paths: paths).details(for: id, privacyMode: true))
        #expect(reopened.turns.map(\.turnID) == input.map(\.turnID))
        #expect(reopened.turns.map(\.speaker) == (hasSystemTurn ? ["Me", "Remote"] : ["Me"]))
        #expect(reopened.notes == "Keep this note.")
        let directory = paths.meetingDirectory(id: id, privacyMode: true)
        let journal = try Data(contentsOf: directory.appendingPathComponent("live.jsonl"))
        let labels = try journal.split(separator: 10).flatMap { line -> [String] in
            let event = try MeetingStore.decoder().decode(LiveEvent.self, from: Data(line))
            switch event.payload {
            case .turn(let turn): return turn.track == .mic ? [turn.speaker] : []
            case .replaceTurns(let batch): return batch.turns.filter { $0.track == .mic }.map(\.speaker)
            default: return []
            }
        }
        #expect(labels == ["Unknown", "Me"])
        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown.contains("Me: Local"))
        #expect(!markdown.contains("Unknown"))
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    private actor Zoom: ZoomSpeakerHintProviding {
        private(set) var calls = 0

        func hints() -> [String] {
            calls += 1
            return ["Guest"]
        }
    }

    @Test(arguments: [false, true])
    func reanalyzesFinalizedArchiveUsingNewlyEnrolledVoiceprint(privacyMode: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let voiceprints = try VoiceprintStore(paths: paths)
        let diarizer = Diarizer()
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints, meetings: store)
        let started = try await store.startMeeting(title: "Release review", captureMode: .offlineRoom,
                                                   sttEngine: "fixture", privacyMode: privacyMode)
        let id = started.meetingID
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic)
        let samples = [Int16](repeating: 8_000, count: 4 * WavChunkWriter.sampleRate)
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.close()
        let turn = try #require(turns().first)
        try await store.appendTurn(turn, to: id)
        let tracks = try paths.archiveTracks(for: id)
        #expect(Set(tracks.keys) == [.mic])

        let initial = try #require(try await resolver.resolveAndApply(to: id, privacyMode: privacyMode,
                                                                     tracks: tracks, zoomHints: []))
        #expect(initial.meeting.manifest.participants == ["Speaker S1"])
        try await store.finalizeMeeting(id, notes: "Original notes")
        let edited = try await store.saveNotes("## Decisions\n\nKeep this later edit.", for: id, privacyMode: privacyMode)
        let person = try await voiceprints.createProfile(displayName: "New speaker")
        try await voiceprints.enrollSample(profileID: person.id, vector: Self.vector, durationSec: 3)

        let refreshed = try #require(try await resolver.resolveAndApply(to: id, privacyMode: privacyMode,
            tracks: paths.archiveTracks(for: id), zoomHints: []))
        #expect(await diarizer.tracks == [.mic, .mic])
        #expect(refreshed.meeting.turns.first?.speaker == "New speaker")
        #expect(refreshed.meeting.turns.first?.speakerSource == .voiceprint)
        #expect(refreshed.meeting.notes == "## Decisions\n\nKeep this later edit.")
        let directory = paths.meetingDirectory(id: id, privacyMode: privacyMode)
        let manifest = try MeetingStore.decoder().decode(MeetingManifest.self,
            from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        #expect(manifest.title == started.title)
        #expect(manifest.revision == edited.revision + 1)
        #expect(manifest.participants == ["New speaker"])
        #expect(manifest.endedAt == edited.endedAt && manifest.status == .final)
        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown.contains("## Decisions\n\nKeep this later edit."))
        #expect(markdown.contains("New speaker: Local"))
        #expect(!markdown.contains("Speaker S1"))
        if privacyMode { #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path)) }
    }

    @Test(arguments: CaptureMode.allCases)
    func routesCaptureModes(mode: CaptureMode) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let person = try await voiceprints.createProfile(displayName: "Speaker")
        try await voiceprints.enrollSample(profileID: person.id, vector: Self.vector, durationSec: 2)
        let diarizer = Diarizer()
        let zoom = Zoom()
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths), zoom: zoom)
        let output = try await resolver.resolve(mode: mode, tracks: [.mic: fixture.root, .system: fixture.root],
                                                turns: turns())
        switch mode {
        case .onlineSolo:
            #expect(await diarizer.tracks == [.system])
            #expect(output.turns[0].speaker == "Me")
            #expect(output.turns[0].speakerSource == .trackDefault)
            #expect(output.turns[1].speakerSource == .voiceprint)
        case .onlineSharedMic:
            #expect(await diarizer.tracks == [.mic, .system])
            #expect(output.turns.map(\.speaker) == ["Speaker", "Speaker"])
            #expect(output.turns.map(\.speakerSource) == [.voiceprint, .voiceprint])
            #expect(output.turns[0].speakerGroup != output.turns[1].speakerGroup)
        case .offlineRoom:
            #expect(await diarizer.tracks == [.mic])
            #expect(output.turns[0].speakerSource == .voiceprint)
            #expect(output.turns[1].speakerSource == .trackDefault)
        }
        #expect(await zoom.calls == 0)
    }

    @Test
    func onlineSoloKeepsMicTurnsAsMeAndResolvesSystemGap() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let micURL = fixture.root.appendingPathComponent("mic.wav")
        let systemURL = fixture.root.appendingPathComponent("system.wav")
        let diarizer = ScriptedDiarizer { url in
            #expect(url == systemURL)
            return .init(segments: [.init(startSec: 0, endSec: 3, clusterLabel: "S1"),
                                    .init(startSec: 5, endSec: 8, clusterLabel: "S2")])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: MeetingStore(paths: paths))
        let turns: [TranscriptTurn] = [
            .init(startSec: 0, endSec: 3, track: .mic, speaker: "Speaker A", speakerSource: .diarizer, text: "Local"),
            .init(startSec: 0, endSec: 3, track: .system, speaker: "Speaker A", speakerSource: .diarizer, text: "Remote"),
            .init(startSec: 4, endSec: 4.25, track: .mic, speaker: "Speaker B", speakerSource: .diarizer, text: "Mm-hmm."),
            .init(startSec: 4.5, endSec: 4.75, track: .system, speaker: "Speaker A", speakerSource: .diarizer, text: "Yes."),
            .init(startSec: 5, endSec: 8, track: .system, speaker: "Speaker B", speakerSource: .diarizer, text: "Remote"),
        ]

        let resolution = try await resolver.resolve(mode: .onlineSolo, tracks: [.mic: micURL, .system: systemURL],
                                                     turns: turns, attendeeHints: ["Calendar Guest"])
        #expect(resolution.turns.map(\.speaker) == ["Me", "Speaker S1", "Me", "Speaker S2", "Speaker S2"])
        #expect(resolution.turns.map(\.speakerSource) == [.trackDefault, .diarizer, .trackDefault, .diarizer, .diarizer])
        #expect(resolution.turns.map(\.speakerGroup)
                == ["mic:me", "system:cluster:S1", "mic:me", "system:cluster:S2", "system:cluster:S2"])
    }

    @Test(arguments: [false, true])
    func sharedMicDefaultsSingleUnmatchedClusterToMe(hasSystemSpeech: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let zoom = Zoom()
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: try VoiceprintStore(paths: paths),
                                             meetings: MeetingStore(paths: paths), zoom: zoom)
        let tracks: [AudioTrack: URL] = hasSystemSpeech ? [.mic: fixture.root, .system: fixture.root] : [.mic: fixture.root]
        let input = hasSystemSpeech ? turns() : turns().filter { $0.track == .mic }
        let output = try await resolver.resolve(mode: .onlineSharedMic, tracks: tracks, turns: input,
                                                attendeeHints: ["Guest"])
        let mic = try #require(output.turns.first)
        #expect(mic.speaker == "Me")
        #expect(mic.speakerSource == .trackDefault)
        #expect(mic.speakerGroup == "mic:cluster:S1")
        #expect(await zoom.calls == (hasSystemSpeech ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func sharedMicKeepsMultipleClustersDistinct(matchFirstSpeaker: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        if matchFirstSpeaker {
            let person = try await voiceprints.createProfile(displayName: "First Speaker")
            try await voiceprints.enrollSample(profileID: person.id, vector: Self.vector, durationSec: 3)
        }
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(hasSecondMicSpeaker: true), voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths))
        let second = TranscriptTurn(startSec: 4, endSec: 7, track: .mic, speaker: "Unknown",
                                    speakerSource: .trackDefault, text: "Second local speaker")
        let output = try await resolver.resolve(mode: .onlineSharedMic, tracks: [.mic: fixture.root],
                                                turns: [turns()[0], second])
        #expect(output.turns.map(\.speaker) == [matchFirstSpeaker ? "First Speaker" : "Mic Speaker S1", "Mic Speaker S2"])
        #expect(output.turns.map(\.speakerSource) == [matchFirstSpeaker ? .voiceprint : .diarizer, .diarizer])
        #expect(output.turns.map(\.speakerGroup) == ["mic:cluster:S1", "mic:cluster:S2"])
    }

    @Test
    func fallsBackToZoomForSingleUnmatchedSystemCluster() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let person = try await voiceprints.createProfile(displayName: "Enrolled")
        let orthogonal: [Float] = [0, 1] + Array(repeating: 0, count: VoiceprintStore.dim - 2)
        try await voiceprints.enrollSample(profileID: person.id, vector: orthogonal, durationSec: 2)
        let zoom = Zoom()
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths), zoom: zoom)
        let output = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: turns(),
                                                attendeeHints: ["Calendar Guest"])
        #expect(output.turns[1].speaker == "Guest")
        #expect(output.turns[1].speakerSource == .zoomAX)
        #expect(await zoom.calls == 1)
    }

    @Test
    func calendarNamesSingleRemoteClusterAndPersistsTheAssignment() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let voiceprints = try VoiceprintStore(paths: paths)
        _ = try await voiceprints.createProfile(displayName: "Owner", isSelf: true)
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: voiceprints, meetings: store)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .onlineSolo, sttEngine: "fixture")
        for turn in turns() { try await store.appendTurn(turn, to: meeting.meetingID) }
        let result = try #require(try await resolver.resolveAndApply(to: meeting.meetingID, privacyMode: false,
            tracks: [.system: fixture.root], attendeeHints: [" ", " me ", "OWNER", " Guest ", "guest"], zoomHints: []))
        #expect(result.meeting.turns.map(\.speaker) == ["Me", "Guest"])
        #expect(result.meeting.turns.map(\.speakerSource) == [.trackDefault, .calendarAttendee])
        #expect(result.meeting.turns.last?.speakerGroup == "system:cluster:S1")
        #expect(SpeakerSource.calendarAttendee.rawValue == "calendar_attendee")
        _ = try await store.finalizeMeeting(meeting.meetingID)
        let replay = MeetingStore(paths: paths)
        let details = try #require(try await replay.details(for: meeting.meetingID, privacyMode: false))
        #expect(details.turns.last?.speakerSource == .calendarAttendee)
    }

    @Test(arguments: [["", "Me", "Owner"], ["First Guest", "Second Guest"]])
    func calendarKeepsDiarizerLabelWithoutOneEligibleName(attendees: [String]) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        _ = try await voiceprints.createProfile(displayName: "Owner", isSelf: true)
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths))
        let result = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: turns(),
                                                attendeeHints: attendees, zoomHints: [])
        #expect(result.turns.last?.speaker == "Speaker S1")
        #expect(result.turns.last?.speakerSource == .diarizer)
    }

    @Test
    func calendarExcludesNamesAlreadyAssignedByVoiceprint() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let enrolled = try await voiceprints.createProfile(displayName: "Enrolled")
        try await voiceprints.enrollSample(profileID: enrolled.id, vector: Self.vector, durationSec: 3)
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [.init(startSec: 0, endSec: 4, clusterLabel: "S1"),
                             .init(startSec: 4, endSec: 7, clusterLabel: "S2")],
                  clusterEmbeddings: ["S1": (Self.vector, 4)])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths))
        let later = TranscriptTurn(startSec: 4, endSec: 7, track: .system, speaker: "Remote",
                                   speakerSource: .trackDefault, text: "Second reply")
        let result = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root],
            turns: turns() + [later], attendeeHints: ["Guest", " enrolled "], zoomHints: [])
        #expect(result.turns.map(\.speaker) == ["Me", "Enrolled", "Guest"])
        #expect(result.turns.map(\.speakerSource) == [.trackDefault, .voiceprint, .calendarAttendee])
    }

    @Test(arguments: [false, true])
    func manualTurnPreventsCalendarFromRenamingItsCluster(enroll: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        if enroll {
            let profile = try await voiceprints.createProfile(displayName: "Enrolled")
            try await voiceprints.enrollSample(profileID: profile.id, vector: Self.vector, durationSec: 3)
        }
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: voiceprints,
                                             meetings: MeetingStore(paths: paths))
        let manual = TranscriptTurn(startSec: 0, endSec: 1, track: .system, speaker: "Assigned",
                                    speakerSource: .manual, text: "First reply")
        let later = TranscriptTurn(startSec: 1, endSec: 3, track: .system, speaker: "Remote",
                                   speakerSource: .trackDefault, text: "Second reply")
        let result = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root],
            turns: [manual, later], attendeeHints: ["Calendar Guest"], zoomHints: enroll ? ["Zoom Guest"] : [])
        #expect(result.turns.map(\.speaker) == ["Assigned", enroll ? "Enrolled" : "Speaker S1"])
        #expect(result.turns.map(\.speakerSource) == [.manual, enroll ? .voiceprint : .diarizer])
    }

    @Test
    func relabelEnrolledClusterPersistsWithNotesParticipantsAndRevision() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let person = try await voiceprints.createProfile(displayName: "Assigned")
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [.init(startSec: 0, endSec: 2, clusterLabel: "S1")],
                  clusterEmbeddings: ["S1": (Self.vector, 2)])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints, meetings: meetings)
        let meeting = try await meetings.startMeeting(title: "Meeting", captureMode: .onlineSolo, sttEngine: "fixture")
        let id = meeting.meetingID
        let original = turns()
        let output = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: original)
        for turn in output.turns { try await meetings.appendTurn(turn, to: id) }
        let finalized = try await meetings.finalizeMeeting(id, notes: "Keep this note.")
        let cluster = output.turns[1].speakerGroup
        let embedding = try #require(output.clusterEmbeddings[cluster])
        let directory = paths.meetingDirectory(id: id, privacyMode: false)
        let journal = directory.appendingPathComponent("live.jsonl")
        let manifest = directory.appendingPathComponent("manifest.json")
        let markdownURL = directory.appendingPathComponent("meeting.md")
        let prefix = try Data(contentsOf: journal)
        let priorManifest = try Data(contentsOf: manifest)
        let priorMarkdown = try Data(contentsOf: markdownURL)

        for _ in 0..<2 {
            _ = try await resolver.relabelSpeaker(meetingID: id, clusterLabel: cluster, targetProfile: person,
                                                  embedding: embedding.vector, durationSec: embedding.durationSec)
        }

        // Simulate losing the derived files after the journal amendment reached disk.
        try priorManifest.write(to: manifest, options: .atomic)
        try priorMarkdown.write(to: markdownURL, options: .atomic)
        let reopened = try #require(try await MeetingStore(paths: paths).details(for: id, privacyMode: false))
        #expect(reopened.manifest.revision == finalized.revision + 1)
        #expect(reopened.manifest.participants == ["Me", "Assigned"])
        #expect(reopened.notes == "Keep this note.")
        #expect(reopened.turns.map(\.speakerSource) == [.trackDefault, .manual])
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        #expect(markdown.contains("Assigned: Remote"))
        #expect(markdown.contains("Keep this note."))
        #expect(try Data(contentsOf: journal).starts(with: prefix))
        #expect(try await voiceprints.listSamples(profileID: person.id).count == 1)
        #expect(try await voiceprints.match(vector: embedding.vector, durationSec: 3)?.profile.id == person.id)
    }

    @Test
    func liveRelabelPublishesOnlyFinalTurnsAndPersistsThroughDiarization() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let person = try await voiceprints.createProfile(displayName: "Assigned")
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: voiceprints, meetings: meetings)
        let meeting = try await meetings.startMeeting(title: "Meeting", captureMode: .onlineSolo, sttEngine: "fixture")
        let id = meeting.meetingID
        let turn = turns()[1].assigningSpeaker("Speaker A", source: .diarizer, cluster: "system:live:0.0:Speaker A")
        let partial = TranscriptTurn(isFinal: false, startSec: 3, endSec: 4, track: .system, speaker: turn.speaker,
                                     speakerSource: .diarizer, text: "Partial", speakerCluster: "system:live:3.0:Speaker A")
        try await meetings.appendTurn(turn, to: id)
        try await meetings.appendTurn(partial, to: id)

        let saved = try await resolver.relabelSpeaker(meetingID: id, clusterLabel: turn.speakerGroup,
                                                       targetProfile: person)
        #expect(saved.turns.map(\.speaker) == ["Assigned", "Assigned"])
        #expect(saved.turns.map(\.speakerSource) == [.manual, .manual])
        let url = paths.meetingDirectory(id: id, privacyMode: false).appendingPathComponent("meeting.md")
        let live = try String(contentsOf: url, encoding: .utf8)
        #expect(live.contains("Assigned: Remote"))
        #expect(!live.contains("Partial"))

        let resolved = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: saved.turns)
        let attributed = try await meetings.applyResolvedSpeakers(resolved.turns, to: id, privacyMode: false)
        #expect(attributed.turns.map(\.speaker) == ["Assigned", "Assigned"])
        #expect(attributed.turns.allSatisfy { $0.speakerGroup == "system:cluster:S1" })
        #expect(try await meetings.finalizeMeeting(id).participants == ["Assigned"])
    }

    @Test
    func switchingFromSoloBackToSharedMicClearsCollapsedSoloManualLabel() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let me = try await voiceprints.createProfile(displayName: "Me", isSelf: true)
        try await voiceprints.enrollSample(profileID: me.id, vector: Self.vector, durationSec: 4)
        let guest = try await voiceprints.createProfile(displayName: "Guest")

        let diarizer = Diarizer(hasSecondMicSpeaker: true)
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints, meetings: meetings)
        let started = try await meetings.startMeeting(title: "Room Sync", captureMode: .onlineSharedMic,
                                                      sttEngine: "fixture", privacyMode: true)
        let id = started.meetingID
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic)
        let samples = [Int16](repeating: 8_000, count: 7 * WavChunkWriter.sampleRate)
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.close()

        let first = TranscriptTurn(startSec: 0, endSec: 6.8, track: .mic, speaker: "Unknown",
                                   speakerSource: .trackDefault, text: "First speaker Second speaker",
                                   words: [
                                       .init(startSec: 0.2, endSec: 1.5, text: "First"),
                                       .init(startSec: 1.6, endSec: 3.5, text: "speaker"),
                                       .init(startSec: 4.2, endSec: 5.4, text: "Second"),
                                       .init(startSec: 5.5, endSec: 6.7, text: "speaker"),
                                   ])
        try await meetings.appendTurn(first, to: id)
        try await meetings.finalizeMeeting(id)

        // Collapse to solo mode and manually label the catch-all mic:me cluster as Guest.
        try await meetings.updateCaptureMode(.onlineSolo, in: id, privacyMode: true)
        let solo = try #require(try await resolver.resolveAndApply(
            to: id, privacyMode: true, tracks: paths.archiveTracks(for: id), zoomHints: []
        ))
        #expect(solo.meeting.turns.allSatisfy { $0.speakerCluster == "mic:me" })
        let collapsed = try await resolver.relabelSpeaker(
            meetingID: id, clusterLabel: "mic:me", targetProfile: guest, privacyMode: true
        )
        #expect(collapsed.turns.map(\.speaker) == ["Guest"])
        #expect(collapsed.turns.allSatisfy { $0.speakerSource == .manual && $0.speakerCluster == "mic:me" })

        // Switching back to shared mic must re-separate speakers (including word-level splits)
        // instead of carrying the collapsed Guest label across every cluster.
        try await meetings.updateCaptureMode(.onlineSharedMic, in: id, privacyMode: true)
        let recovered = try #require(try await resolver.resolveAndApply(
            to: id, privacyMode: true, tracks: paths.archiveTracks(for: id), zoomHints: []
        ))
        #expect(recovered.meeting.turns.map(\.speaker) == ["Me", "Mic Speaker S2"])
        #expect(recovered.meeting.turns.map(\.speakerSource) == [.voiceprint, .diarizer])
        #expect(recovered.meeting.turns.map(\.speakerCluster) == ["mic:cluster:S1", "mic:cluster:S2"])
        #expect(recovered.meeting.turns.map(\.text) == ["First speaker", "Second speaker"])

        // A genuine per-cluster manual label on mic:cluster:S2 must still be preserved on subsequent re-analysis.
        let labeledS2 = try await resolver.relabelSpeaker(
            meetingID: id, clusterLabel: "mic:cluster:S2", targetProfile: guest, privacyMode: true
        )
        #expect(labeledS2.turns.map(\.speaker) == ["Me", "Guest"])
        let reanalyzed = try #require(try await resolver.resolveAndApply(
            to: id, privacyMode: true, tracks: paths.archiveTracks(for: id), zoomHints: []
        ))
        #expect(reanalyzed.meeting.turns.map(\.speaker) == ["Me", "Guest"])
        #expect(reanalyzed.meeting.turns.map(\.speakerSource) == [.voiceprint, .manual])

        // Multi-piece replacements with snapshot == nil also preserve split pieces without duplicating text.
        try await meetings.updateCaptureMode(.onlineSolo, in: id, privacyMode: true)
        let soloAgain = try #require(try await resolver.resolveAndApply(
            to: id, privacyMode: true, tracks: paths.archiveTracks(for: id), zoomHints: []
        ))
        let soloFirstID = try #require(soloAgain.meeting.turns.first?.turnID)
        _ = try await resolver.relabelSpeaker(meetingID: id, clusterLabel: "mic:me", targetProfile: guest, privacyMode: true)
        let splitA = TranscriptTurn(startSec: 0.2, endSec: 1.5, track: .mic, speaker: "Me",
                                    speakerSource: .voiceprint, text: "Part A", speakerCluster: "mic:cluster:S1")
        let splitB = TranscriptTurn(startSec: 1.6, endSec: 3.5, track: .mic, speaker: "Mic Speaker S2",
                                    speakerSource: .diarizer, text: "Part B", speakerCluster: "mic:cluster:S2")
        let noSnapshot = try await meetings.applyResolvedSpeakers([soloFirstID: [splitA, splitB]], to: id, privacyMode: true)
        #expect(noSnapshot.turns.prefix(2).map(\.text) == ["Part A", "Part B"])
        #expect(noSnapshot.turns.prefix(2).map(\.speaker) == ["Me", "Mic Speaker S2"])
    }

    @Test
    func collapseMicToSoloUpdatesTurnsWithoutAudioOrDiarizer() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let meetings = MeetingStore(paths: paths)
        let manifest = try await meetings.startMeeting(title: "Long Call", captureMode: .onlineSharedMic, sttEngine: "fixture")
        let id = manifest.meetingID

        let t1 = TranscriptTurn(startSec: 0, endSec: 5, track: .mic, speaker: "Mic Speaker S1",
                                speakerSource: .diarizer, text: "Pre-call noise", speakerCluster: "mic:cluster:S1")
        let t2 = TranscriptTurn(startSec: 10, endSec: 20, track: .mic, speaker: "Me",
                                speakerSource: .voiceprint, text: "My main talk", speakerCluster: "mic:cluster:S2")
        let t3 = TranscriptTurn(startSec: 25, endSec: 35, track: .system, speaker: "Remote Colleague",
                                speakerSource: .voiceprint, text: "Remote voiceprint", speakerCluster: "system:cluster:S1")
        let t4 = TranscriptTurn(startSec: 40, endSec: 50, track: .system, speaker: "System Speaker S2",
                                speakerSource: .diarizer, text: "Remote cluster", speakerCluster: "system:cluster:S2")
        let t5 = TranscriptTurn(startSec: 55, endSec: 60, track: .mic, speaker: "Mic Speaker S3",
                                speakerSource: .diarizer, text: "Tiny artifact", speakerCluster: "mic:cluster:S3")
        for turn in [t1, t2, t3, t4, t5] { try await meetings.appendTurn(turn, to: id) }
        _ = try await meetings.finalizeMeeting(id)

        let collapsed = try await meetings.collapseMicToSolo(in: id, privacyMode: false)
        #expect(collapsed.manifest.captureMode == .onlineSolo)
        #expect(collapsed.turns.map(\.speaker) == ["Me", "Me", "Remote Colleague", "Speaker S2", "Me"])
        #expect(collapsed.turns.map(\.speakerSource) == [.trackDefault, .trackDefault, .voiceprint, .diarizer, .trackDefault])
        #expect(collapsed.turns.map(\.speakerCluster) == ["mic:me", "mic:me", "system:cluster:S1", "system:cluster:S2", "mic:me"])
        #expect(collapsed.manifest.participants == ["Me", "Remote Colleague", "Speaker S2"])

        let reloaded = try #require(try await MeetingStore(paths: paths).details(for: id, privacyMode: false))
        #expect(reloaded.manifest.captureMode == .onlineSolo)
        #expect(reloaded.turns.map(\.speaker) == ["Me", "Me", "Remote Colleague", "Speaker S2", "Me"])
        #expect(reloaded.manifest.participants == ["Me", "Remote Colleague", "Speaker S2"])

        // A manually labeled mic cluster must keep its cluster identity across collapse -> switch back -> reanalysis.
        let manualGuest = TranscriptTurn(startSec: 65, endSec: 75, track: .mic, speaker: "Guest Speaker",
                                         speakerSource: .manual, text: "Guest remark", speakerCluster: "mic:cluster:S9")
        let manifest2 = try await meetings.startMeeting(title: "Manual Preserve", captureMode: .onlineSharedMic, sttEngine: "fixture")
        let id2 = manifest2.meetingID
        let autoMe = TranscriptTurn(startSec: 0, endSec: 5, track: .mic, speaker: "Mic Speaker S1",
                                    speakerSource: .diarizer, text: "Host remark", speakerCluster: "mic:cluster:S1")
        try await meetings.appendTurn(autoMe, to: id2)
        try await meetings.appendTurn(manualGuest, to: id2)
        _ = try await meetings.finalizeMeeting(id2)

        let collapsed2 = try await meetings.collapseMicToSolo(in: id2, privacyMode: false)
        #expect(collapsed2.manifest.captureMode == .onlineSolo)
        #expect(collapsed2.turns.map(\.speaker) == ["Me", "Guest Speaker"])
        #expect(collapsed2.turns.map(\.speakerCluster) == ["mic:me", "mic:cluster:S9"])

        // Switching back to shared mic and re-resolving preserves the manual label on mic:cluster:S9.
        let voiceprints = try VoiceprintStore(paths: paths)
        let diarizer = ScriptedDiarizer { _ in
            .init(segments: [
                .init(startSec: 0, endSec: 5, clusterLabel: "S1"),
                .init(startSec: 65, endSec: 75, clusterLabel: "S9"),
            ], clusterEmbeddings: ["S1": (Self.vector, 5), "S9": ([0, 1] + [Float](repeating: 0, count: 190), 10)])
        }
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints, meetings: meetings)
        _ = try await meetings.updateCaptureMode(.onlineSharedMic, in: id2, privacyMode: false)
        let reanalyzed = try #require(try await resolver.resolveAndApply(
            to: id2, privacyMode: false, tracks: [.mic: fixture.root], zoomHints: []
        ))
        #expect(reanalyzed.meeting.turns.map(\.speaker) == ["Mic Speaker S1", "Guest Speaker"])
        #expect(reanalyzed.meeting.turns.map(\.speakerSource) == [.diarizer, .manual])

        // If speaker persistence fails without archived audio, captureMode remains .onlineSharedMic.
        let manifest3 = try await meetings.startMeeting(title: "Fail Safe", captureMode: .onlineSharedMic, sttEngine: "fixture")
        let id3 = manifest3.meetingID
        try await meetings.appendTurn(autoMe, to: id3)
        _ = try await meetings.finalizeMeeting(id3)
        let journalURL = paths.meetingDirectory(id: id3, privacyMode: false).appendingPathComponent("live.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: journalURL.path)
        var failed = false
        do {
            _ = try await meetings.collapseMicToSolo(in: id3, privacyMode: false)
        } catch {
            failed = true
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
        #expect(failed)
        let afterFail = try #require(try await MeetingStore(paths: paths).details(for: id3, privacyMode: false))
        #expect(afterFail.manifest.captureMode == .onlineSharedMic)
        #expect(afterFail.turns.map(\.speaker) == ["Mic Speaker S1"])

        // If journal append succeeds but publishSpeakerAmendments fails (e.g. unreadable meeting.md),
        // reload + retry recovers cleanly without archived audio and converges to .onlineSolo + collapsed turns.
        let manifest4 = try await meetings.startMeeting(title: "Publish Fail Recovery", captureMode: .onlineSharedMic, sttEngine: "fixture")
        let id4 = manifest4.meetingID
        try await meetings.appendTurn(autoMe, to: id4)
        try await meetings.appendTurn(t4, to: id4)
        _ = try await meetings.finalizeMeeting(id4, notes: "Keep notes.")
        let markdownURL4 = paths.meetingDirectory(id: id4, privacyMode: false).appendingPathComponent("meeting.md")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: markdownURL4.path)
        var publishFailed = false
        do {
            _ = try await meetings.collapseMicToSolo(in: id4, privacyMode: false)
        } catch {
            publishFailed = true
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markdownURL4.path)
        #expect(publishFailed)

        // Reload publishes the already-journaled collapsed turns while captureMode remains retryable (.onlineSharedMic).
        let afterReload = try #require(try await MeetingStore(paths: paths).details(for: id4, privacyMode: false))
        #expect(afterReload.manifest.captureMode == .onlineSharedMic)
        #expect(afterReload.turns.map(\.speaker) == ["Me", "Speaker S2"])
        #expect(afterReload.notes == "Keep notes.")

        // Retrying collapseMicToSolo finishes the transition to .onlineSolo with notes and speakers intact.
        let retried = try await meetings.collapseMicToSolo(in: id4, privacyMode: false)
        #expect(retried.manifest.captureMode == .onlineSolo)
        #expect(retried.turns.map(\.speaker) == ["Me", "Speaker S2"])
        #expect(retried.manifest.participants == ["Me", "Speaker S2"])
        #expect(retried.notes == "Keep notes.")

        let verified = try #require(try await MeetingStore(paths: paths).details(for: id4, privacyMode: false))
        #expect(verified.manifest.captureMode == .onlineSolo)
        #expect(verified.turns.map(\.speaker) == ["Me", "Speaker S2"])
        #expect(verified.notes == "Keep notes.")
    }

    @Test
    func sharedMicPrunesTinyPhantomMicroClusterButPreservesSubstantiveSecondSpeaker() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let me = try await voiceprints.createProfile(displayName: "Me", isSelf: true)
        try await voiceprints.enrollSample(profileID: me.id, vector: Self.vector, durationSec: 10)
        let otherVector: [Float] = [0, 1] + [Float](repeating: 0, count: 190)

        // Scenario A: 180 s dominant Me + 1 tiny 2 s unmatched micro-cluster S3 (< 2%, <= 2 turns, < 15 s) -> folded into Me.
        let diarizerA = ScriptedDiarizer { _ in
            .init(
                segments: [
                    .init(startSec: 0, endSec: 180, clusterLabel: "S1"),
                    .init(startSec: 185, endSec: 187, clusterLabel: "S3"),
                ],
                clusterEmbeddings: ["S1": (Self.vector, 180), "S3": (otherVector, 2)]
            )
        }
        let resolverA = HybridSpeakerResolver(diarizer: diarizerA, voiceprints: voiceprints, meetings: meetings)
        let turnsA = [
            TranscriptTurn(startSec: 0, endSec: 180, track: .mic, speaker: "Unknown", speakerSource: .trackDefault, text: "Long monologue"),
            TranscriptTurn(startSec: 185, endSec: 187, track: .mic, speaker: "Unknown", speakerSource: .trackDefault, text: "Yeah"),
        ]
        let resA = try await resolverA.resolve(mode: .onlineSharedMic, tracks: [.mic: fixture.root], turns: turnsA)
        #expect(resA.turns.map(\.speaker) == ["Me", "Me"])
        #expect(resA.turns.map(\.speakerCluster) == ["mic:cluster:S1", "mic:cluster:S1"])

        // Scenario B: 180 s dominant Me + 25 s second room speaker S2 (>= 15 s) -> kept distinct!
        let diarizerB = ScriptedDiarizer { _ in
            .init(
                segments: [
                    .init(startSec: 0, endSec: 180, clusterLabel: "S1"),
                    .init(startSec: 185, endSec: 210, clusterLabel: "S2"),
                ],
                clusterEmbeddings: ["S1": (Self.vector, 180), "S2": (otherVector, 25)]
            )
        }
        let resolverB = HybridSpeakerResolver(diarizer: diarizerB, voiceprints: voiceprints, meetings: meetings)
        let turnsB = [
            TranscriptTurn(startSec: 0, endSec: 180, track: .mic, speaker: "Unknown", speakerSource: .trackDefault, text: "Long monologue"),
            TranscriptTurn(startSec: 185, endSec: 210, track: .mic, speaker: "Unknown", speakerSource: .trackDefault, text: "Room colleague response"),
        ]
        let resB = try await resolverB.resolve(mode: .onlineSharedMic, tracks: [.mic: fixture.root], turns: turnsB)
        #expect(resB.turns.map(\.speaker) == ["Me", "Mic Speaker S2"])
        #expect(resB.turns.map(\.speakerCluster) == ["mic:cluster:S1", "mic:cluster:S2"])
    }

    private func turns() -> [TranscriptTurn] {
        [.init(startSec: 0, endSec: 3, track: .mic, speaker: "Unknown", speakerSource: .trackDefault, text: "Local"),
         .init(startSec: 0, endSec: 3, track: .system, speaker: "Unknown", speakerSource: .trackDefault, text: "Remote")]
    }
}
