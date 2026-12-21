import Foundation
import Testing
@testable import ListenCore

struct LiveDiarizationSessionTests {
    private static func unitVector(primaryIndex: Int, jitter: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: 192)
        v[primaryIndex] = 1.0
        if jitter != 0 {
            v[(primaryIndex + 1) % v.count] = jitter
        }
        return VoiceprintStore.normalized(v) ?? v
    }

    @Test
    func longMonologueAcrossChunksStaysSingleGlobalSpeakerEvenWithLocalOverSplit() {
        var session = LiveDiarizationSession()
        let speakerA = Self.unitVector(primaryIndex: 0)
        let speakerASlightDrift = Self.unitVector(primaryIndex: 0, jitter: 0.18)

        // Chunk 1: initial 0..10s
        let plan1 = session.planNextWindow(availableDurationSec: 10, turnRanges: [(0, 9.5)])
        guard let w1 = plan1.window else { Issue.record("Expected initial window"); return }
        #expect(w1.windowStartSec == 0)
        #expect(w1.commitFromSec == 0)
        #expect(w1.windowEndSec == 10)
        _ = session.ingest(window: w1, chunkResult: DiarizationResult(
            segments: [.init(startSec: 0, endSec: 10, clusterLabel: "A")],
            clusterEmbeddings: ["A": (speakerA, 10)]
        ))

        // Chunk 2: monologue continues 10..60s; local diarizer over-splits into two clusters for same voice.
        let plan2 = session.planNextWindow(availableDurationSec: 60, turnRanges: [(0, 9.5), (10, 58)])
        guard let w2 = plan2.window else { Issue.record("Expected second window"); return }
        #expect(w2.windowStartSec == 0) // 10s overlap prefix from processedSec=10
        #expect(w2.commitFromSec == 10)
        #expect(w2.windowEndSec == 60)
        let res2 = session.ingest(window: w2, chunkResult: DiarizationResult(
            segments: [
                .init(startSec: 0, endSec: 30, clusterLabel: "X"),
                .init(startSec: 30.1, endSec: 60, clusterLabel: "Y"),
            ],
            clusterEmbeddings: [
                "X": (speakerA, 30),
                "Y": (speakerASlightDrift, 30),
            ]
        ))

        #expect(Set(res2.segments.map(\.clusterLabel)) == ["S1"])
        #expect(res2.segments.count == 1)
        #expect(res2.segments[0].startSec == 0)
        #expect(res2.segments[0].endSec == 60)
        #expect(res2.clusterEmbeddings.count == 1)
        #expect((res2.clusterEmbeddings["S1"]?.durationSec ?? 0) >= 59.5)
    }

    @Test
    func multiSpeakerSwappedLocalIDsStitchDeterministicallyAcrossChunks() throws {
        var session = LiveDiarizationSession()
        let vecA = Self.unitVector(primaryIndex: 1)
        let vecB = Self.unitVector(primaryIndex: 5)

        let w1 = LiveDiarizationWindow(windowStartSec: 0, commitFromSec: 0, windowEndSec: 20)
        _ = session.ingest(window: w1, chunkResult: DiarizationResult(
            segments: [
                .init(startSec: 0, endSec: 10, clusterLabel: "local_0"),
                .init(startSec: 10, endSec: 20, clusterLabel: "local_1"),
            ],
            clusterEmbeddings: [
                "local_0": (vecA, 10),
                "local_1": (vecB, 10),
            ]
        ))

        // Second chunk swaps local IDs: local_0 is now vecB, local_1 is now vecA.
        let w2 = LiveDiarizationWindow(windowStartSec: 10, commitFromSec: 20, windowEndSec: 55)
        let result = session.ingest(window: w2, chunkResult: DiarizationResult(
            segments: [
                .init(startSec: 0, endSec: 25, clusterLabel: "local_0"), // global 10..35 -> vecB (S2)
                .init(startSec: 25, endSec: 45, clusterLabel: "local_1"), // global 35..55 -> vecA (S1)
            ],
            clusterEmbeddings: [
                "local_0": (vecB, 25),
                "local_1": (vecA, 20),
            ]
        ))

        try #require(result.segments.count == 3)
        #expect(result.segments[0] == DiarizedSegment(startSec: 0, endSec: 10, clusterLabel: "S1"))
        #expect(result.segments[1] == DiarizedSegment(startSec: 10, endSec: 35, clusterLabel: "S2"))
        #expect(result.segments[2] == DiarizedSegment(startSec: 35, endSec: 55, clusterLabel: "S1"))
        #expect(result.coveredUntilSec == 55)
    }

    @Test
    func silenceGapJumpsDirectlyToNewSpeechWindow() {
        var session = LiveDiarizationSession()
        let vecA = Self.unitVector(primaryIndex: 2)
        let w1 = LiveDiarizationWindow(windowStartSec: 0, commitFromSec: 0, windowEndSec: 15)
        _ = session.ingest(window: w1, chunkResult: DiarizationResult(
            segments: [.init(startSec: 0, endSec: 15, clusterLabel: "A")],
            clusterEmbeddings: ["A": (vecA, 15)]
        ))

        // 10 minutes of silence, then a turn at 620..635s with audio available through 670s.
        let plan = session.planNextWindow(availableDurationSec: 670, turnRanges: [(0, 15), (620, 635)])
        guard let w2 = plan.window else { Issue.record("Expected window after silence gap"); return }
        #expect(w2.windowStartSec == 610)
        #expect(w2.commitFromSec == 620)
        #expect(w2.windowEndSec == 665)
    }

    @Test
    func shortUnembeddedFragmentInheritsOverlapSpeakerWithoutSpawningDuplicate() {
        var session = LiveDiarizationSession()
        let vecA = Self.unitVector(primaryIndex: 3)
        _ = session.ingest(
            window: LiveDiarizationWindow(windowStartSec: 0, commitFromSec: 0, windowEndSec: 20),
            chunkResult: DiarizationResult(
                segments: [.init(startSec: 0, endSec: 20, clusterLabel: "A")],
                clusterEmbeddings: ["A": (vecA, 20)]
            )
        )

        // Chunk 2 has a short 1.2s interjection without an embedding, overlapping S1 in the overlap prefix.
        let result = session.ingest(
            window: LiveDiarizationWindow(windowStartSec: 10, commitFromSec: 20, windowEndSec: 50),
            chunkResult: DiarizationResult(
                segments: [.init(startSec: 7, endSec: 11.2, clusterLabel: "tiny")], // global 17..21.2
                clusterEmbeddings: [:]
            )
        )
        #expect(Set(result.segments.map(\.clusterLabel)) == ["S1"])
    }

    @Test
    func flushedWAVReadSamplesReadsBoundedSliceWithoutCopyingWholeFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listen-wav-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let url = root.appendingPathComponent("mic.wav")
        let writer = try WavChunkWriter(url: url)
        let sec0 = [Int16](repeating: 0, count: WavChunkWriter.sampleRate)
        let sec1 = [Int16](repeating: 16_384, count: WavChunkWriter.sampleRate) // +0.5
        try sec0.withUnsafeBufferPointer { try writer.append($0) }
        try sec1.withUnsafeBufferPointer { try writer.append($0) }
        try writer.close()

        let wav = try #require(try FlushedWAV(url))
        let slice = try wav.readSamples(fromSec: 1.0, toSec: 1.5)
        #expect(slice.count == WavChunkWriter.sampleRate / 2)
        let first = slice.first ?? 0
        #expect(abs(first - 0.5) < 0.001)
    }

    private actor RecordingIncrementalDiarizer: IncrementalDiarizationProvider {
        private(set) var calls: [(track: AudioTrack, availableSec: Double, sampleCount: Int)] = []
        private(set) var endedMeetings: [MeetingID] = []
        private var sessions: [AudioTrack: LiveDiarizationSession] = [:]

        func diarize(wavURL: URL, track: AudioTrack) async throws -> DiarizationResult {
            Issue.record("Unexpected full-file diarize(wavURL:) call during live incremental resolution")
            return .init(segments: [])
        }

        func diarizeLiveChunk(
            meetingID: MeetingID,
            track: AudioTrack,
            availableDurationSec: Double,
            turnRanges: [(startSec: Double, endSec: Double)],
            startingAt: Double?,
            readSamples: @Sendable (Double, Double) throws -> [Float]
        ) async throws -> LiveDiarizationUpdate {
            var session = sessions[track] ?? LiveDiarizationSession(startingAt: startingAt ?? 0)
            let plan = session.planNextWindow(availableDurationSec: availableDurationSec, turnRanges: turnRanges)
            guard let window = plan.window else {
                return LiveDiarizationUpdate(result: session.hasProcessedChunk ? session.currentResult() : nil,
                                             hasPendingAudio: plan.hasPendingAudio)
            }
            let samples = try readSamples(window.windowStartSec, window.windowEndSec)
            calls.append((track, availableDurationSec, samples.count))
            let vec = LiveDiarizationSessionTests.unitVector(primaryIndex: 0)
            let result = session.ingest(
                window: window,
                chunkResult: DiarizationResult(
                    segments: [.init(startSec: 0, endSec: window.windowEndSec - window.windowStartSec, clusterLabel: "A")],
                    clusterEmbeddings: ["A": (vec, window.windowEndSec - window.windowStartSec)]
                )
            )
            sessions[track] = session
            let rem = session.planNextWindow(availableDurationSec: availableDurationSec, turnRanges: turnRanges)
            return LiveDiarizationUpdate(result: result, hasPendingAudio: rem.hasPendingAudio)
        }

        func endLiveSession(meetingID: MeetingID) async {
            endedMeetings.append(meetingID)
            sessions.removeAll()
        }
    }

    @Test
    func incrementalLiveResolutionAvoidsFullFileSnapshotsAndDefersUncoveredTail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listen-inc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = try StoragePaths(exportRoot: root.appendingPathComponent("export"),
                                     privateRoot: root.appendingPathComponent("private"))
        let store = MeetingStore(paths: paths)
        let voiceprints = try VoiceprintStore(paths: paths)
        let manifest = try await store.startMeeting(title: "Incremental Test", captureMode: .offlineRoom,
                                                    sttEngine: "assemblyai-stt-3-7", privacyMode: true)
        let id = manifest.meetingID

        // Write 10 seconds of mic audio and 1 turn covering 0..8s.
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic)
        let tenSec = [Int16](repeating: 1_000, count: 10 * WavChunkWriter.sampleRate)
        try tenSec.withUnsafeBufferPointer { try writer.append($0) }
        try writer.close()

        let turn1 = TranscriptTurn(startSec: 0, endSec: 8, track: .mic, speaker: "Me",
                                   speakerSource: .trackDefault, text: "Opening remarks")
        try await store.appendTurn(turn1, to: id)

        let diarizer = RecordingIncrementalDiarizer()
        let resolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints, meetings: store)
        let pass1 = try #require(try await resolver.resolveLiveAndApply(
            to: id, privacyMode: true, paths: paths, attendeeHints: [], zoomHints: [],
            threshold: VoiceprintStore.defaultMatchThreshold
        ))

        let calls1 = await diarizer.calls
        #expect(calls1.count == 1)
        #expect(calls1[0].sampleCount == 10 * WavChunkWriter.sampleRate)
        #expect(pass1.meeting.turns.first?.speaker == "Speaker S1")
        #expect(pass1.resolution.skippedTracks.isEmpty)

        // Confirm zero .speakers-*.wav temp snapshots were left behind.
        let audioDir = paths.audioDirectory(id: id)
        let files = try FileManager.default.contentsOfDirectory(atPath: audioDir.path)
        #expect(!files.contains { $0.hasPrefix(".speakers-") })

        // Append a turn straddling processedSec (9..15s) while total WAV is 16s (< 45s incremental threshold).
        let writer2 = try WavChunkWriter(paths: paths, id: id, track: .mic, appending: true)
        let sixSec = [Int16](repeating: 1_000, count: 6 * WavChunkWriter.sampleRate)
        try sixSec.withUnsafeBufferPointer { try writer2.append($0) }
        try writer2.close()

        let turn2 = TranscriptTurn(startSec: 9, endSec: 15, track: .mic, speaker: "Me",
                                   speakerSource: .trackDefault, text: "Straddling turn waits for next chunk")
        try await store.appendTurn(turn2, to: id)

        let pass2 = try #require(try await resolver.resolveLiveAndApply(
            to: id, privacyMode: true, paths: paths, attendeeHints: [], zoomHints: [],
            threshold: VoiceprintStore.defaultMatchThreshold
        ))
        // Still only 1 CoreML call — second chunk deferred until >= 45s new audio arrives; straddling turn2 stays untouched.
        #expect(await diarizer.calls.count == 1)
        #expect(pass2.resolution.skippedTracks.contains(.mic))
        #expect(pass2.meeting.turns.last?.speaker == "Me")

        await resolver.endLiveSession(for: id)
        #expect(await diarizer.endedMeetings == [id])
    }

    @Test
    func intraChunkMergedClustersPreserveTotalDurationAndLongGapUnembeddedDoesNotMisattribute() {
        var session = LiveDiarizationSession()
        let vecA = Self.unitVector(primaryIndex: 4)
        let vecANear = Self.unitVector(primaryIndex: 4, jitter: 0.15)

        // Chunk 1 has two intra-chunk clusters of the same voice: both durations must sum into S1.
        let r1 = session.ingest(
            window: LiveDiarizationWindow(windowStartSec: 0, commitFromSec: 0, windowEndSec: 20),
            chunkResult: DiarizationResult(
                segments: [
                    .init(startSec: 0, endSec: 10, clusterLabel: "A"),
                    .init(startSec: 10.5, endSec: 20, clusterLabel: "B"),
                ],
                clusterEmbeddings: ["A": (vecA, 10), "B": (vecANear, 9.5)]
            )
        )
        #expect(r1.clusterEmbeddings.count == 1)
        #expect((r1.clusterEmbeddings["S1"]?.durationSec ?? 0) >= 19.4)

        // Chunk 2 after a long silence gap (500..501s) with an unembedded fragment must NOT inherit S1 from t=20s.
        let r2 = session.ingest(
            window: LiveDiarizationWindow(windowStartSec: 490, commitFromSec: 500, windowEndSec: 545),
            chunkResult: DiarizationResult(
                segments: [.init(startSec: 10, endSec: 11, clusterLabel: "tiny")], // global 500..501
                clusterEmbeddings: [:]
            )
        )
        #expect(r2.segments.last?.clusterLabel != "S1")
    }

    @Test
    func separateStitchEmbeddingsStitchWhilePreservingVoiceprintEmbeddingDimension() {
        var session = LiveDiarizationSession()
        var wsA = [Float](repeating: 0, count: 256); wsA[0] = 1
        var wsB = [Float](repeating: 0, count: 256); wsB[1] = 1
        let vpA = Self.unitVector(primaryIndex: 0)
        let vpB = Self.unitVector(primaryIndex: 0, jitter: 0.2) // intentionally close in voiceprint space

        let r1 = session.ingest(
            window: LiveDiarizationWindow(windowStartSec: 0, commitFromSec: 0, windowEndSec: 20),
            chunkResult: DiarizationResult(
                segments: [.init(startSec: 0, endSec: 10, clusterLabel: "A"), .init(startSec: 10, endSec: 20, clusterLabel: "B")],
                clusterEmbeddings: ["A": (vpA, 10), "B": (vpB, 10)],
                stitchEmbeddings: ["A": (wsA, 10), "B": (wsB, 10)]
            )
        )
        // Orthogonal 256-d stitch embeddings keep S1 and S2 separate even when 192-d voiceprint vectors are close.
        #expect(r1.clusterEmbeddings.count == 2)
        #expect(r1.clusterEmbeddings["S1"]?.vector.count == 192)
        #expect(r1.clusterEmbeddings["S2"]?.vector.count == 192)

        // Chunk 2: WeSpeaker missing for this chunk (empty stitchEmbeddings); CAM++ fallback still matches S1 without
        // corrupting 256-d stitch centroids or spawning a duplicate speaker.
        let r2 = session.ingest(
            window: LiveDiarizationWindow(windowStartSec: 10, commitFromSec: 20, windowEndSec: 65),
            chunkResult: DiarizationResult(
                segments: [.init(startSec: 10, endSec: 55, clusterLabel: "A")],
                clusterEmbeddings: ["A": (vpA, 45)],
                stitchEmbeddings: [:]
            )
        )
        #expect(r2.clusterEmbeddings.count == 2)
        #expect(r2.segments.last?.clusterLabel == "S1")
    }
}
