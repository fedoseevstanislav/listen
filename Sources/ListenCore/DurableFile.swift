import Darwin
import Foundation

enum DurableFile {
    static func error() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static func openExclusive(_ url: URL, mode: mode_t = 0o600) throws -> Int32 {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard descriptor >= 0 else { throw error() }
        return descriptor
    }

    static func write(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32, at offset: Int64? = nil) throws {
        guard let base = bytes.baseAddress else { return }
        var written = 0
        while written < bytes.count {
            let source = base.advanced(by: written)
            let remaining = bytes.count - written
            let count = if let offset {
                pwrite(descriptor, source, remaining, offset + Int64(written))
            } else {
                Darwin.write(descriptor, source, remaining)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : error() }
            written += count
        }
    }

    static func sync(_ descriptor: Int32) throws {
        while fsync(descriptor) != 0 {
            if errno != EINTR { throw error() }
        }
    }

    static func replace(_ url: URL, with bytes: Data) throws {
        _ = try existsWithoutFollowingSymlink(url)
        let parent = url.deletingLastPathComponent()
        let parentDescriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentDescriptor >= 0 else { throw error() }
        defer { close(parentDescriptor) }
        let temporary = parent.appendingPathComponent(".listen-\(UUID().uuidString).tmp")
        let descriptor = try openExclusive(temporary)
        defer {
            close(descriptor)
            unlink(temporary.path)
        }
        try bytes.withUnsafeBytes { try write($0, to: descriptor) }
        try sync(descriptor)
        guard rename(temporary.path, url.path) == 0 else { throw error() }
        try sync(parentDescriptor)
    }

    static func existsWithoutFollowingSymlink(_ url: URL) throws -> Bool {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            let failure = error()
            if failure.code == .ENOENT { return false }
            throw failure
        }
        guard information.st_mode & S_IFMT != S_IFLNK else { throw POSIXError(.ELOOP) }
        return true
    }

    static func readIfPresent(_ url: URL) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            let failure = error()
            if failure.code == .ENOENT { return nil }
            throw failure
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        return try handle.readToEnd() ?? Data()
    }

    static func openJournal(_ url: URL) throws -> Int32 {
        let descriptor = open(url.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw error() }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              information.st_mode & S_IFMT == S_IFREG, information.st_nlink == 1 else {
            close(descriptor)
            throw POSIXError(.EINVAL)
        }
        return descriptor
    }
}
