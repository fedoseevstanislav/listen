import Foundation
import Testing
@testable import ListenCore

@Suite
struct HybridSpeakerResolverTests {
    private static let vector: [Float] = [1] + Array(repeating: 0, count: VoiceprintStore.dim - 1)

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
            var segments = [DiarizedSegment(startSec: 0, endSec: 3, clusterLabel: "S1")]
            if track == .mic, hasSecondMicSpeaker {
                segments.append(.init(startSec: 3, endSec: 6, clusterLabel: "S2"))
            }
            return .init(segments: segments,
                         clusterEmbeddings: ["S1": (HybridSpeakerResolverTests.vector, 3)])
        }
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
        let labels = try journal.split(separator: 10).compactMap { line -> String? in
            let event = try MeetingStore.decoder().decode(LiveEvent.self, from: Data(line))
            guard case .turn(let turn) = event.payload, turn.track == .mic else { return nil }
            return turn.speaker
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
        let samples = [Int16](repeating: 8_000, count: 3 * WavChunkWriter.sampleRate)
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
        let second = TranscriptTurn(startSec: 3, endSec: 6, track: .mic, speaker: "Unknown",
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
        let output = try await resolver.resolve(mode: .onlineSolo, tracks: [.system: fixture.root], turns: turns())
        #expect(output.turns[1].speaker == "Guest")
        #expect(output.turns[1].speakerSource == .zoomAX)
        #expect(await zoom.calls == 1)
    }

    @Test
    func relabelEnrolledClusterPersistsWithNotesParticipantsAndRevision() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let person = try await voiceprints.createProfile(displayName: "Assigned")
        let resolver = HybridSpeakerResolver(diarizer: Diarizer(), voiceprints: voiceprints, meetings: meetings)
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
        let turn = turns()[1]
        let partial = TranscriptTurn(isFinal: false, startSec: 0, endSec: 3, track: .system, speaker: turn.speaker,
                                     speakerSource: .trackDefault, text: "Partial")
        try await meetings.appendTurn(turn, to: id)
        try await meetings.appendTurn(partial, to: id)

        let saved = try await resolver.relabelSpeaker(meetingID: id, clusterLabel: turn.speakerGroup,
                                                       targetProfile: person)
        #expect(saved.turns.map(\.speaker) == ["Assigned", "Assigned"])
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

    private func turns() -> [TranscriptTurn] {
        [.init(startSec: 0, endSec: 3, track: .mic, speaker: "Unknown", speakerSource: .trackDefault, text: "Local"),
         .init(startSec: 0, endSec: 3, track: .system, speaker: "Unknown", speakerSource: .trackDefault, text: "Remote")]
    }
}
