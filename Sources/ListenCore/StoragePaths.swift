import Darwin
import Foundation

public struct PathOverlapError: Error, Equatable, Sendable {
    public let exportRoot: URL
    public let privateRoot: URL
}

public enum StoragePathError: Error, Equatable, Sendable {
    case invalidFileURL
    case resolutionFailed(Int32)
    case redirectedDirectory
}

public struct StoragePaths: Sendable {
    public let exportRoot: URL
    public let privateRoot: URL
    public var appSupportRoot: URL { privateRoot }

    public init(exportRoot: URL, privateRoot: URL = Self.defaultPrivateRoot) throws {
        self.exportRoot = try Self.resolve(exportRoot)
        self.privateRoot = try Self.resolve(privateRoot)
        try Self.validateOverlap(exportRoot: self.exportRoot, privateRoot: self.privateRoot)
    }

    public static var defaultPrivateRoot: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Listen", isDirectory: true)
    }

    public func meetingDirectory(id: MeetingID, privacyMode: Bool) -> URL {
        meetingsRoot(privacyMode: privacyMode).appendingPathComponent(id.description, isDirectory: true)
    }

    public func audioDirectory(id: MeetingID) -> URL {
        privateRoot.appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent(id.description, isDirectory: true)
    }

    public func archiveTracks(for id: MeetingID) throws -> [AudioTrack: URL] {
        let directory = try validatedDirectory(audioDirectory(id: id))
        var tracks: [AudioTrack: URL] = [:]
        for (track, filename) in [(AudioTrack.mic, WavChunkWriter.Track.mic), (.system, .system)] {
            let url = directory.appendingPathComponent(filename.rawValue, isDirectory: false)
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw DurableFile.error()
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw StoragePathError.redirectedDirectory
            }
            // Online capture can create a WAV header before a system audio source is available.
            if info.st_size >= Int64(WavChunkWriter.headerByteCount + 2) {
                tracks[track] = try validatedDirectory(url)
            }
        }
        return tracks
    }

    var dictationTempDirectory: URL {
        privateRoot.appendingPathComponent("dictation-tmp", isDirectory: true)
    }

    func meetingsRoot(privacyMode: Bool) -> URL {
        privacyMode
            ? privateRoot.appendingPathComponent("private-meetings", isDirectory: true)
            : exportRoot.appendingPathComponent("meetings", isDirectory: true)
    }

    public func validatedDirectory(_ url: URL) throws -> URL {
        let currentExport = try Self.resolve(exportRoot)
        let currentPrivate = try Self.resolve(privateRoot)
        try Self.validateOverlap(exportRoot: currentExport, privateRoot: currentPrivate)
        guard currentExport.path == exportRoot.path, currentPrivate.path == privateRoot.path,
              try Self.resolve(url).path == url.path else {
            throw StoragePathError.redirectedDirectory
        }
        return url
    }

    private static func validateOverlap(exportRoot: URL, privateRoot: URL) throws {
        let exported = exportRoot.pathComponents
        let local = privateRoot.pathComponents
        if exported.starts(with: local) || local.starts(with: exported) {
            throw PathOverlapError(exportRoot: exportRoot, privateRoot: privateRoot)
        }
    }

    private static func resolve(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.utf8.contains(0) else {
            throw StoragePathError.invalidFileURL
        }
        var path = url.path
        var suffix: [String] = []
        while true {
            if let resolved = path.withCString({ realpath($0, nil) }) {
                defer { free(resolved) }
                var canonical = String(cString: resolved)
                for component in suffix.reversed() {
                    switch component {
                    case ".": break
                    case "..": canonical = (canonical as NSString).deletingLastPathComponent
                    default: canonical = (canonical as NSString).appendingPathComponent(component)
                    }
                }
                if suffix.contains("..") {
                    // Collapsing a missing component may expose an existing symlink.
                    path = canonical
                    suffix.removeAll()
                    continue
                }
                // Foundation path standardization can strip /private on macOS.
                return URL(fileURLWithPath: canonical, isDirectory: true)
            }
            let failure = errno
            guard failure == ENOENT else { throw StoragePathError.resolutionFailed(failure) }
            var information = stat()
            guard lstat(path, &information) != 0, errno == ENOENT else {
                throw StoragePathError.resolutionFailed(failure)
            }
            let last = (path as NSString).lastPathComponent
            let parent = (path as NSString).deletingLastPathComponent
            guard !last.isEmpty, !parent.isEmpty, parent != path else {
                throw StoragePathError.resolutionFailed(failure)
            }
            suffix.append(last)
            path = parent
        }
    }
}
