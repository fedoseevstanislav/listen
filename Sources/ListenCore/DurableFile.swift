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

    /// Writes an ephemeral file with 0600 permissions and O_NOFOLLOW without forcing SSD fsyncs.
    static func writeEphemeral(_ url: URL, bytes: Data) throws {
        let descriptor = try openExclusive(url)
        var succeeded = false
        defer {
            close(descriptor)
            if !succeeded { unlink(url.path) }
        }
        try bytes.withUnsafeBytes { try write($0, to: descriptor) }
        succeeded = true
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

    static func removeDirectory(at url: URL) throws {
        let parentPath = (url.path as NSString).deletingLastPathComponent
        let parent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else {
            if errno == ENOENT { return }
            throw error()
        }
        defer { close(parent) }
        try url.lastPathComponent.withCString { try removeDirectory($0, in: parent) }
    }

    // Walk relative to open directories and never follow a symlink, even if an entry is replaced during removal.
    private static func removeDirectory(_ name: UnsafePointer<CChar>, in parent: Int32) throws {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw error()
        }
        guard let directory = fdopendir(descriptor) else {
            let failure = error()
            close(descriptor)
            throw failure
        }
        defer { closedir(directory) }
        for name in try entryNames(in: directory) {
            try name.withUnsafeBufferPointer { name in
                let child = name.baseAddress!
                var info = stat()
                guard fstatat(descriptor, child, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { return }
                    throw error()
                }
                if info.st_mode & S_IFMT == S_IFDIR {
                    try removeDirectory(child, in: descriptor)
                } else if unlinkat(descriptor, child, 0) != 0 && errno != ENOENT {
                    throw error()
                }
            }
        }
        if unlinkat(parent, name, AT_REMOVEDIR) != 0 && errno != ENOENT { throw error() }
    }

    static func entryNames(in directory: UnsafeMutablePointer<DIR>) throws -> [[CChar]] {
        // APFS directory cursors can skip entries when names are removed during enumeration.
        var names: [[CChar]] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw error() }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: length + 1) { child in
                    if child[0] == 46 && (length == 1 || (length == 2 && child[1] == 46)) { return }
                    names.append(Array(UnsafeBufferPointer(start: child, count: length + 1)))
                }
            }
        }
        return names
    }
}
