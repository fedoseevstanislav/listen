import Foundation
import SQLite3
import Testing
@testable import ListenCore

@Suite
struct VoiceprintStoreTests {
    private func vector(_ first: Float = 0, _ second: Float = 0, _ third: Float = 0) -> [Float] {
        [first, second, third] + Array(repeating: 0, count: VoiceprintStore.dim - 3)
    }

    @Test
    func sampleProvenanceRoundTripsThroughSQLite() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = try VoiceprintStore(paths: paths)
        let profile = try await store.createProfile(displayName: "Guest")
        let meetingID = MeetingID()
        let linkedID = try await store.enrollSample(profileID: profile.id, vector: vector(1),
                                                    sourceMeetingID: meetingID, durationSec: 3)
        let savedID = try await store.enrollSample(profileID: profile.id, vector: vector(0, 1), durationSec: 4)

        let reopened = try VoiceprintStore(paths: paths)
        let samples = try await reopened.listSamples(profileID: profile.id)
        let linked = try #require(samples.first { $0.id == linkedID })
        let saved = try #require(samples.first { $0.id == savedID })
        #expect(linked.sourceMeetingID == meetingID.description)
        #expect(saved.sourceMeetingID == nil)
    }

    @Test
    func secureWALDatabaseStoresNormalizedFloat32AndEnforcesForeignKeys() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = try VoiceprintStore(paths: paths)
        let profile = try await store.createProfile(displayName: "Speaker")
        let url = paths.privateRoot.appendingPathComponent("voiceprints.sqlite")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        await #expect(throws: VoiceprintStoreError.insufficientSpeech) {
            try await store.enrollSample(profileID: profile.id, vector: vector(1), durationSec: 1.99)
        }
        for invalid in [[1], vector(), vector(.infinity)] {
            await #expect(throws: VoiceprintStoreError.invalidVector) {
                try await store.enrollSample(profileID: profile.id, vector: invalid, durationSec: 2)
            }
        }
        await #expect(throws: VoiceprintStoreError.database(SQLITE_CONSTRAINT)) {
            try await store.enrollSample(profileID: "missing", vector: vector(1), durationSec: 2)
        }
        #expect(throws: VoiceprintStoreError.invalidThreshold) {
            try VoiceprintStore(paths: paths, matchThreshold: 0.8)
        }

        try await store.enrollSample(profileID: profile.id, vector: vector(3, 4), durationSec: 2)
        try withDatabase(url) { db in
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &statement, nil) == SQLITE_OK)
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            #expect(VoiceprintStore.text(try #require(statement), 0) == "wal")
            sqlite3_finalize(statement)

            try #require(sqlite3_prepare_v2(db, "SELECT model_id, dim, vector_f32 FROM voice_embeddings", -1,
                                            &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            #expect(VoiceprintStore.text(try #require(statement), 0) == "wespeaker-256")
            #expect(sqlite3_column_int(statement, 1) == 256)
            #expect(sqlite3_column_bytes(statement, 2) == 1024)
            let blob = try #require(sqlite3_column_blob(statement, 2))
            #expect(UInt32(littleEndian: blob.loadUnaligned(as: UInt32.self)) == Float(0.6).bitPattern)
            #expect(UInt32(littleEndian: blob.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) == Float(0.8).bitPattern)
        }
    }

    @Test
    func duplicateNamesReuseProfilesAcrossStoreConnections() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = try VoiceprintStore(paths: paths)
        let other = try VoiceprintStore(paths: paths)
        async let first = store.createProfile(displayName: " Guest ")
        async let second = other.createProfile(displayName: "gUeSt")
        let (original, same) = try await (first, second)
        #expect(original == same)
        try await store.enrollSample(profileID: original.id, vector: vector(1), durationSec: 2)
        let existing = try await other.createProfile(displayName: "GUEST")
        #expect(existing.id == original.id)
        #expect(existing.sampleCount == 1)
        #expect(try await store.listProfiles().count == 1)

        let own = try await store.selfProfile()
        #expect(try await other.selfProfile() == own)
        await #expect(throws: VoiceprintStoreError.duplicateProfile) {
            try await other.createProfile(displayName: " me ")
        }
    }

    @Test
    func renamingPreservesProfileIdentityAndThreeSamples() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: fixture.make())
        let person = try await store.selfProfile()
        let first = try await store.enrollSample(profileID: person.id, vector: vector(1), durationSec: 2)
        let second = try await store.enrollSample(profileID: person.id, vector: vector(0, 1), durationSec: 3)
        let third = try await store.enrollSample(profileID: person.id, vector: vector(0, 0, 1), durationSec: 4)

        let renamed = try await store.renameProfile(id: person.id, displayName: "  Narrator\n")
        #expect(renamed.id == person.id)
        #expect(renamed.isSelf)
        #expect(renamed.displayName == "Narrator")
        #expect(renamed.sampleCount == 3)
        #expect(try await store.listProfiles() == [renamed])
        #expect(try await store.selfProfile() == renamed)

        let samples = try await store.listSamples(profileID: person.id)
        #expect(samples.count == 3)
        #expect(Set(samples.map(\.id)) == Set([first, second, third]))
        #expect(Set(samples.map(\.durationSec)) == Set([2.0, 3.0, 4.0]))

        await #expect(throws: VoiceprintStoreError.invalidName) {
            try await store.renameProfile(id: person.id, displayName: " \n ")
        }
        let other = try await store.createProfile(displayName: "Guest")
        await #expect(throws: VoiceprintStoreError.duplicateProfile) {
            try await store.renameProfile(id: person.id, displayName: "guest")
        }
        #expect(try await store.listProfiles() == [renamed, other])
    }

    @Test
    func matchesModelCentroidAndReflectsDeletionImmediately() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: fixture.make())
        let speaker = try await store.createProfile(displayName: "Speaker")
        #expect(VoiceprintStore.defaultMatchThreshold == 0.58)
        try await store.enrollSample(profileID: speaker.id, vector: vector(1), durationSec: 2)
        let belowThreshold: Float = 0.57
        let probe = vector(belowThreshold, (1 - belowThreshold * belowThreshold).squareRoot())
        #expect(try await store.match(vector: probe, durationSec: 3) == nil)
        #expect(try await store.match(vector: probe, durationSec: 3, attendeeHints: [speaker.displayName]) == nil)
        #expect(try await store.match(vector: probe, durationSec: 3, threshold: 0.56) != nil)
        let second = try await store.enrollSample(profileID: speaker.id, vector: vector(0, 1), durationSec: 3)
        try await store.enrollSample(profileID: speaker.id, vector: vector(0, 0, 1), modelID: "other-model", durationSec: 3)
        let match = try #require(try await store.match(vector: probe, durationSec: 3))
        #expect(match.profile.id == speaker.id)
        let expectedCentroid = Double(probe[0] + probe[1]) / sqrt(2)
        let expectedMax = Double(max(probe[0], probe[1]))
        let expectedHybrid = 0.5 * expectedCentroid + 0.5 * expectedMax
        #expect(abs(match.score - expectedHybrid) < 0.000_001)
        #expect(match.score > Double(probe[1]))
        #expect(match.profile.sampleCount == 3)
        #expect(try await store.match(vector: probe, durationSec: 1) == nil)

        try await store.deleteSample(id: second)
        #expect(try await store.match(vector: probe, durationSec: 3) == nil)
        #expect(try await store.listSamples(profileID: speaker.id).count == 2)
        try await store.deleteProfile(id: speaker.id)
        #expect(try await store.listSamples(profileID: speaker.id).isEmpty)
        #expect(try await store.listProfiles().isEmpty)
    }

    @Test(arguments: [Float(0.57), 0.59])
    func closeRunnerUpRequiresAnExclusiveHintForTheTopProfile(runnerUpScore: Float) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: fixture.make())
        let top = try await store.createProfile(displayName: "First Speaker")
        let runnerUp = try await store.createProfile(displayName: "Second Speaker")
        for (profile, score) in [(top, runnerUpScore + 0.03), (runnerUp, runnerUpScore)] {
            let embedding = vector(score, (1 - score * score).squareRoot())
            try await store.enrollSample(profileID: profile.id, vector: embedding, durationSec: 2)
        }

        let probe = vector(1)
        #expect(try await store.match(vector: probe, durationSec: 4) == nil)
        #expect(try await store.match(vector: probe, durationSec: 4, attendeeHints: [runnerUp.displayName]) == nil)
        #expect(try await store.match(vector: probe, durationSec: 4,
                                      attendeeHints: [top.displayName, runnerUp.displayName]) == nil)
        let hinted = try #require(try await store.match(vector: probe, durationSec: 4,
                                                          attendeeHints: [" first speaker "]))
        #expect(hinted.profile.id == top.id)
        #expect(abs(hinted.score - Double(runnerUpScore + 0.03)) < 0.000_001)
        #expect(try await store.match(vector: probe, durationSec: 4, margin: 0.02)?.profile.id == top.id)

        // Third profile also within ambiguity margin and hinted must block an exclusive-hint match.
        let third = try await store.createProfile(displayName: "Third Speaker")
        let thirdScore = runnerUpScore - 0.01
        let thirdEmbedding = vector(thirdScore, (1 - thirdScore * thirdScore).squareRoot())
        try await store.enrollSample(profileID: third.id, vector: thirdEmbedding, durationSec: 2)
        #expect(try await store.match(vector: probe, durationSec: 4,
                                      attendeeHints: [top.displayName, third.displayName]) == nil)
        #expect(try await store.match(vector: probe, durationSec: 4,
                                      attendeeHints: [top.displayName])?.profile.id == top.id)
    }

    @Test
    func attendeeNamesBreakEqualScoresAndRedirectedDatabasesAreRefused() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        try FileManager.default.createDirectory(at: paths.privateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.exportRoot, withIntermediateDirectories: true)
        let exported = paths.exportRoot.appendingPathComponent("redirected.sqlite")
        let db = paths.privateRoot.appendingPathComponent("voiceprints.sqlite")
        try Data().write(to: exported)
        try FileManager.default.createSymbolicLink(at: db, withDestinationURL: exported)
        #expect(throws: StoragePathError.self) { try VoiceprintStore(paths: paths) }
        try FileManager.default.removeItem(at: db)

        let store = try VoiceprintStore(paths: paths)
        let first = try await store.createProfile(displayName: "First")
        let invited = try await store.createProfile(displayName: "Invited")
        for profile in [first, invited] {
            try await store.enrollSample(profileID: profile.id, vector: vector(1), durationSec: 2)
        }
        #expect(try await store.match(vector: vector(1), durationSec: 2) == nil)
        let match = try await store.match(vector: vector(1), durationSec: 2, attendeeHints: [" invited "])
        #expect(match?.profile.id == invited.id)
    }

    @Test
    func sweepsOnlyExpiredAudioAndAppliesRetentionToOriginalCreationDate() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = try VoiceprintStore(paths: paths)
        let sweeper = AudioArchiveSweeper(paths: paths, store: store)
        let expired = MeetingID()
        let retained = MeetingID()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let now = old.addingTimeInterval(7 * 86_400)
        let expiredDir = paths.audioDirectory(id: expired)
        let retainedDir = paths.audioDirectory(id: retained)
        let export = paths.meetingDirectory(id: expired, privacyMode: false)
        let screenshots = export.appendingPathComponent("screenshots")
        for dir in [expiredDir, retainedDir, screenshots] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let notes = export.appendingPathComponent("meeting.md")
        let image = screenshots.appendingPathComponent("shot_0001.png")
        try Data([1]).write(to: notes)
        try Data([2]).write(to: image)
        try FileManager.default.createSymbolicLink(at: expiredDir.appendingPathComponent("redirect"),
                                                   withDestinationURL: export)

        try await sweeper.registerArchive(meetingID: expired, dirPath: expiredDir, bytes: 4, retention: .month, now: old)
        try await sweeper.registerArchive(meetingID: retained, dirPath: retainedDir, bytes: 4, retention: .month, now: now)
        try await sweeper.updateRetention(.week, now: now)
        try await sweeper.registerArchive(meetingID: retained, dirPath: retainedDir, bytes: 4, retention: .forever, now: old)
        await #expect(throws: StoragePathError.redirectedDirectory) {
            try await sweeper.registerArchive(meetingID: expired, dirPath: export, bytes: 4, retention: .week, now: old)
        }
        let unsafeID = MeetingID()
        try await store.recordArchive(id: unsafeID, path: export, bytes: 4, createdAt: old, expiresAt: now, replace: true)
        await #expect(throws: StoragePathError.redirectedDirectory) {
            try await sweeper.sweepExpired(now: now)
        }
        #expect(!FileManager.default.fileExists(atPath: expiredDir.path))
        #expect(FileManager.default.fileExists(atPath: retainedDir.path))
        #expect(try Data(contentsOf: notes) == Data([1]))
        #expect(try Data(contentsOf: image) == Data([2]))
        try withDatabase(paths.privateRoot.appendingPathComponent("voiceprints.sqlite")) { db in
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(db, "SELECT count(*), count(expires_at) FROM audio_archives",
                                           -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            #expect(sqlite3_column_int(statement, 0) == 2)
            #expect(sqlite3_column_int(statement, 1) == 1)
        }
    }

    @Test
    func oneSweepRemovesAllFilesAcrossMultipleDirectoryPages() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = try VoiceprintStore(paths: paths)
        let sweeper = AudioArchiveSweeper(paths: paths, store: store)
        let id = MeetingID()
        let archive = paths.audioDirectory(id: id)
        let nested = archive.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for directory in [archive, nested] {
            for number in 0..<300 {
                let name = "\(number)-" + String(repeating: "sample", count: 20)
                try Data().write(to: directory.appendingPathComponent(name))
            }
        }
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        try await sweeper.registerArchive(meetingID: id, dirPath: archive, bytes: 0, retention: .week, now: createdAt)
        try await sweeper.sweepExpired(now: createdAt.addingTimeInterval(7 * 86_400))
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    @Test
    func mergeProfileMovesSamplesDeletesSourceAndUpdatesMatch() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: try fixture.make())
        let source = try await store.createProfile(displayName: "Duplicate Guest")
        let target = try await store.createProfile(displayName: "Canonical Guest")

        var v1 = Array(repeating: Float(0), count: VoiceprintStore.dim)
        v1[0] = 1
        var v2 = Array(repeating: Float(0), count: VoiceprintStore.dim)
        v2[1] = 1
        try await store.enrollSample(profileID: source.id, vector: v1, durationSec: 12)
        try await store.enrollSample(profileID: target.id, vector: v2, durationSec: 18)

        let merged = try await store.mergeProfile(from: source.id, into: target.id)
        #expect(merged.id == target.id)
        #expect(merged.displayName == "Canonical Guest")
        #expect(merged.sampleCount == 2)

        let profiles = try await store.listProfiles()
        #expect(profiles.map(\.id) == [target.id])
        let samples = try await store.listSamples(profileID: target.id)
        #expect(samples.count == 2)

        var probe = Array(repeating: Float(0), count: VoiceprintStore.dim)
        probe[0] = 0.7
        probe[1] = 0.7
        let matched = try await store.match(vector: probe, durationSec: 5)
        #expect(matched?.profile.id == target.id)
    }

    @Test
    func mergeProfileGuardsSelfSameAndMissingAndAllowsMergingIntoSelf() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = try VoiceprintStore(paths: try fixture.make())
        let me = try await store.selfProfile()
        let extra = try await store.createProfile(displayName: "Alias Me")
        var vec = Array(repeating: Float(0), count: VoiceprintStore.dim)
        vec[2] = 1
        try await store.enrollSample(profileID: extra.id, vector: vec, durationSec: 8)

        await #expect(throws: VoiceprintStoreError.invalidMerge) {
            try await store.mergeProfile(from: extra.id, into: extra.id)
        }
        await #expect(throws: VoiceprintStoreError.invalidMerge) {
            try await store.mergeProfile(from: me.id, into: extra.id)
        }
        await #expect(throws: VoiceprintStoreError.profileNotFound) {
            try await store.mergeProfile(from: "missing", into: me.id)
        }

        let mergedMe = try await store.mergeProfile(from: extra.id, into: me.id)
        #expect(mergedMe.isSelf)
        #expect(mergedMe.sampleCount == 1)
        #expect(try await store.listProfiles().map(\.id) == [me.id])
    }

    private func withDatabase(_ url: URL, _ check: (OpaquePointer) throws -> Void) throws {
        var pointer: OpaquePointer?
        defer { if let pointer { sqlite3_close(pointer) } }
        try #require(sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        try check(try #require(pointer))
    }
}
