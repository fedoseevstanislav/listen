import Darwin
import Foundation

public enum AudioTTL: String, CaseIterable, Identifiable, Sendable {
    case week = "7 days", month = "30 days", quarter = "90 days", year = "365 days", forever = "Forever"

    public var id: Self { self }

    func expiration(for createdAt: Date) -> Date? {
        let days: Double
        switch self {
        case .week: days = 7
        case .month: days = 30
        case .quarter: days = 90
        case .year: days = 365
        case .forever: return nil
        }
        return createdAt.addingTimeInterval(days * 86_400)
    }
}

public struct AudioArchiveSweeper: Sendable {
    private let paths: StoragePaths
    private let store: VoiceprintStore

    public init(paths: StoragePaths, store: VoiceprintStore) {
        self.paths = paths
        self.store = store
    }

    public func registerArchive(meetingID: MeetingID, dirPath: URL, bytes: Int64, retention: AudioTTL,
                                now: Date = Date()) async throws {
        let url = try validatedArchive(dirPath, for: meetingID)
        try await store.recordArchive(id: meetingID, path: url, bytes: bytes, createdAt: now,
                                      expiresAt: retention.expiration(for: now), replace: true)
    }

    /// Adds archives made by older versions or left behind by an interrupted finalization.
    public func registerExistingArchive(meetingID: MeetingID, retention: AudioTTL, createdAt: Date,
                                        replace: Bool = false) async throws {
        let url = try validatedArchive(paths.audioDirectory(id: meetingID), for: meetingID)
        let tracks = [WavChunkWriter.Track.mic, .system].map { url.appendingPathComponent($0.rawValue) }
        var bytes: Int64 = 0
        var exists = false
        for track in tracks {
            var info = stat()
            if lstat(track.path, &info) != 0 {
                if errno == ENOENT { continue }
                throw DurableFile.error()
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw StoragePathError.redirectedDirectory }
            exists = true
            bytes += info.st_size
        }
        guard exists else { return }
        try await store.recordArchive(id: meetingID, path: url, bytes: bytes, createdAt: createdAt,
                                      expiresAt: retention.expiration(for: createdAt), replace: replace)
    }

    public func updateRetention(_ retention: AudioTTL, now _: Date = Date()) async throws {
        // Retention is the archive's maximum age and is measured from creation.
        try await store.updateArchiveRetention(retention)
    }

    public func sweepExpired(now: Date = Date()) async throws {
        try await store.sweepArchives(now: now) { id, path in
            _ = try validatedArchive(path, for: id)
            var locks: [MeetingLock] = []
            for privacyMode in [false, true] {
                let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
                guard try DurableFile.existsWithoutFollowingSymlink(directory) else { continue }
                guard let lock = try MeetingLock.acquire(in: directory) else { return false }
                locks.append(lock)
            }
            try withExtendedLifetime(locks) { try DurableFile.removeDirectory(at: path) }
            return true
        }
    }

    public static func sweepOrphanedTempAudio(in paths: StoragePaths) throws {
        let path = try paths.validatedDirectory(paths.dictationTempDirectory)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(paths.privateRoot.path, flags)
        guard root >= 0 else {
            if errno == ENOENT { return }
            throw DurableFile.error()
        }
        defer { close(root) }
        let descriptor = openat(root, path.lastPathComponent, flags)
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw DurableFile.error()
        }
        guard let directory = fdopendir(descriptor) else {
            let error = DurableFile.error()
            close(descriptor)
            throw error
        }
        defer { closedir(directory) }

        let wavSuffix = ".wav".utf8CString
        for name in try DurableFile.entryNames(in: directory) where name.suffix(wavSuffix.count).elementsEqual(wavSuffix) {
            try name.withUnsafeBufferPointer { name in
                let child = name.baseAddress!
                var info = stat()
                guard fstatat(descriptor, child, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { return }
                    throw DurableFile.error()
                }
                guard info.st_mode & S_IFMT == S_IFREG else { return }
                // unlinkat with flags 0 removes only the directory entry, even if it has become a symlink.
                while unlinkat(descriptor, child, 0) != 0 {
                    if errno == EINTR { continue }
                    if errno == ENOENT { return }
                    throw DurableFile.error()
                }
            }
        }
    }

    private func validatedArchive(_ url: URL, for id: MeetingID) throws -> URL {
        let expected = paths.audioDirectory(id: id)
        guard url.isFileURL, url.path == expected.path else { throw StoragePathError.redirectedDirectory }
        return try paths.validatedDirectory(expected)
    }
}
