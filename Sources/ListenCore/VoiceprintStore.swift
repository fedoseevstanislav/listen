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

public actor VoiceprintStore {
    public static let modelID = "campplus-192"
    public static let dim = 192
    public static let minSpeechDuration = 2.0
    public static let defaultMatchThreshold = 0.58
    public static let defaultMatchMargin: Float = 0.05
    public static let thresholdRange = 0.35...0.75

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

    @discardableResult
    public func enrollSample(profileID: String, vector: [Float], modelID: String = VoiceprintStore.modelID,
                             sourceMeetingID: MeetingID? = nil, durationSec: Double,
                             id: String = UUID().uuidString.lowercased()) throws -> String {
        guard durationSec.isFinite, durationSec >= Self.minSpeechDuration else {
            throw VoiceprintStoreError.insufficientSpeech
        }
        guard let unit = Self.normalized(vector) else { throw VoiceprintStoreError.invalidVector }
        var blob = Data()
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
        let threshold = threshold ?? matchThreshold
        guard Self.thresholdRange.contains(threshold) else { throw VoiceprintStoreError.invalidThreshold }
        guard durationSec.isFinite, durationSec >= Self.minSpeechDuration,
              let probe = Self.normalized(vector) else { return nil }

        // Derive centroids from the current database snapshot so deletes and enrollments take effect immediately.
        let samples = try db.query("""
            SELECT p.id, p.display_name, p.is_self,
                   (SELECT COUNT(*) FROM voice_embeddings WHERE profile_id = p.id), e.vector_f32
            FROM voice_embeddings e JOIN speaker_profiles p ON e.profile_id = p.id
            WHERE e.model_id = ? AND e.dim = ? ORDER BY p.id, e.id
            """, [.text(modelID), .integer(Int64(Self.dim))]) { row in
            (profile: Self.profile(row), vector: try Self.vector(row, 4))
        }
        let hints = Set(attendeeHints.map(Self.nameKey))
        var scored: [(profile: SpeakerProfile, score: Double, hinted: Bool)] = []
        let clusters = Dictionary(grouping: samples) { $0.profile.id }
        for id in clusters.keys.sorted() {
            var sum = [Float](repeating: 0, count: Self.dim)
            guard let cluster = clusters[id], let profile = cluster.first?.profile else { continue }
            for sample in cluster {
                for index in sum.indices { sum[index] += sample.vector[index] }
            }
            guard let centroid = Self.normalized(sum) else { continue }
            let score = min(1, zip(probe, centroid).reduce(0.0) { $0 + Double($1.0) * Double($1.1) })
            scored.append((profile, score, hints.contains(Self.nameKey(profile.displayName))))
        }
        let ranked = scored.sorted {
            if $0.score == $1.score { return $0.hinted && !$1.hinted }
            return $0.score > $1.score
        }
        guard let best = ranked.first, best.score >= threshold else { return nil }
        // Any close runner-up (even below threshold) makes the match ambiguous unless attendee hints uniquely pick best.
        let closeRunnersUp = ranked.dropFirst().prefix { best.score - $0.score < Double(margin) }
        if !closeRunnersUp.isEmpty, !(best.hinted && closeRunnersUp.allSatisfy { !$0.hinted }) { return nil }
        return (best.profile, best.score)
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
