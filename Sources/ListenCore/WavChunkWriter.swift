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
        case invalidArchive
    }

    public let url: URL
    public let existingDataBytes: Int
    var writtenDataBytes: Int { Int(dataBytes) }
    private var descriptor: Int32
    private var dataBytes: UInt32 = 0
    private var flushedBytes: UInt32 = 0
    private var lastFlush: ContinuousClock.Instant

    public convenience init(paths: StoragePaths, id: MeetingID, track: Track, appending: Bool = false,
                now: ContinuousClock.Instant = ContinuousClock.now) throws {
        let directory = try paths.validatedDirectory(paths.audioDirectory(id: id))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try self.init(url: directory.appendingPathComponent(track.rawValue), appending: appending, now: now)
    }

    init(url: URL, appending: Bool = false, now: ContinuousClock.Instant = .now) throws {
        self.url = url
        lastFlush = now
        if appending {
            let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw DurableFile.error() }
            do {
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      let size = try Self.publishedDataBytes(in: FileHandle(fileDescriptor: fd, closeOnDealloc: false))
                else { throw WriterError.invalidArchive }
                let end = Int64(Self.headerByteCount + size)
                // A crash may have left samples beyond the last published header.
                if info.st_size > end, ftruncate(fd, end) != 0 { throw DurableFile.error() }
                existingDataBytes = size
                dataBytes = UInt32(size)
                flushedBytes = dataBytes
                descriptor = fd
            } catch {
                Darwin.close(fd)
                throw error
            }
            return
        }
        existingDataBytes = 0
        descriptor = try DurableFile.openExclusive(url)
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

    func padWithSilence(to byteCount: Int) throws {
        guard byteCount > Int(dataBytes) else { return }
        guard byteCount <= Int(UInt32.max - 36), byteCount.isMultiple(of: 2) else {
            throw WriterError.fileTooLarge
        }
        // Extending a regular file fills the gap with zero PCM without allocating a sample buffer.
        guard ftruncate(descriptor, Int64(Self.headerByteCount + byteCount)) == 0 else {
            throw DurableFile.error()
        }
        dataBytes = UInt32(byteCount)
        try flush(now: .now)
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

    static func publishedDataBytes(in handle: FileHandle) throws -> Int? {
        guard let bytes = try handle.read(upToCount: headerByteCount),
              bytes.count == headerByteCount else { return nil }
        let size = bytes.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
        guard size <= UInt32.max - 36, size.isMultiple(of: 2), bytes == header(dataBytes: size),
              try handle.seekToEnd() >= UInt64(headerByteCount) + UInt64(size) else { return nil }
        return Int(size)
    }

    /// Fast-path reader for Listen's own 16 kHz mono 16-bit PCM archives, avoiding AVAudioConverter overhead.
    /// Returns `nil` for non-matching WAV headers so callers can fall back to full resampling.
    public static func readFlushed16kMonoSamples(from url: URL) throws -> [Float]? {
        guard let flushed = try FlushedWAV(url) else { return nil }
        guard flushed.byteCount > 0 else { return [] }
        let durationSec = Double(flushed.byteCount) / Double(FlushedWAV.bytesPerSecond)
        return try flushed.readSamples(fromSec: 0, toSec: durationSec)
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var encoded = value.littleEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }
}

/// A fixed prefix of the append-only PCM, bounded by the writer's published WAV header.
public struct FlushedWAV: Sendable {
    public static let bytesPerSecond = WavChunkWriter.sampleRate * 2
    public let byteCount: Int
    private let handle: FileHandle

    public init?(_ url: URL) throws {
        let descriptor: Int32
        do { descriptor = try DurableFile.openJournal(url) }
        catch let error as POSIXError where error.code == .ENOENT { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let size = try WavChunkWriter.publishedDataBytes(in: handle) else { return nil }
        byteCount = size
        self.handle = handle
    }

    func read(from offset: Int, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(WavChunkWriter.headerByteCount + offset))
        guard let pcm = try handle.read(upToCount: count), pcm.count == count else { throw POSIXError(.EIO) }
        return pcm
    }

    /// Reads `[fromSec, toSec)` directly from the flushed 16 kHz mono Int16 PCM stream into `[-1, 1]` floats.
    public func readSamples(fromSec: Double, toSec: Double) throws -> [Float] {
        let clampedStart = max(0, fromSec)
        let clampedEnd = max(clampedStart, toSec)
        let startByte = min(byteCount, Int((clampedStart * Double(Self.bytesPerSecond)).rounded(.down)) & ~1)
        let endByte = min(byteCount, Int((clampedEnd * Double(Self.bytesPerSecond)).rounded(.up)) & ~1)
        let count = endByte - startByte
        guard count > 0 else { return [] }
        let pcm = try read(from: startByte, count: count)
        let sampleCount = count / 2
        var samples = [Float](repeating: 0, count: sampleCount)
        pcm.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                samples[i] = Float(sample) / 32_768.0
            }
        }
        return samples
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
