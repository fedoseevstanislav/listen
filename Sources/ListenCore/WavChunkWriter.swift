import Darwin
import Foundation

public final class WavChunkWriter {
    public static let sampleRate = 16_000
    public static let maximumFlushInterval: TimeInterval = 2
    static let headerByteCount = 44

    public enum Track: String, CaseIterable, Sendable {
        case mic = "mic.wav"
        case system = "sys.wav"
    }

    public enum WriterError: Error, Equatable, Sendable {
        case fileTooLarge
        case closed
    }

    public let url: URL
    private var descriptor: Int32
    private var dataBytes: UInt32 = 0
    private var flushedBytes: UInt32 = 0
    private var lastFlush: ContinuousClock.Instant

    public convenience init(paths: StoragePaths, id: MeetingID, track: Track,
                now: ContinuousClock.Instant = ContinuousClock.now) throws {
        let directory = try paths.validatedDirectory(paths.audioDirectory(id: id))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try self.init(url: directory.appendingPathComponent(track.rawValue), now: now)
    }

    init(url: URL, now: ContinuousClock.Instant = .now) throws {
        self.url = url
        descriptor = try DurableFile.openExclusive(url)
        lastFlush = now
        do {
            try writeHeader()
            try DurableFile.sync(descriptor)
        } catch {
            Darwin.close(descriptor)
            descriptor = -1
            unlink(url.path)
            throw error
        }
    }

    deinit {
        try? close()
    }

    public func append(_ samples: UnsafeBufferPointer<Int16>,
                       now: ContinuousClock.Instant = ContinuousClock.now) throws {
        guard descriptor >= 0 else { throw WriterError.closed }
        // Apple Silicon stores Int16 in WAV's little-endian byte order.
        let bytes = UnsafeRawBufferPointer(samples)
        guard bytes.count <= Int(UInt32.max - 36 - dataBytes) else { throw WriterError.fileTooLarge }
        try DurableFile.write(bytes, to: descriptor, at: Int64(Self.headerByteCount) + Int64(dataBytes))
        dataBytes += UInt32(bytes.count)
        try flushIfDue(now: now)
    }

    public func flushIfDue(now: ContinuousClock.Instant = ContinuousClock.now) throws {
        // Leave room for a 100 ms drain tick and scheduler jitter.
        if now - lastFlush >= .milliseconds(1_500) {
            try flush(now: now)
        }
    }

    public func close() throws {
        guard descriptor >= 0 else { return }
        defer {
            Darwin.close(descriptor)
            descriptor = -1
        }
        try flush(now: ContinuousClock.now)
    }

    private func flush(now: ContinuousClock.Instant) throws {
        if dataBytes != flushedBytes {
            try writeHeader()
            try DurableFile.sync(descriptor)
            flushedBytes = dataBytes
        }
        lastFlush = now
    }

    private func writeHeader() throws {
        try Self.header(dataBytes: dataBytes).withUnsafeBytes { try DurableFile.write($0, to: descriptor, at: 0) }
    }

    static func header(dataBytes: UInt32) -> Data {
        var header = Data("RIFF".utf8)
        appendLittleEndian(36 + dataBytes, to: &header)
        header.append(contentsOf: "WAVEfmt ".utf8)
        appendLittleEndian(UInt32(16), to: &header)
        appendLittleEndian(UInt16(1), to: &header)
        appendLittleEndian(UInt16(1), to: &header)
        appendLittleEndian(UInt32(Self.sampleRate), to: &header)
        appendLittleEndian(UInt32(Self.sampleRate * 2), to: &header)
        appendLittleEndian(UInt16(2), to: &header)
        appendLittleEndian(UInt16(16), to: &header)
        header.append(contentsOf: "data".utf8)
        appendLittleEndian(dataBytes, to: &header)
        return header
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var encoded = value.littleEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }
}

/// A fixed prefix of the append-only PCM, bounded by the writer's published WAV header.
struct FlushedWAV {
    static let bytesPerSecond = WavChunkWriter.sampleRate * 2
    let byteCount: Int
    private let handle: FileHandle

    init?(_ url: URL) throws {
        let descriptor: Int32
        do { descriptor = try DurableFile.openJournal(url) }
        catch let error as POSIXError where error.code == .ENOENT { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let header = try handle.read(upToCount: WavChunkWriter.headerByteCount),
              header.count == WavChunkWriter.headerByteCount else { return nil }
        let (riffSize, pcmSize) = header.withUnsafeBytes { bytes in
            (Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))),
             Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 40, as: UInt32.self))))
        }
        guard riffSize == pcmSize + 36, pcmSize.isMultiple(of: 2),
              try handle.seekToEnd() >= UInt64(WavChunkWriter.headerByteCount + pcmSize) else { return nil }
        byteCount = pcmSize
        self.handle = handle
    }

    func read(from offset: Int, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(WavChunkWriter.headerByteCount + offset))
        guard let pcm = try handle.read(upToCount: count), pcm.count == count else { throw POSIXError(.EIO) }
        return pcm
    }

    func writeSnapshot(to url: URL) throws {
        let descriptor = try DurableFile.openExclusive(url)
        defer { close(descriptor) }
        do {
            try WavChunkWriter.header(dataBytes: UInt32(byteCount)).withUnsafeBytes {
                try DurableFile.write($0, to: descriptor)
            }
            for offset in stride(from: 0, to: byteCount, by: 1_048_576) {
                try Task.checkCancellation()
                let pcm = try read(from: offset, count: min(1_048_576, byteCount - offset))
                try pcm.withUnsafeBytes { try DurableFile.write($0, to: descriptor) }
            }
        } catch {
            unlink(url.path)
            throw error
        }
    }
}
