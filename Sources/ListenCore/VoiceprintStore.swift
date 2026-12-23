import Darwin
import Foundation
import SQLite3

public enum VoiceprintStoreError: Error, Equatable, Sendable {
    case invalidVector
    case insufficientSpeech
    case invalidThreshold
    case invalidName
    case duplicateProfile
    case profileNotFound
    case invalidMerge
    case database(Int32)
}

public struct SpeakerProfile: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let isSelf: Bool
    public let sampleCount: Int
}

public struct VoiceEmbeddingSample: Identifiable, Equatable, Sendable {
    public let id: String
    public let durationSec: Double
    public let createdAt: Date
    public let sourceMeetingID: String?

    public init(id: String, durationSec: Double, createdAt: Date, sourceMeetingID: String? = nil) {
        self.id = id
        self.durationSec = durationSec
        self.createdAt = createdAt
        self.sourceMeetingID = sourceMeetingID
    }
}

public struct VoiceprintCandidateScore: Equatable, Sendable {
    public let profile: SpeakerProfile
    public let score: Double
    public let centroidScore: Double
    public let maxSampleScore: Double
    public let sampleCount: Int
    public let hinted: Bool
}

public enum VoiceprintMatchOutcome: String, Equatable, Sendable {
    case matched
    case tooShort = "too_short"
    case invalidVector = "invalid_vector"
    case noProfiles = "no_profiles"
    case belowThreshold = "below_threshold"
    case ambiguousMargin = "ambiguous_margin"
}

public struct VoiceprintMatchDiagnostics: Equatable, Sendable {
    public let modelID: String
    public let threshold: Double
    public let requiredMargin: Double
    public let outcome: VoiceprintMatchOutcome
    public let winner: SpeakerProfile?
    public let winnerScore: Double?
    public let margin: Double?
    public let topCandidates: [VoiceprintCandidateScore]
}

public enum VoiceprintEnrollmentOutcome: Equatable, Sendable {
    case enrolled(sampleID: String)
    case skippedDuplicate
    case skippedNoEmbedding
    case rejectedContaminated(conflictingProfile: String, score: Double)

    public var logLabel: String {
        switch self {
        case .enrolled: return "enrolled"
        case .skippedDuplicate: return "skipped_duplicate"
        case .skippedNoEmbedding: return "skipped_no_embedding"
        case .rejectedContaminated(let name, let score):
            return String(format: "rejected_contaminated(%@:%.3f)", name, score)
        }
    }
}

public struct PrunedVoiceSample: Equatable, Sendable {
    public let profileID: String
    public let profileName: String
    public let sampleID: String
    public let sourceMeetingID: String?
    public let ownMaxScore: Double
    public let conflictingProfileName: String
    public let conflictingScore: Double
}

public actor VoiceprintStore {
    public static let modelID = "wespeaker-256"
    public static let dim = 256
    public static let minSpeechDuration = 2.0
    public static let defaultMatchThreshold = 0.58
    public static let defaultMatchMargin: Float = 0.07
    public static let thresholdRange = 0.35...0.75
    public static let maxDiverseSamplesPerProfile = 6
    public static let duplicateSampleSimilarityThreshold = 0.88
    public static let contaminationSimilarityThreshold = 0.58

    private let matchThreshold: Double
    private let db: Database

    public init(paths: StoragePaths, matchThreshold: Double = VoiceprintStore.defaultMatchThreshold) throws {
        guard Self.thresholdRange.contains(matchThreshold) else { throw VoiceprintStoreError.invalidThreshold }
        self.matchThreshold = matchThreshold
        let root = try paths.validatedDirectory(paths.privateRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = try paths.validatedDirectory(root.appendingPathComponent("voiceprints.sqlite"))
        try Self.secureFile(url)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            if try DurableFile.existsWithoutFollowingSymlink(sidecar) { try Self.secureFile(sidecar) }
        }
        let db = try Database(url)
        guard try db.query("PRAGMA journal_mode = WAL", row: { Self.text($0, 0) }).first == "wal" else {
            throw VoiceprintStoreError.database(SQLITE_CANTOPEN)
        }
        try db.execute("PRAGMA foreign_keys = ON")
        try db.execute("""
            CREATE TABLE IF NOT EXISTS speaker_profiles(
                id TEXT PRIMARY KEY, display_name TEXT NOT NULL, is_self INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL, updated_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS voice_embeddings(
                id TEXT PRIMARY KEY, profile_id TEXT NOT NULL REFERENCES speaker_profiles(id) ON DELETE CASCADE,
                model_id TEXT NOT NULL, dim INTEGER NOT NULL, vector_f32 BLOB NOT NULL,
                source_meeting_id TEXT, duration_sec REAL NOT NULL, created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS audio_archives(
                meeting_id TEXT PRIMARY KEY, dir_path TEXT NOT NULL, bytes INTEGER NOT NULL,
                created_at TEXT NOT NULL, expires_at TEXT
            );
            """)
        self.db = db
    }

    private static func secureFile(_ url: URL) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw DurableFile.error() }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw DurableFile.error() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw POSIXError(.EINVAL) }
        guard fchmod(descriptor, 0o600) == 0 else { throw DurableFile.error() }
    }

    @discardableResult
    public func createProfile(displayName: String, isSelf: Bool = false) throws -> SpeakerProfile {
        let name = try Self.validatedName(displayName)
        return try db.transaction {
            let profiles = try listProfiles()
            let matched: SpeakerProfile?
            if isSelf, let own = profiles.first(where: \.isSelf) {
                matched = own
            } else {
                let key = Self.nameKey(name)
                matched = profiles.first { Self.nameKey($0.displayName) == key }
            }
            if let matched {
                guard isSelf == matched.isSelf else { throw VoiceprintStoreError.duplicateProfile }
                return matched
            }
            let id = UUID().uuidString.lowercased()
            let timestamp = Self.timestamp(Date())
            try db.change("INSERT INTO speaker_profiles VALUES (?, ?, ?, ?, ?)",
                          [.text(id), .text(name), .integer(isSelf ? 1 : 0), .text(timestamp), .text(timestamp)])
            return SpeakerProfile(id: id, displayName: name, isSelf: isSelf, sampleCount: 0)
        }
    }

    public func selfProfile() throws -> SpeakerProfile {
        try createProfile(displayName: "Me", isSelf: true)
    }

    @discardableResult
    public func renameProfile(id: String, displayName: String) throws -> SpeakerProfile {
        let name = try Self.validatedName(displayName)
        let key = Self.nameKey(name)
        return try db.transaction {
            let profiles = try listProfiles()
            guard let profile = profiles.first(where: { $0.id == id }) else {
                throw VoiceprintStoreError.profileNotFound
            }
            guard !profiles.contains(where: { $0.id != id && Self.nameKey($0.displayName) == key }) else {
                throw VoiceprintStoreError.duplicateProfile
            }
            try db.change("UPDATE speaker_profiles SET display_name = ?, updated_at = ? WHERE id = ?",
                          [.text(name), .text(Self.timestamp(Date())), .text(id)])
            return SpeakerProfile(id: id, displayName: name, isSelf: profile.isSelf, sampleCount: profile.sampleCount)
        }
    }

    public func listProfiles() throws -> [SpeakerProfile] {
        try db.query("""
            SELECT p.id, p.display_name, p.is_self, COUNT(e.id)
            FROM speaker_profiles p LEFT JOIN voice_embeddings e ON e.profile_id = p.id
            GROUP BY p.id ORDER BY p.is_self DESC, p.display_name COLLATE NOCASE, p.id
            """, row: Self.profile)
    }

    public func listSamples(profileID: String) throws -> [VoiceEmbeddingSample] {
        try db.query("""
            SELECT id, duration_sec, created_at, source_meeting_id FROM voice_embeddings
            WHERE profile_id = ? ORDER BY created_at DESC, id
            """, [.text(profileID)]) { row in
            let sourceMeetingID = sqlite3_column_text(row, 3).map { String(cString: $0) }
            return VoiceEmbeddingSample(id: Self.text(row, 0), durationSec: sqlite3_column_double(row, 1),
                                        createdAt: try Self.date(Self.text(row, 2)), sourceMeetingID: sourceMeetingID)
        }
    }

    /// Enrolls a sample with automatic cross-profile contamination rejection, near-duplicate skipping,
    /// and a diverse per-profile cap (`maxDiverseSamplesPerProfile`).
    @discardableResult
    public func enrollCleanSample(
        profileID: String,
        vector: [Float],
        modelID: String = VoiceprintStore.modelID,
        sourceMeetingID: MeetingID? = nil,
        durationSec: Double,
        id: String = UUID().uuidString.lowercased()
    ) throws -> VoiceprintEnrollmentOutcome {
        guard durationSec.isFinite, durationSec >= Self.minSpeechDuration else {
            throw VoiceprintStoreError.insufficientSpeech
        }
        guard let unit = Self.normalized(vector) else { throw VoiceprintStoreError.invalidVector }

        return try db.transaction {
            let rows = try loadModelSamples(modelID: modelID)
            let hadPriorOtherProfileSample = rows.contains { $0.sampleID == id && $0.profile.id != profileID }
            let ownSamples = rows.filter { $0.profile.id == profileID && $0.sampleID != id }
            let otherGroups = Dictionary(grouping: rows.filter {
                $0.profile.id != profileID && $0.sampleID != id
            }) { $0.profile.id }

            let ownMax = ownSamples.map { Self.cosine(unit, $0.vector) }.max()
            var bestOther: (name: String, score: Double)?
            for otherID in otherGroups.keys.sorted() {
                guard let group = otherGroups[otherID], let profile = group.first?.profile else { continue }
                let vectors = group.map(\.vector)
                guard let score = Self.hybridScore(probe: unit, cluster: vectors)?.score else { continue }
                if bestOther == nil || score > bestOther!.score {
                    bestOther = (profile.displayName, score)
                }
            }

            if let other = bestOther {
                let isContaminated: Bool
                if let ownMax, other.score > ownMax {
                    isContaminated = true
                } else if other.score >= Self.contaminationSimilarityThreshold,
                          ownMax == nil || other.score >= (ownMax! - 0.03) {
                    isContaminated = true
                } else {
                    isContaminated = false
                }
                if isContaminated {
                    if hadPriorOtherProfileSample {
                        try db.change("DELETE FROM voice_embeddings WHERE id = ?", [.text(id)])
                    }
                    return .rejectedContaminated(conflictingProfile: other.name, score: other.score)
                }
            }

            if let ownMax, ownMax >= Self.duplicateSampleSimilarityThreshold {
                if hadPriorOtherProfileSample {
                    try db.change("DELETE FROM voice_embeddings WHERE id = ?", [.text(id)])
                }
                return .skippedDuplicate
            }

            var remainingOwn = ownSamples
            while remainingOwn.count >= Self.maxDiverseSamplesPerProfile {
                guard let evictID = Self.mostRedundantSampleID(in: remainingOwn) else { break }
                try db.change("DELETE FROM voice_embeddings WHERE id = ?", [.text(evictID)])
                remainingOwn.removeAll { $0.sampleID == evictID }
            }

            let enrolledID = try insertNormalizedSample(
                id: id, profileID: profileID, unit: unit, modelID: modelID,
                sourceMeetingID: sourceMeetingID, durationSec: durationSec
            )
            return .enrolled(sampleID: enrolledID)
        }
    }

    /// Scans all multi-sample profiles for `modelID` and deletes samples that are strictly closer to
    /// another profile than to any other sample of their own profile.
    @discardableResult
    public func pruneContaminatedSamples(modelID: String = VoiceprintStore.modelID) throws -> [PrunedVoiceSample] {
        try db.transaction {
            var rows = try loadModelSamples(modelID: modelID)
            var pruned: [PrunedVoiceSample] = []

            while true {
                let byProfile = Dictionary(grouping: rows) { $0.profile.id }
                var worstCandidate: (sample: StoredSample, ownMax: Double, otherName: String, otherScore: Double)?

                for pid in byProfile.keys.sorted() {
                    guard let own = byProfile[pid], own.count >= 2 else { continue }
                    for sample in own {
                        let ownOthers = own.filter { $0.sampleID != sample.sampleID }
                        guard let ownMax = ownOthers.map({ Self.cosine(sample.vector, $0.vector) }).max() else {
                            continue
                        }
                        var topOther: (name: String, score: Double)?
                        for otherPID in byProfile.keys.sorted() where otherPID != pid {
                            guard let otherGroup = byProfile[otherPID],
                                  let otherProfile = otherGroup.first?.profile else { continue }
                            let vectors = otherGroup.map(\.vector)
                            guard let score = Self.hybridScore(probe: sample.vector, cluster: vectors)?.score else {
                                continue
                            }
                            if topOther == nil || score > topOther!.score {
                                topOther = (otherProfile.displayName, score)
                            }
                        }
                        guard let other = topOther, other.score > ownMax else { continue }
                        let excess = other.score - ownMax
                        if let current = worstCandidate {
                            if excess > (current.otherScore - current.ownMax) {
                                worstCandidate = (sample, ownMax, other.name, other.score)
                            }
                        } else {
                            worstCandidate = (sample, ownMax, other.name, other.score)
                        }
                    }
                }

                guard let victim = worstCandidate else { break }
                try db.change("DELETE FROM voice_embeddings WHERE id = ?", [.text(victim.sample.sampleID)])
                pruned.append(PrunedVoiceSample(
                    profileID: victim.sample.profile.id,
                    profileName: victim.sample.profile.displayName,
                    sampleID: victim.sample.sampleID,
                    sourceMeetingID: victim.sample.sourceMeetingID,
                    ownMaxScore: victim.ownMax,
                    conflictingProfileName: victim.otherName,
                    conflictingScore: victim.otherScore
                ))
                rows.removeAll { $0.sampleID == victim.sample.sampleID }
            }
            return pruned
        }
    }

    @discardableResult
    public func enrollSample(profileID: String, vector: [Float], modelID: String = VoiceprintStore.modelID,
                             sourceMeetingID: MeetingID? = nil, durationSec: Double,
                             id: String = UUID().uuidString.lowercased()) throws -> String {
        guard durationSec.isFinite, durationSec >= Self.minSpeechDuration else {
            throw VoiceprintStoreError.insufficientSpeech
        }
        guard let unit = Self.normalized(vector) else { throw VoiceprintStoreError.invalidVector }
        return try insertNormalizedSample(
            id: id, profileID: profileID, unit: unit, modelID: modelID,
            sourceMeetingID: sourceMeetingID, durationSec: durationSec
        )
    }

    private func insertNormalizedSample(
        id: String,
        profileID: String,
        unit: [Float],
        modelID: String,
        sourceMeetingID: MeetingID?,
        durationSec: Double
    ) throws -> String {
        var blob = Data()
        blob.reserveCapacity(unit.count * 4)
        for component in unit {
            var bits = component.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { blob.append(contentsOf: $0) }
        }
        try db.change("""
            INSERT INTO voice_embeddings VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET profile_id = excluded.profile_id, model_id = excluded.model_id,
                dim = excluded.dim, vector_f32 = excluded.vector_f32, source_meeting_id = excluded.source_meeting_id,
                duration_sec = excluded.duration_sec
            """, [.text(id), .text(profileID), .text(modelID), .integer(Int64(Self.dim)), .blob(blob),
                  sourceMeetingID.map { .text($0.description) } ?? .null, .real(durationSec),
                  .text(Self.timestamp(Date()))])
        return id
    }

    public func deleteSample(id: String) throws {
        try db.change("DELETE FROM voice_embeddings WHERE id = ?", [.text(id)])
    }

    public func deleteProfile(id: String) throws {
        try db.change("DELETE FROM speaker_profiles WHERE id = ?", [.text(id)])
    }

    @discardableResult
    public func mergeProfile(from sourceID: String, into targetID: String) throws -> SpeakerProfile {
        guard sourceID != targetID else { throw VoiceprintStoreError.invalidMerge }
        return try db.transaction {
            let profiles = try listProfiles()
            guard let source = profiles.first(where: { $0.id == sourceID }),
                  let target = profiles.first(where: { $0.id == targetID }) else {
                throw VoiceprintStoreError.profileNotFound
            }
            guard !source.isSelf else { throw VoiceprintStoreError.invalidMerge }
            try db.change("UPDATE voice_embeddings SET profile_id = ? WHERE profile_id = ?",
                          [.text(targetID), .text(sourceID)])
            try db.change("UPDATE speaker_profiles SET updated_at = ? WHERE id = ?",
                          [.text(Self.timestamp(Date())), .text(targetID)])
            try db.change("DELETE FROM speaker_profiles WHERE id = ?", [.text(sourceID)])
            return SpeakerProfile(id: target.id, displayName: target.displayName, isSelf: target.isSelf,
                                  sampleCount: target.sampleCount + source.sampleCount)
        }
    }

    public func match(vector: [Float], durationSec: Double, modelID: String = VoiceprintStore.modelID,
                      attendeeHints: [String] = [], threshold: Double? = nil,
                      margin: Float = VoiceprintStore.defaultMatchMargin) throws
        -> (profile: SpeakerProfile, score: Double)? {
        let diag = try matchWithDiagnostics(
            vector: vector, durationSec: durationSec, modelID: modelID,
            attendeeHints: attendeeHints, threshold: threshold, margin: margin
        )
        guard let winner = diag.winner, let score = diag.winnerScore else { return nil }
        return (winner, score)
    }

    public func matchWithDiagnostics(
        vector: [Float],
        durationSec: Double,
        modelID: String = VoiceprintStore.modelID,
        attendeeHints: [String] = [],
        threshold: Double? = nil,
        margin: Float = VoiceprintStore.defaultMatchMargin
    ) throws -> VoiceprintMatchDiagnostics {
        let threshold = threshold ?? matchThreshold
        guard Self.thresholdRange.contains(threshold) else { throw VoiceprintStoreError.invalidThreshold }
        guard durationSec.isFinite, durationSec >= Self.minSpeechDuration else {
            return VoiceprintMatchDiagnostics(
                modelID: modelID, threshold: threshold, requiredMargin: Double(margin),
                outcome: .tooShort, winner: nil, winnerScore: nil, margin: nil, topCandidates: []
            )
        }
        guard let probe = Self.normalized(vector) else {
            return VoiceprintMatchDiagnostics(
                modelID: modelID, threshold: threshold, requiredMargin: Double(margin),
                outcome: .invalidVector, winner: nil, winnerScore: nil, margin: nil, topCandidates: []
            )
        }

        // Derive profile scores from the current database snapshot so deletes and enrollments take effect immediately.
        let samples = try loadModelSamples(modelID: modelID)
        let hints = Set(attendeeHints.map(Self.nameKey))
        var scored: [VoiceprintCandidateScore] = []
        let clusters = Dictionary(grouping: samples) { $0.profile.id }
        for id in clusters.keys.sorted() {
            guard let cluster = clusters[id], let profile = cluster.first?.profile else { continue }
            let vectors = cluster.map(\.vector)
            guard let hybrid = Self.hybridScore(probe: probe, cluster: vectors) else { continue }
            scored.append(VoiceprintCandidateScore(
                profile: profile,
                score: hybrid.score,
                centroidScore: hybrid.centroidScore,
                maxSampleScore: hybrid.maxSampleScore,
                sampleCount: vectors.count,
                hinted: hints.contains(Self.nameKey(profile.displayName))
            ))
        }
        let ranked = scored.sorted {
            if $0.score == $1.score { return $0.hinted && !$1.hinted }
            return $0.score > $1.score
        }
        guard let best = ranked.first else {
            return VoiceprintMatchDiagnostics(
                modelID: modelID, threshold: threshold, requiredMargin: Double(margin),
                outcome: .noProfiles, winner: nil, winnerScore: nil, margin: nil, topCandidates: []
            )
        }
        let runnerUpMargin = ranked.count > 1 ? best.score - ranked[1].score : nil
        guard best.score >= threshold else {
            return VoiceprintMatchDiagnostics(
                modelID: modelID, threshold: threshold, requiredMargin: Double(margin),
                outcome: .belowThreshold, winner: nil, winnerScore: nil,
                margin: runnerUpMargin, topCandidates: Array(ranked.prefix(3))
            )
        }
        // Any close runner-up (even below threshold) makes the match ambiguous unless attendee hints uniquely pick best.
        let closeRunnersUp = ranked.dropFirst().prefix { best.score - $0.score < Double(margin) }
        if !closeRunnersUp.isEmpty, !(best.hinted && closeRunnersUp.allSatisfy { !$0.hinted }) {
            return VoiceprintMatchDiagnostics(
                modelID: modelID, threshold: threshold, requiredMargin: Double(margin),
                outcome: .ambiguousMargin, winner: nil, winnerScore: nil,
                margin: runnerUpMargin, topCandidates: Array(ranked.prefix(3))
            )
        }
        return VoiceprintMatchDiagnostics(
            modelID: modelID, threshold: threshold, requiredMargin: Double(margin),
            outcome: .matched, winner: best.profile, winnerScore: best.score,
            margin: runnerUpMargin, topCandidates: Array(ranked.prefix(3))
        )
    }

    private struct StoredSample {
        let sampleID: String
        let profile: SpeakerProfile
        let vector: [Float]
        let sourceMeetingID: String?
    }

    private func loadModelSamples(modelID: String) throws -> [StoredSample] {
        try db.query("""
            SELECT p.id, p.display_name, p.is_self,
                   (SELECT COUNT(*) FROM voice_embeddings WHERE profile_id = p.id),
                   e.id, e.vector_f32, e.source_meeting_id
            FROM voice_embeddings e JOIN speaker_profiles p ON e.profile_id = p.id
            WHERE e.model_id = ? AND e.dim = ? ORDER BY p.id, e.created_at, e.id
            """, [.text(modelID), .integer(Int64(Self.dim))]) { row in
            let sourceMeetingID = sqlite3_column_text(row, 6).map { String(cString: $0) }
            return StoredSample(
                sampleID: Self.text(row, 4),
                profile: Self.profile(row),
                vector: try Self.vector(row, 5),
                sourceMeetingID: sourceMeetingID
            )
        }
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        min(1.0, zip(a, b).reduce(0.0) { $0 + Double($1.0) * Double($1.1) })
    }

    /// Hybrid multi-sample score (`0.5 * centroid + 0.5 * maxSample`) handles multiple microphones/codecs
    /// per speaker while remaining anchored by the profile centroid. For single-sample profiles, equals cosine.
    private static func hybridScore(
        probe: [Float],
        cluster: [[Float]]
    ) -> (score: Double, centroidScore: Double, maxSampleScore: Double)? {
        guard !cluster.isEmpty else { return nil }
        var sum = [Float](repeating: 0, count: Self.dim)
        var maxSample = -Double.infinity
        for sample in cluster {
            for index in sum.indices { sum[index] += sample[index] }
            let sim = Self.cosine(probe, sample)
            if sim > maxSample { maxSample = sim }
        }
        guard let centroid = Self.normalized(sum) else { return nil }
        let centroidScore = Self.cosine(probe, centroid)
        let combined = min(1.0, 0.5 * centroidScore + 0.5 * maxSample)
        return (combined, centroidScore, maxSample)
    }

    private static func mostRedundantSampleID(in samples: [StoredSample]) -> String? {
        guard samples.count >= 2 else { return nil }
        var bestID: String?
        var highestSiblingSim = -Double.infinity
        for i in samples.indices {
            var maxOther = -Double.infinity
            for j in samples.indices where j != i {
                let sim = Self.cosine(samples[i].vector, samples[j].vector)
                if sim > maxOther { maxOther = sim }
            }
            if maxOther > highestSiblingSim {
                highestSiblingSim = maxOther
                bestID = samples[i].sampleID
            }
        }
        return bestID
    }

    private static func validatedName(_ displayName: String) throws -> String {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.utf8.contains(0) else { throw VoiceprintStoreError.invalidName }
        return name
    }

    public static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func normalized(_ vector: [Float]) -> [Float]? {
        guard vector.count == dim else { return nil }
        let norm = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard norm.isFinite, norm > 0 else { return nil }
        return vector.map { Float(Double($0) / norm) }
    }

    private static func vector(_ row: OpaquePointer, _ index: Int32) throws -> [Float] {
        guard sqlite3_column_bytes(row, index) == Int32(dim * 4), let blob = sqlite3_column_blob(row, index) else {
            throw VoiceprintStoreError.invalidVector
        }
        return (0..<dim).map {
            Float(bitPattern: UInt32(littleEndian: blob.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
        }
    }

    private static func profile(_ row: OpaquePointer) -> SpeakerProfile {
        SpeakerProfile(id: text(row, 0), displayName: text(row, 1),
                       isSelf: sqlite3_column_int(row, 2) != 0, sampleCount: Int(sqlite3_column_int64(row, 3)))
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func date(_ timestamp: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: timestamp) else { throw VoiceprintStoreError.database(SQLITE_CORRUPT) }
        return date
    }

    static func text(_ row: OpaquePointer, _ index: Int32) -> String {
        sqlite3_column_text(row, index).map { String(cString: $0) } ?? ""
    }

    // Archive operations run on this same actor so registration, retention and sweeping cannot interleave.
    func recordArchive(id: MeetingID, path: URL, bytes: Int64, createdAt: Date, expiresAt: Date?,
                       replace: Bool) throws {
        let conflict = replace ? """
            DO UPDATE SET dir_path = excluded.dir_path, bytes = excluded.bytes,
                          created_at = excluded.created_at, expires_at = excluded.expires_at
            """ : "DO NOTHING"
        try db.change("INSERT INTO audio_archives VALUES (?, ?, ?, ?, ?) ON CONFLICT(meeting_id) \(conflict)",
                      [.text(id.description), .text(path.path), .integer(bytes), .text(Self.timestamp(createdAt)),
                       expiresAt.map { .text(Self.timestamp($0)) } ?? .null])
    }

    public func removeArchiveRecord(for id: MeetingID) throws {
        try db.change("DELETE FROM audio_archives WHERE meeting_id = ?", [.text(id.description)])
    }

    func updateArchiveRetention(_ retention: AudioTTL) throws {
        try db.transaction {
            let archives = try db.query("SELECT meeting_id, created_at FROM audio_archives") {
                (Self.text($0, 0), try Self.date(Self.text($0, 1)))
            }
            for (id, createdAt) in archives {
                let expiry = retention.expiration(for: createdAt).map { Value.text(Self.timestamp($0)) } ?? .null
                try db.change("UPDATE audio_archives SET expires_at = ? WHERE meeting_id = ?", [expiry, .text(id)])
            }
        }
    }

    func sweepArchives(now: Date, remove: @Sendable (MeetingID, URL) throws -> Bool) throws {
        let expired = try db.query("SELECT meeting_id, dir_path FROM audio_archives WHERE expires_at <= ?",
                                   [.text(Self.timestamp(now))]) { (Self.text($0, 0), Self.text($0, 1)) }
        var firstError: (any Error)?
        for (id, path) in expired {
            do {
                try db.transaction {
                    // Lock writers while checking expiry again and removing the directory.
                    let current = try db.query("""
                        SELECT dir_path FROM audio_archives WHERE meeting_id = ? AND expires_at <= ?
                        """, [.text(id), .text(Self.timestamp(now))]) { Self.text($0, 0) }.first
                    guard current == path else { return }
                    guard let meetingID = MeetingID(rawValue: id), path.hasPrefix("/") else {
                        throw StoragePathError.redirectedDirectory
                    }
                    guard try remove(meetingID, URL(fileURLWithPath: path, isDirectory: true)) else { return }
                    try db.change("DELETE FROM audio_archives WHERE meeting_id = ?", [.text(id)])
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private enum Value {
        case text(String), blob(Data), integer(Int64), real(Double), null
    }

    private final class Database {
        let handle: OpaquePointer
        private static var transient: sqlite3_destructor_type {
            unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        }

        init(_ url: URL) throws {
            var pointer: OpaquePointer?
            let code = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
            guard code == SQLITE_OK, let pointer else {
                if let pointer { sqlite3_close(pointer) }
                throw VoiceprintStoreError.database(code)
            }
            handle = pointer
            sqlite3_busy_timeout(handle, 2_000)
        }

        deinit { sqlite3_close(handle) }

        func execute(_ sql: String) throws {
            try check(sqlite3_exec(handle, sql, nil, nil, nil))
        }

        func change(_ sql: String, _ values: [Value]) throws {
            _ = try query(sql, values) { _ in () }
        }

        func query<Row>(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) throws -> Row) throws -> [Row] {
            var pointer: OpaquePointer?
            try check(sqlite3_prepare_v2(handle, sql, -1, &pointer, nil))
            guard let statement = pointer else { throw VoiceprintStoreError.database(SQLITE_MISUSE) }
            defer { sqlite3_finalize(statement) }
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let code = switch value {
                case .text(let text): sqlite3_bind_text(statement, index, text, -1, Self.transient)
                case .blob(let blob): blob.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
                }
                case .integer(let integer): sqlite3_bind_int64(statement, index, integer)
                case .real(let real): sqlite3_bind_double(statement, index, real)
                case .null: sqlite3_bind_null(statement, index)
                }
                try check(code)
            }
            var result: [Row] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return result }
                guard code == SQLITE_ROW else { throw VoiceprintStoreError.database(code) }
                result.append(try row(statement))
            }
        }

        func transaction<Result>(_ work: () throws -> Result) throws -> Result {
            try execute("BEGIN IMMEDIATE")
            do {
                let result = try work()
                try execute("COMMIT")
                return result
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        private func check(_ code: Int32) throws {
            guard code == SQLITE_OK else { throw VoiceprintStoreError.database(code) }
        }
    }
}
