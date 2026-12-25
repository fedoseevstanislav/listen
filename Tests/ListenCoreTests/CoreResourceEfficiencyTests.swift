import Foundation
import Testing
@testable import ListenCore

@Suite("CoreResourceEfficiencyTests")
struct CoreResourceEfficiencyTests {
    @Test func energyVADContainsSpeechMatchesFrameEnergies() {
        let vad = EnergyVAD()
        // Empty
        #expect(vad.containsSpeech(in: Data()) == false)

        // Pure silence (1 second = 16,000 samples)
        let silence = Data(count: 16_000 * 2)
        #expect(vad.containsSpeech(in: silence) == false)

        // Speech only in the final short frame
        var tailSpeech = Data(count: 1_000 * 2)
        let loudSample = Int16(12_000).littleEndian
        withUnsafeBytes(of: loudSample) { raw in
            tailSpeech.replaceSubrange((995 * 2)..<(996 * 2), with: raw)
        }
        let expectedTail = vad.frameEnergies(in: tailSpeech).contains { $0 > Double(vad.threshold * vad.threshold) }
        #expect(vad.containsSpeech(in: tailSpeech) == expectedTail)
        #expect(expectedTail == true)

        // Speech in the first frame short-circuits cleanly
        var headSpeech = Data(count: 16_000 * 2)
        withUnsafeBytes(of: loudSample) { raw in
            headSpeech.replaceSubrange(0..<2, with: raw)
        }
        #expect(vad.containsSpeech(in: headSpeech) == true)
    }

    @Test @MainActor func dictationParakeetCacheEvictsWhenIdleAndRespectsPin() async throws {
        final class Counter: @unchecked Sendable {
            var loads = 0
        }
        let counter = Counter()
        let cache = DictationParakeetCache<String>(idleEvictionDelay: .milliseconds(80)) { _ in
            counter.loads += 1
            return "model-\(counter.loads)"
        }

        cache.pin()
        let first = try await cache.provider(cachedModelsOnly: true)
        #expect(first == "model-1")
        try await Task.sleep(for: .milliseconds(150))
        // Pinned: must NOT evict.
        let stillLoaded = try await cache.provider(cachedModelsOnly: true)
        #expect(stillLoaded == "model-1")
        #expect(counter.loads == 1)

        // Unpin: should evict after idle delay and reload on next demand.
        cache.unpin()
        try await Task.sleep(for: .milliseconds(180))
        let reloaded = try await cache.provider(cachedModelsOnly: true)
        #expect(reloaded == "model-2")
        #expect(counter.loads == 2)
    }

    @Test func localArchiveTranscriberUsesInMemorySamplesWithoutTempWav() async throws {
        final class InMemoryLocalProvider: STTProvider, @unchecked Sendable {
            let id = "local-test"
            let isCloud = false
            var wavCalls = 0
            var memoryCalls = 0
            var tempWavSeen = false
            let audioDir: URL

            init(audioDir: URL) { self.audioDir = audioDir }

            func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                            privacyMode: Bool) async throws -> [TranscriptTurn] {
                wavCalls += 1
                return []
            }

            func transcription(pcm16kSamples: [Float], track: AudioTrack, captureMode: CaptureMode,
                               privacyMode: Bool) async throws -> STTResult? {
                memoryCalls += 1
                let files = (try? FileManager.default.contentsOfDirectory(atPath: audioDir.path)) ?? []
                if files.contains(where: { $0.hasPrefix(".stt-") }) {
                    tempWavSeen = true
                }
                let duration = Double(pcm16kSamples.count) / 16_000
                return STTResult(turns: [
                    TranscriptTurn(startSec: 0, endSec: duration, track: track,
                                   speaker: "Me", speakerSource: .trackDefault, text: "hello world")
                ])
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listen-mem-stt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(exportRoot: root.appendingPathComponent("export"),
                                     privateRoot: root.appendingPathComponent("private"))
        let store = MeetingStore(paths: paths)
        let manifest = try await store.startMeeting(title: "Local Mem", captureMode: .onlineSolo, sttEngine: "local-test")

        let writer = try WavChunkWriter(paths: paths, id: manifest.meetingID, track: .mic)
        // Write 5 seconds of voiced 16 kHz PCM
        var samples = [Int16](repeating: 0, count: 16_000 * 5)
        for i in samples.indices { samples[i] = Int16((sin(Double(i) * 0.1) * 8000).rounded()) }
        try samples.withUnsafeBufferPointer { try writer.append($0, now: .now) }
        try writer.close()

        let audioDir = paths.audioDirectory(id: manifest.meetingID)
        let provider = InMemoryLocalProvider(audioDir: audioDir)
        let transcriber = ArchiveTranscriber(paths: paths, meeting: manifest,
                                             dispatcher: STTDispatcher(provider: provider), store: store)
        let turns = try await transcriber.transcribeAvailable(final: true)
        #expect(turns.count == 1)
        #expect(turns[0].text == "hello world")
        #expect(provider.memoryCalls == 1)
        #expect(provider.wavCalls == 0)
        #expect(provider.tempWavSeen == false)
    }

    @Test func meetingStoreChronologicalAppendAndLiveDraftsPreserveOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listen-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(exportRoot: root.appendingPathComponent("export"),
                                     privateRoot: root.appendingPathComponent("private"))
        let store = MeetingStore(paths: paths)
        let manifest = try await store.startMeeting(title: "Order Test", captureMode: .onlineSolo, sttEngine: "test")

        let t1 = TranscriptTurn(turnID: "t1", isFinal: true, startSec: 0, endSec: 2, track: .mic, speaker: "Me", speakerSource: .trackDefault, text: "first")
        let t2 = TranscriptTurn(turnID: "t2", isFinal: true, startSec: 3, endSec: 5, track: .mic, speaker: "Me", speakerSource: .trackDefault, text: "second")
        let d1 = TranscriptTurn(turnID: "d1", isFinal: false, startSec: 6, endSec: 8, track: .mic, speaker: "Me", speakerSource: .trackDefault, text: "draft")
        _ = try await store.replaceLiveTurns([t1, t2, d1], on: .mic, in: manifest.meetingID)

        // Append-only chronological final batch after promoting draft
        let d1Final = TranscriptTurn(turnID: "d1", isFinal: true, startSec: 6, endSec: 8, track: .mic, speaker: "Me", speakerSource: .trackDefault, text: "third")
        let t4 = TranscriptTurn(turnID: "t4", isFinal: true, startSec: 9, endSec: 11, track: .mic, speaker: "Me", speakerSource: .trackDefault, text: "fourth")
        _ = try await store.replaceLiveTurns([d1Final, t4], on: .mic, in: manifest.meetingID)

        // Out-of-order turn followed by chronological replace must still end up sorted.
        let early = TranscriptTurn(turnID: "t0", isFinal: true, startSec: 1, endSec: 1.5, track: .system, speaker: "Remote", speakerSource: .trackDefault, text: "early")
        try await store.appendTurn(early, to: manifest.meetingID)
        let t5 = TranscriptTurn(turnID: "t5", isFinal: true, startSec: 12, endSec: 14, track: .mic, speaker: "Me", speakerSource: .trackDefault, text: "fifth")
        _ = try await store.replaceLiveTurns([t5], on: .mic, in: manifest.meetingID)

        let finalized = try await store.finalizeLiveTurns(for: manifest.meetingID)
        let starts = finalized.map(\.startSec)
        #expect(starts == starts.sorted())
        #expect(finalized.map(\.turnID) == ["t1", "t0", "t2", "d1", "t4", "t5"])
    }

    @Test func meetingStoreDeduplicatesDuplicateTurnIDsInSingleBatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listen-dup-ids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(exportRoot: root.appendingPathComponent("export"),
                                     privateRoot: root.appendingPathComponent("private"))
        let store = MeetingStore(paths: paths)
        let manifest = try await store.startMeeting(title: "Dup IDs", captureMode: .onlineSolo, sttEngine: "test")

        let first = TranscriptTurn(turnID: "dup", isFinal: false, startSec: 0, endSec: 2, track: .mic,
                                   speaker: "Me", speakerSource: .trackDefault, text: "original")
        _ = try await store.replaceLiveTurns([first], on: .mic, in: manifest.meetingID)

        // Modified followed by original with the same draft ID must deduplicate before changed/removed,
        // keeping the journal valid for replay.
        let modified = TranscriptTurn(turnID: "dup", isFinal: false, startSec: 0, endSec: 2.2, track: .mic,
                                      speaker: "Me", speakerSource: .trackDefault, text: "modified")
        _ = try await store.replaceLiveTurns([modified, first], on: .mic, in: manifest.meetingID)

        // Original followed by latest final with the same draft ID must persist only "latest".
        let latest = TranscriptTurn(turnID: "dup", isFinal: true, startSec: 0, endSec: 2.5, track: .mic,
                                    speaker: "Me", speakerSource: .trackDefault, text: "latest")
        _ = try await store.replaceLiveTurns([first, latest], on: .mic, in: manifest.meetingID)

        let finalized = try await store.finalizeLiveTurns(for: manifest.meetingID)
        #expect(finalized.count == 1)
        #expect(finalized[0].turnID == "dup")
        #expect(finalized[0].text == "latest")

        _ = try await store.finalizeMeeting(manifest.meetingID)
        let reloaded = try await store.details(for: manifest.meetingID, privacyMode: false)
        #expect(reloaded?.turns.count == 1)
        #expect(reloaded?.turns[0].text == "latest")
    }

    @Test func wavChunkWriterReadsFlushed16kMonoFastPathAndRejectsNon16k() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("listen-wav-fast-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try StoragePaths(exportRoot: root.appendingPathComponent("export"),
                                     privateRoot: root.appendingPathComponent("private"))
        let id = MeetingID()
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic)
        let pcm: [Int16] = [0, 16_384, -16_384, 32_767]
        try pcm.withUnsafeBufferPointer { try writer.append($0, now: .now) }
        try writer.close()

        let url = paths.audioDirectory(id: id).appendingPathComponent("mic.wav")
        let read = try WavChunkWriter.readFlushed16kMonoSamples(from: url)
        #expect(read?.count == 4)
        #expect(abs((read?[1] ?? 0) - 0.5) < 0.001)

        // Corrupt sample rate in header -> must return nil so caller falls back to AVAudioConverter.
        var badHeader = try Data(contentsOf: url)
        badHeader[24] = 0x44 // not 16000 Hz
        let badURL = root.appendingPathComponent("bad.wav")
        try badHeader.write(to: badURL)
        #expect(try WavChunkWriter.readFlushed16kMonoSamples(from: badURL) == nil)
    }

    @Test("DocumentCachePolicy evicts oldest unpinned documents while preserving pinned ones")
    func documentCachePolicyEvictsOldestUnpinned() {
        let ids = (0..<7).map { _ in MeetingID() }
        var order: [MeetingID] = []
        for id in ids { DocumentCachePolicy.touch(id, in: &order) }
        // Touch oldest so ids[1] becomes the oldest unpinned entry.
        DocumentCachePolicy.touch(ids[0], in: &order)

        let pinned: Set<MeetingID> = [ids[1], ids[6]] // e.g., dirty notes + currently selected
        let evicted = DocumentCachePolicy.evictableIDs(
            accessOrder: order,
            cachedIDs: Set(ids),
            pinnedIDs: pinned,
            maxCount: 5
        )
        #expect(evicted == [ids[2], ids[3]])

        // 5 already-pinned documents + 1 newly started recording pinned must evict 0 documents.
        let fivePinned = Array(ids.prefix(5))
        let newlyRecording = ids[5]
        var recordingOrder = fivePinned
        DocumentCachePolicy.touch(newlyRecording, in: &recordingOrder)
        let recordingEvicted = DocumentCachePolicy.evictableIDs(
            accessOrder: recordingOrder,
            cachedIDs: Set(fivePinned + [newlyRecording]),
            pinnedIDs: Set(fivePinned + [newlyRecording]),
            maxCount: 5
        )
        #expect(recordingEvicted.isEmpty)
    }

    @Test("assemblyAIKeyterms stops lazily without scanning people once limit is reached")
    func keytermsStopsLazilyAtLimit() {
        let dictionary = PersonalDictionary(terms: (0..<100).map { "Term \($0)" })
        var peopleScanned = 0
        let lazyPeople = (0..<500).lazy.map { idx -> String in
            peopleScanned += 1
            return "Person \(idx)"
        }
        let result = dictionary.assemblyAIKeyterms(attendees: EmptyCollection<String>(), people: lazyPeople, limit: 100)
        #expect(result.count == 100)
        #expect(peopleScanned == 0)
    }

    @Test("planChunkedArchiveWindows tiles >360s archives contiguously without double-committing overlap seams")
    func chunkedArchiveWindowsNeverDoubleCommitSeams() {
        let windows = LiveDiarizationSession.planChunkedArchiveWindows(durationSec: 400, windowSec: 180, overlapSec: 10)
        #expect(windows == [
            LiveDiarizationWindow(windowStartSec: 0, commitFromSec: 0, windowEndSec: 180),
            LiveDiarizationWindow(windowStartSec: 170, commitFromSec: 180, windowEndSec: 350),
            LiveDiarizationWindow(windowStartSec: 340, commitFromSec: 350, windowEndSec: 400),
        ])

        var vecA = [Float](repeating: 0, count: VoiceprintStore.dim); vecA[0] = 1
        var vecB = [Float](repeating: 0, count: VoiceprintStore.dim); vecB[1] = 1
        var session = LiveDiarizationSession(startingAt: 0, config: .init(overlapSec: 10, maxWindowSec: 180))

        // Speaker change right inside the 170..180s seam (A ends at 175s, B starts at 175s and continues past 180s).
        let chunk1 = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 175, clusterLabel: "L1"),
                DiarizedSegment(startSec: 175, endSec: 180, clusterLabel: "L2"),
            ],
            clusterEmbeddings: ["L1": (vecA, 175), "L2": (vecB, 5)],
            stitchEmbeddings: ["L1": (vecA, 175), "L2": (vecB, 5)]
        )
        let chunk2 = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 5, clusterLabel: "L1"),     // 170..175s overlap
                DiarizedSegment(startSec: 5, endSec: 180, clusterLabel: "L2"),   // 175..350s
            ],
            clusterEmbeddings: ["L1": (vecA, 5), "L2": (vecB, 175)],
            stitchEmbeddings: ["L1": (vecA, 5), "L2": (vecB, 175)]
        )
        let chunk3 = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 60, clusterLabel: "L1"),    // 340..400s (B continues)
            ],
            clusterEmbeddings: ["L1": (vecB, 60)],
            stitchEmbeddings: ["L1": (vecB, 60)]
        )

        _ = session.ingest(window: windows[0], chunkResult: chunk1)
        _ = session.ingest(window: windows[1], chunkResult: chunk2)
        _ = session.ingest(window: windows[2], chunkResult: chunk3)
        let final = session.currentResult()

        // Segments must be strictly non-overlapping, monotonic, and total exactly 400s (A=175s, B=225s).
        for i in 1..<final.segments.count {
            #expect(final.segments[i].startSec >= final.segments[i - 1].endSec - 0.001)
        }
        let totalDur = final.segments.reduce(0.0) { $0 + ($1.endSec - $1.startSec) }
        #expect(abs(totalDur - 400.0) < 0.01)
        let durationsBySpeaker = Dictionary(grouping: final.segments, by: \.clusterLabel)
            .mapValues { segs in segs.reduce(0.0) { $0 + ($1.endSec - $1.startSec) } }
        #expect(durationsBySpeaker.count == 2)
        let sortedDurations = durationsBySpeaker.values.sorted()
        #expect(abs(sortedDurations[0] - 175.0) < 0.01)
        #expect(abs(sortedDurations[1] - 225.0) < 0.01)

        // Exact final tail coverage even for tiny <50ms remainders past a window seam.
        for tailDuration in [180.01, 350.04, 350.05] {
            let tailWindows = LiveDiarizationSession.planChunkedArchiveWindows(
                durationSec: tailDuration, windowSec: 180, overlapSec: 10
            )
            #expect(tailWindows.first?.commitFromSec == 0)
            #expect(tailWindows.last?.windowEndSec == tailDuration)
            for idx in 1..<tailWindows.count {
                #expect(tailWindows[idx].commitFromSec == tailWindows[idx - 1].windowEndSec)
                #expect(tailWindows[idx].windowStartSec == tailWindows[idx].commitFromSec - 10)
            }
        }
    }

    @Test("EnhancementTranscriptFreshness restarts or rejects when turns change during detached formatting")
    func enhancementFreshnessRejectsSameSequenceTurnChangeDuringFormat() {
        #expect(EnhancementTranscriptFreshness.evaluate(
            startedTranscript: "t1", latestTranscript: "t1",
            generationBeforeFormat: 4, generationAfterFormat: 4,
            attempt: 1, maxRestarts: 1
        ) == .accept)

        // Same-sequence speaker update bumps generation while formatting is suspended -> restart if budget remains.
        #expect(EnhancementTranscriptFreshness.evaluate(
            startedTranscript: "t1", latestTranscript: "t1",
            generationBeforeFormat: 4, generationAfterFormat: 5,
            attempt: 0, maxRestarts: 1
        ) == .restart)

        // On final attempt (retry budget exhausted), stale output is rejected rather than accepted.
        #expect(EnhancementTranscriptFreshness.evaluate(
            startedTranscript: "t1", latestTranscript: "t1",
            generationBeforeFormat: 4, generationAfterFormat: 5,
            attempt: 1, maxRestarts: 1
        ) == .rejectStale)
    }
}
