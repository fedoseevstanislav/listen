import Darwin
import Foundation
import Testing
@testable import ListenCore

@Suite("SpeakerAttributionAndCleanup")
struct SpeakerAttributionAndCleanupTests {
    private static func basis(_ index: Int, secondary: (Int, Float)? = nil) -> [Float] {
        var v = [Float](repeating: 0, count: VoiceprintStore.dim)
        v[index] = 1
        if let (j, weight) = secondary {
            v[j] = weight
        }
        return VoiceprintStore.normalized(v) ?? v
    }

    @Test("hybrid scoring rescues multi-mic probes that flat centroids miss")
    func hybridScoringRescuesMultiMicProbe() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: fixture.make())
        let speaker = try await store.createProfile(displayName: "Remote Colleague")

        // Three distinct microphones/environments along orthogonal axes.
        try await store.enrollSample(profileID: speaker.id, vector: Self.basis(0), durationSec: 10)
        try await store.enrollSample(profileID: speaker.id, vector: Self.basis(1), durationSec: 10)
        try await store.enrollSample(profileID: speaker.id, vector: Self.basis(2), durationSec: 10)

        // Probe matches mic #2 strongly (0.95), which would only score 0.55 against a 3-way flat centroid (< 0.58),
        // but hybrid50 scores 0.5 * 0.548 + 0.5 * 0.95 = 0.749 -> clean match!
        let probe = Self.basis(1, secondary: (3, 0.32))
        let diag = try await store.matchWithDiagnostics(vector: probe, durationSec: 12)
        #expect(diag.outcome == .matched)
        #expect(diag.winner?.id == speaker.id)
        #expect((diag.winnerScore ?? 0) > 0.72)
        #expect(diag.topCandidates.first?.maxSampleScore ?? 0 > 0.90)
        #expect(diag.topCandidates.first?.centroidScore ?? 1 < 0.58)
    }

    @Test("enrollCleanSample rejects contaminated samples, skips duplicates, fixes mislabels, and caps at 6")
    func enrollCleanSampleGuardsContaminationAndDuplicates() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: fixture.make())
        let alice = try await store.createProfile(displayName: "Alice")
        let bob = try await store.createProfile(displayName: "Bob")

        let a1 = Self.basis(0)
        let b1 = Self.basis(1)
        let rA = try await store.enrollCleanSample(profileID: alice.id, vector: a1, durationSec: 10)
        let rB = try await store.enrollCleanSample(profileID: bob.id, vector: b1, durationSec: 10)
        guard case .enrolled = rA, case .enrolled = rB else {
            Issue.record("Expected initial enrollments to succeed")
            return
        }

        // Near-duplicate of Alice (>= 0.88) is skipped.
        let nearDup = Self.basis(0, secondary: (10, 0.15))
        let dupOutcome = try await store.enrollCleanSample(profileID: alice.id, vector: nearDup, durationSec: 10)
        #expect(dupOutcome == .skippedDuplicate)

        // Contaminated sample closer to Bob than Alice is rejected.
        let contaminated = Self.basis(1, secondary: (0, 0.35))
        let contOutcome = try await store.enrollCleanSample(profileID: alice.id, vector: contaminated, durationSec: 10)
        if case .rejectedContaminated(let conflicting, _) = contOutcome {
            #expect(conflicting == "Bob")
        } else {
            Issue.record("Expected contaminated sample to be rejected, got \(contOutcome)")
        }

        // Correcting a mislabel (moving same cluster sampleID from Bob -> Alice) must not conflict with itself.
        let clusterSampleID = "mtg1:system:cluster:S1"
        let mislabeledVec = Self.basis(2)
        _ = try await store.enrollSample(profileID: bob.id, vector: mislabeledVec, durationSec: 8, id: clusterSampleID)
        let fixedOutcome = try await store.enrollCleanSample(
            profileID: alice.id, vector: mislabeledVec, durationSec: 8, id: clusterSampleID
        )
        #expect(fixedOutcome == .enrolled(sampleID: clusterSampleID))
        let bobSamples = try await store.listSamples(profileID: bob.id)
        #expect(!bobSamples.contains { $0.id == clusterSampleID })

        // Cap at maxDiverseSamplesPerProfile (6): even if a profile already has 8 samples,
        // enrollCleanSample restores the 6-sample cap cleanly.
        let crowded = try await store.createProfile(displayName: "Crowded")
        for axis in 30..<38 {
            _ = try await store.enrollSample(profileID: crowded.id, vector: Self.basis(axis), durationSec: 8)
        }
        #expect(try await store.listSamples(profileID: crowded.id).count == 8)
        _ = try await store.enrollCleanSample(profileID: crowded.id, vector: Self.basis(40), durationSec: 8)
        #expect(try await store.listSamples(profileID: crowded.id).count == VoiceprintStore.maxDiverseSamplesPerProfile)
    }

    @Test("pruneContaminatedSamples removes samples closer to another profile while preserving clean ones")
    func pruneContaminatedSamplesCleansPoisonedProfile() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: fixture.make())
        let alice = try await store.createProfile(displayName: "Alice")
        let bob = try await store.createProfile(displayName: "Bob")

        // Alice has two clean samples (axis 0 + slight variant) and one poisoned sample near Bob (axis 1).
        let clean1 = try await store.enrollSample(profileID: alice.id, vector: Self.basis(0), durationSec: 10)
        let clean2 = try await store.enrollSample(profileID: alice.id,
                                                  vector: Self.basis(0, secondary: (5, 0.3)), durationSec: 10)
        let poisoned = try await store.enrollSample(profileID: alice.id,
                                                    vector: Self.basis(1, secondary: (0, 0.2)), durationSec: 20)
        let bobClean = try await store.enrollSample(profileID: bob.id, vector: Self.basis(1), durationSec: 10)

        let pruned = try await store.pruneContaminatedSamples()
        #expect(pruned.count == 1)
        #expect(pruned.first?.sampleID == poisoned)
        #expect(pruned.first?.profileID == alice.id)
        #expect(pruned.first?.conflictingProfileName == "Bob")

        let remainingAlice = Set(try await store.listSamples(profileID: alice.id).map(\.id))
        let remainingBob = Set(try await store.listSamples(profileID: bob.id).map(\.id))
        #expect(remainingAlice == Set([clean1, clean2]))
        #expect(remainingBob == Set([bobClean]))
    }

    @Test("SpeakerAttributionLog writes 0600 JSONL, refuses symlinks, and trims above maxBytes")
    func attributionLogWritesTrimsAndRefusesSymlinks() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let log = SpeakerAttributionLog(paths: paths, maxBytes: 16_384, retainBytes: 8_192)
        let profile = SpeakerProfile(id: "p1", displayName: "Speaker A", isSelf: false, sampleCount: 2)
        let diag = VoiceprintMatchDiagnostics(
            modelID: VoiceprintStore.modelID, threshold: 0.58, requiredMargin: 0.07,
            outcome: .matched, winner: profile, winnerScore: 0.78, margin: 0.25,
            topCandidates: [
                VoiceprintCandidateScore(profile: profile, score: 0.78, centroidScore: 0.72,
                                         maxSampleScore: 0.84, sampleCount: 2, hinted: false)
            ]
        )
        let meetingID = MeetingID()
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 45.2, diagnostics: diag)
        await log.logManualRelabel(meetingID: meetingID, cluster: "system:cluster:S1",
                                   targetProfile: "Speaker A", durationSec: 45.2,
                                   enrollmentOutcome: .skippedDuplicate)

        let url = paths.privateRoot.appendingPathComponent("speaker-attribution.jsonl")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].contains("\"match_attempt\""))
        #expect(lines[1].contains("\"manual_relabel\""))

        // Exceed maxBytes and confirm trimming preserves valid JSONL lines.
        for _ in 0..<80 {
            await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                      cluster: "system:cluster:S1", durationSec: 45.2, diagnostics: diag)
        }
        let trimmedData = try Data(contentsOf: url)
        #expect(trimmedData.count <= 16_384)
        let trimmedLines = String(decoding: trimmedData, as: UTF8.self).split(separator: "\n")
        for line in trimmedLines {
            #expect(line.first == "{" && line.last == "}")
        }

        // Symlink refusal: replace file with symlink pointing into exportRoot and ensure target stays untouched.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: paths.exportRoot, withIntermediateDirectories: true)
        let outside = paths.exportRoot.appendingPathComponent("outside.jsonl")
        try Data("original".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 12.0, diagnostics: diag)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "original")

        // Path-traversal fileName is rejected and never writes outside privateRoot.
        let escapeLog = SpeakerAttributionLog(paths: paths, fileName: "../escape.jsonl")
        await escapeLog.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                        cluster: "system:cluster:S1", durationSec: 12.0, diagnostics: diag)
        let escapedURL = paths.privateRoot.deletingLastPathComponent().appendingPathComponent("escape.jsonl")
        #expect(!FileManager.default.fileExists(atPath: escapedURL.path))

        // Permissive pre-existing file mode (0o644) is tightened to 0o600 on append.
        let permURL = paths.privateRoot.appendingPathComponent("perm-check.jsonl")
        try Data().write(to: permURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: permURL.path)
        let permLog = SpeakerAttributionLog(paths: paths, fileName: "perm-check.jsonl")
        await permLog.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                      cluster: "system:cluster:S1", durationSec: 12.0, diagnostics: diag)
        let tightened = (try FileManager.default.attributesOfItem(atPath: permURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(tightened == 0o600)
    }

    @Test("SpeakerAttributionLog deduplicates identical live polls while always logging transitions and final passes")
    func attributionLogDeduplicatesLivePolls() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let log = SpeakerAttributionLog(paths: paths)
        let meetingID = MeetingID()
        let speakerA = SpeakerProfile(id: "p1", displayName: "Speaker A", isSelf: false, sampleCount: 2)

        let unmatched = VoiceprintMatchDiagnostics(
            modelID: VoiceprintStore.modelID, threshold: 0.58, requiredMargin: 0.07,
            outcome: .belowThreshold, winner: nil, winnerScore: 0.35, margin: nil,
            topCandidates: [
                VoiceprintCandidateScore(profile: speakerA, score: 0.35, centroidScore: 0.35,
                                         maxSampleScore: 0.35, sampleCount: 2, hinted: false)
            ]
        )
        let matched = VoiceprintMatchDiagnostics(
            modelID: VoiceprintStore.modelID, threshold: 0.58, requiredMargin: 0.07,
            outcome: .matched, winner: speakerA, winnerScore: 0.82, margin: 0.40,
            topCandidates: [
                VoiceprintCandidateScore(profile: speakerA, score: 0.82, centroidScore: 0.80,
                                         maxSampleScore: 0.84, sampleCount: 2, hinted: false)
            ]
        )

        // First live poll logged; next two identical live polls suppressed.
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 15, diagnostics: unmatched, isFinal: false)
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 45, diagnostics: unmatched, isFinal: false)
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 75, diagnostics: unmatched, isFinal: false)
        // Transition to matched is logged; repeat matched live poll is suppressed.
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 105, diagnostics: matched, isFinal: false)
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 135, diagnostics: matched, isFinal: false)
        // Final pass is always logged even when outcome matches the last live poll.
        await log.logMatchAttempt(meetingID: meetingID, captureMode: .onlineSolo, track: .system,
                                  cluster: "system:cluster:S1", durationSec: 180, diagnostics: matched, isFinal: true)

        let url = paths.privateRoot.appendingPathComponent("speaker-attribution.jsonl")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].contains("\"below_threshold\""))
        #expect(lines[1].contains("\"matched\""))
        #expect(lines[2].contains("\"durationSec\":180"))
    }

    private struct StaticDiarizer: DiarizationProvider {
        let result: DiarizationResult
        func diarize(wavURL: URL, track: AudioTrack) async throws -> DiarizationResult { result }
    }

    @Test("HybridSpeakerResolver folds tiny phantom system micro-clusters conservatively")
    func systemMicroClusterPruningRespectsDominanceAndSimilarity() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let dummyWav = paths.privateRoot.appendingPathComponent("dummy.wav")
        try FileManager.default.createDirectory(at: paths.privateRoot, withIntermediateDirectories: true)
        try Data().write(to: dummyWav)

        // Case 1: 1-on-1 call (dominant remote speaker >= 75%):
        // - Contradictory orthogonal embedded guest (S2) is PRESERVED (zero false-positive speaker merge).
        // - Similar embedded glitch (S3, cosine >= 0.55) and unembedded sub-2s glitch (S4, 1.5s) fold into S1.
        // - Unembedded guests >= 2.0s (S5 at 2.0s, S6 at 4.0s) are PRESERVED.
        let oneOnOneResult = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 300, clusterLabel: "S1"),
                DiarizedSegment(startSec: 305, endSec: 309, clusterLabel: "S2"),
                DiarizedSegment(startSec: 312, endSec: 316, clusterLabel: "S3"),
                DiarizedSegment(startSec: 320, endSec: 321.5, clusterLabel: "S4"),
                DiarizedSegment(startSec: 325, endSec: 327.0, clusterLabel: "S5"),
                DiarizedSegment(startSec: 330, endSec: 334.0, clusterLabel: "S6"),
            ],
            clusterEmbeddings: [
                "S1": (Self.basis(0), 300),
                "S2": (Self.basis(1), 4),                       // orthogonal -> kept as S2
                "S3": (Self.basis(0, secondary: (2, 0.5)), 4),  // cosine ~0.89 with S1 -> folds to S1
            ]
        )
        let oneOnOneResolver = HybridSpeakerResolver(
            diarizer: StaticDiarizer(result: oneOnOneResult), voiceprints: voiceprints, meetings: meetings
        )
        let oneOnOneTurns = [
            TranscriptTurn(turnID: "t1", startSec: 0, endSec: 300, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Main remote speaker."),
            TranscriptTurn(turnID: "t2", startSec: 305, endSec: 309, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Brief guest interruption."),
            TranscriptTurn(turnID: "t3", startSec: 312, endSec: 316, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Same speaker glitch."),
            TranscriptTurn(turnID: "t4", startSec: 320, endSec: 321.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Brief laugh."),
            TranscriptTurn(turnID: "t5", startSec: 325, endSec: 327.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Two-second unembedded guest."),
            TranscriptTurn(turnID: "t6", startSec: 330, endSec: 334.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Four-second unembedded guest."),
        ]
        let oneOnOneResolved = try await oneOnOneResolver.resolve(
            mode: .onlineSolo, tracks: [.system: dummyWav], turns: oneOnOneTurns
        )
        let oneOnOneByID = Dictionary(uniqueKeysWithValues: oneOnOneResolved.turns.map { ($0.turnID, $0.speakerCluster) })
        #expect(oneOnOneByID["t1"] == "system:cluster:S1")
        #expect(oneOnOneByID["t2"] == "system:cluster:S2")
        #expect(oneOnOneByID["t3"] == "system:cluster:S1")
        #expect(oneOnOneByID["t4"] == "system:cluster:S1")
        #expect(oneOnOneByID["t5"] == "system:cluster:S5")
        #expect(oneOnOneByID["t6"] == "system:cluster:S6")

        // Case 2: Multi-speaker call (two main remote speakers, neither >= 75%) folds a tiny high-similarity glitch
        // (>= 0.55) into its matching speaker, while keeping a distinct low-similarity guest untouched.
        let multiResult = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 200, clusterLabel: "S1"),
                DiarizedSegment(startSec: 200, endSec: 400, clusterLabel: "S2"),
                DiarizedSegment(startSec: 405, endSec: 410, clusterLabel: "S3"),
                DiarizedSegment(startSec: 415, endSec: 420, clusterLabel: "S4"),
            ],
            clusterEmbeddings: [
                "S1": (Self.basis(0), 200),
                "S2": (Self.basis(1), 200),
                "S3": (Self.basis(1, secondary: (2, 0.5)), 5), // cosine ~0.89 with S2 -> folds to S2
                "S4": (Self.basis(3), 5),                      // orthogonal (0.0) -> kept as S4
            ]
        )
        let multiResolver = HybridSpeakerResolver(
            diarizer: StaticDiarizer(result: multiResult), voiceprints: voiceprints, meetings: meetings
        )
        let multiTurns = [
            TranscriptTurn(turnID: "m1", startSec: 0, endSec: 200, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "First speaker."),
            TranscriptTurn(turnID: "m2", startSec: 200, endSec: 400, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Second speaker."),
            TranscriptTurn(turnID: "m3", startSec: 405, endSec: 410, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Glitch from second."),
            TranscriptTurn(turnID: "m4", startSec: 415, endSec: 420, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Brief guest hello."),
        ]
        let multiResolved = try await multiResolver.resolve(
            mode: .onlineSolo, tracks: [.system: dummyWav], turns: multiTurns
        )
        let byID = Dictionary(uniqueKeysWithValues: multiResolved.turns.map { ($0.turnID, $0.speakerCluster) })
        #expect(byID["m1"] == "system:cluster:S1")
        #expect(byID["m2"] == "system:cluster:S2")
        #expect(byID["m3"] == "system:cluster:S2")
        #expect(byID["m4"] == "system:cluster:S4")
    }

    @Test("Backchannel-only system micro-clusters fold into dominant 1-on-1 speaker and unlock Calendar naming")
    func backchannelMicroClustersFoldAndUnlockCalendarNaming() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let voiceprints = try VoiceprintStore(paths: paths)
        let meetings = MeetingStore(paths: paths)
        let dummyWav = paths.privateRoot.appendingPathComponent("dummy.wav")
        try FileManager.default.createDirectory(at: paths.privateRoot, withIntermediateDirectories: true)
        try Data().write(to: dummyWav)

        // 1-on-1 call: S1 dominates (>= 85%, 800 s). S2 (1 turn, 1.5 s) and S3 (4 backchannel turns, 7 s)
        // contain pure RU/EN backchannels and fold into S1 so Calendar names the single remote speaker.
        let oneOnOneResult = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 800, clusterLabel: "S1"),
                DiarizedSegment(startSec: 805, endSec: 806.5, clusterLabel: "S2"),
                DiarizedSegment(startSec: 810, endSec: 811.5, clusterLabel: "S3"),
                DiarizedSegment(startSec: 820, endSec: 822.0, clusterLabel: "S3"),
                DiarizedSegment(startSec: 830, endSec: 831.5, clusterLabel: "S3"),
                DiarizedSegment(startSec: 840, endSec: 842.0, clusterLabel: "S3"),
            ],
            clusterEmbeddings: [
                "S1": (Self.basis(0), 800),
                "S2": (Self.basis(1), 1.5),
                "S3": (Self.basis(2), 7.0),
            ]
        )
        let resolver = HybridSpeakerResolver(
            diarizer: StaticDiarizer(result: oneOnOneResult), voiceprints: voiceprints, meetings: meetings
        )
        let turns = [
            TranscriptTurn(turnID: "b1", startSec: 0, endSec: 800, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Main discussion."),
            TranscriptTurn(turnID: "b2", startSec: 805, endSec: 806.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Да-да-да, согласен."),
            TranscriptTurn(turnID: "b3a", startSec: 810, endSec: 811.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Угу. Угу."),
            TranscriptTurn(turnID: "b3b", startSec: 820, endSec: 822.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Угу. Прикольно."),
            TranscriptTurn(turnID: "b3c", startSec: 830, endSec: 831.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Хм. Угу."),
            TranscriptTurn(turnID: "b3d", startSec: 840, endSec: 842.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Okay, sure."),
        ]
        let resolved = try await resolver.resolve(
            mode: .onlineSolo, tracks: [.system: dummyWav], turns: turns, attendeeHints: ["Alex Rivera"]
        )
        #expect(resolved.turns.allSatisfy { $0.speakerCluster == "system:cluster:S1" })
        #expect(resolved.turns.allSatisfy { $0.speaker == "Alex Rivera" && $0.speakerSource == .calendarAttendee })

        // Substantive 4-turn guest (non-backchannel words) must NOT be folded even at < 2% duration.
        let guestTurns = [
            TranscriptTurn(turnID: "g1", startSec: 0, endSec: 800, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Main discussion."),
            TranscriptTurn(turnID: "g2a", startSec: 810, endSec: 811.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Wait."),
            TranscriptTurn(turnID: "g2b", startSec: 820, endSec: 822.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "I disagree."),
            TranscriptTurn(turnID: "g2c", startSec: 830, endSec: 831.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Check budget."),
            TranscriptTurn(turnID: "g2d", startSec: 840, endSec: 842.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Let's pause."),
        ]
        let guestResolved = try await resolver.resolve(
            mode: .onlineSolo, tracks: [.system: dummyWav], turns: guestTurns, attendeeHints: ["Alex Rivera"]
        )
        let guestByID = Dictionary(uniqueKeysWithValues: guestResolved.turns.map { ($0.turnID, $0.speakerCluster) })
        #expect(guestByID["g1"] == "system:cluster:S1")
        #expect(guestByID["g2b"] == "system:cluster:S3")

        // Mixed-cluster safety: when a 4-turn backchannel cluster coexists with an unembedded 1.5 s
        // substantive guest ("Cancel the contract"), the backchannel cluster folds into S1 while the
        // substantive unembedded guest is PRESERVED (never unconditionally folded).
        let mixedResult = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 800, clusterLabel: "S1"),
                DiarizedSegment(startSec: 810, endSec: 811.5, clusterLabel: "S2"),
                DiarizedSegment(startSec: 820, endSec: 822.0, clusterLabel: "S2"),
                DiarizedSegment(startSec: 830, endSec: 831.5, clusterLabel: "S2"),
                DiarizedSegment(startSec: 840, endSec: 842.0, clusterLabel: "S2"),
                DiarizedSegment(startSec: 850, endSec: 851.5, clusterLabel: "S3"),
            ],
            clusterEmbeddings: [
                "S1": (Self.basis(0), 800),
                "S2": (Self.basis(1), 7.0),
            ]
        )
        let mixedResolver = HybridSpeakerResolver(
            diarizer: StaticDiarizer(result: mixedResult), voiceprints: voiceprints, meetings: meetings
        )
        let mixedTurns = [
            TranscriptTurn(turnID: "x1", startSec: 0, endSec: 800, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Main discussion."),
            TranscriptTurn(turnID: "x2a", startSec: 810, endSec: 811.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Угу."),
            TranscriptTurn(turnID: "x2b", startSec: 820, endSec: 822.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Угу."),
            TranscriptTurn(turnID: "x2c", startSec: 830, endSec: 831.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Хм."),
            TranscriptTurn(turnID: "x2d", startSec: 840, endSec: 842.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Okay."),
            TranscriptTurn(turnID: "x3", startSec: 850, endSec: 851.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Cancel the contract."),
        ]
        let mixedResolved = try await mixedResolver.resolve(
            mode: .onlineSolo, tracks: [.system: dummyWav], turns: mixedTurns, attendeeHints: ["Alex Rivera"]
        )
        let mixedByID = Dictionary(uniqueKeysWithValues: mixedResolved.turns.map { ($0.turnID, $0.speakerCluster) })
        #expect(mixedByID["x1"] == "system:cluster:S1")
        #expect(mixedByID["x2a"] == "system:cluster:S1")
        #expect(mixedByID["x2d"] == "system:cluster:S1")
        #expect(mixedByID["x3"] == "system:cluster:S3")

        // Dominance guard: a 4-turn backchannel cluster with cosine >= 0.55 must NOT fold via legacy similarity
        // when dominant share is below 85% (e.g. two-speaker remote call), AND it remains in the similarity
        // target pool so a tiny embedded cluster matching it closely (0.95 vs 0.60) assigns to S3, not S1.
        let s3Vec = Self.basis(0, secondary: (2, 0.5)) // cosine ~0.89 with S1
        // S4 matches S3 much more strongly (~0.98) than S1 (~0.71) when positioned along S3's secondary axis.
        let s4Vec = Self.basis(2, secondary: (0, 1.0)) // dot(S4,S1)=0.707, dot(S4,S3)=(1.0+0.5)/(sqrt(2)*sqrt(1.25))=0.949
        let lowDomResult = DiarizationResult(
            segments: [
                DiarizedSegment(startSec: 0, endSec: 200, clusterLabel: "S1"),
                DiarizedSegment(startSec: 200, endSec: 400, clusterLabel: "S2"),
                DiarizedSegment(startSec: 410, endSec: 411.5, clusterLabel: "S3"),
                DiarizedSegment(startSec: 420, endSec: 421.5, clusterLabel: "S3"),
                DiarizedSegment(startSec: 430, endSec: 431.5, clusterLabel: "S3"),
                DiarizedSegment(startSec: 440, endSec: 441.5, clusterLabel: "S3"),
                DiarizedSegment(startSec: 450, endSec: 453.0, clusterLabel: "S4"),
            ],
            clusterEmbeddings: [
                "S1": (Self.basis(0), 200),
                "S2": (Self.basis(1), 200),
                "S3": (s3Vec, 6.0),
                "S4": (s4Vec, 3.0),
            ]
        )
        let lowDomResolver = HybridSpeakerResolver(
            diarizer: StaticDiarizer(result: lowDomResult), voiceprints: voiceprints, meetings: meetings
        )
        let lowDomTurns = [
            TranscriptTurn(turnID: "d1", startSec: 0, endSec: 200, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "First remote."),
            TranscriptTurn(turnID: "d2", startSec: 200, endSec: 400, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Second remote."),
            TranscriptTurn(turnID: "d3a", startSec: 410, endSec: 411.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Угу."),
            TranscriptTurn(turnID: "d3b", startSec: 420, endSec: 421.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Да."),
            TranscriptTurn(turnID: "d3c", startSec: 430, endSec: 431.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Хм."),
            TranscriptTurn(turnID: "d3d", startSec: 440, endSec: 441.5, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Okay."),
            TranscriptTurn(turnID: "d4", startSec: 450, endSec: 453.0, track: .system,
                           speaker: "Remote", speakerSource: .trackDefault, text: "Brief follow-up."),
        ]
        let lowDomResolved = try await lowDomResolver.resolve(
            mode: .onlineSolo, tracks: [.system: dummyWav], turns: lowDomTurns
        )
        let lowDomByID = Dictionary(uniqueKeysWithValues: lowDomResolved.turns.map { ($0.turnID, $0.speakerCluster) })
        #expect(lowDomByID["d3a"] == "system:cluster:S3")
        #expect(lowDomByID["d3d"] == "system:cluster:S3")
        #expect(lowDomByID["d4"] == "system:cluster:S3")
    }
}
