import Foundation
import Testing
@testable import ListenCore

@Suite
struct SPSCRingBufferAndWavTests {
    @Test
    func testFloatWraparoundAndOverflow() {
        let ring = SPSCRingBuffer<Float>(capacity: 5)
        let first: [Float] = [1, 2, 3, 4]
        let second: [Float] = [5, 6, 7, 8, 9]
        var head = [Float](repeating: 0, count: 3)
        var tail = [Float](repeating: 0, count: 5)
        for _ in 0..<10 {
            let firstWritten = first.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: $0.count) }
            #expect(firstWritten == 4)
            let headRead = head.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: $0.count) }
            #expect(headRead == 3)
            #expect(head == [1, 2, 3])
            let secondWritten = second.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: $0.count) }
            #expect(secondWritten == 4)
            let tailRead = tail.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: $0.count) }
            #expect(tailRead == 5)
            #expect(tail == [4, 5, 6, 7, 8])
        }
        #expect(ring.droppedSampleCount == 10)
        let empty = tail.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: $0.count) }
        #expect(empty == 0)
    }

    @Test
    func testInt16FullBufferKeepsOriginalSamples() {
        let ring = SPSCRingBuffer<Int16>(capacity: 3)
        let input: [Int16] = [Int16.min, 0, Int16.max]
        var output = [Int16](repeating: 0, count: 3)
        let accepted = input.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: $0.count) }
        let dropped = input.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: $0.count) }
        #expect(accepted == 3)
        #expect(dropped == 0)
        #expect(ring.droppedSampleCount == 3)
        _ = output.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: $0.count) }
        #expect(output == input)
    }

    @Test
    func testWavHeaderReflectsSamplesWithinTwoSecondsAndAtClose() throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let id = MeetingID()
        let started = ContinuousClock.now
        let mic = try WavChunkWriter(paths: paths, id: id, track: .mic, now: started)
        let system = try WavChunkWriter(paths: paths, id: id, track: .system, now: started)
        #expect(mic.url.lastPathComponent == "mic.wav")
        #expect(system.url.lastPathComponent == "sys.wav")
        let initial = try Data(contentsOf: mic.url)
        #expect(initial.count == 44)
        #expect(String(decoding: initial.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: initial[8..<16], as: UTF8.self) == "WAVEfmt ")
        #expect(String(decoding: initial[36..<40], as: UTF8.self) == "data")
        #expect(readUInt32(initial, at: 4) == 36)
        #expect(readUInt32(initial, at: 16) == 16)
        #expect(Array(initial[20..<24]) == [1, 0, 1, 0])
        #expect(readUInt32(initial, at: 24) == 16_000)
        #expect(readUInt32(initial, at: 28) == 32_000)
        #expect(Array(initial[32..<36]) == [2, 0, 16, 0])

        let pcm: [Int16] = [-1, 0, 16_384]
        try pcm.withUnsafeBufferPointer { try mic.append($0, now: started) }
        #expect(readUInt32(try Data(contentsOf: mic.url), at: 40) == 0)
        try mic.flushIfDue(now: started.advanced(by: .seconds(2)))
        let periodic = try Data(contentsOf: mic.url)
        #expect(readUInt32(periodic, at: 4) == 42)
        #expect(readUInt32(periodic, at: 40) == 6)
        #expect(Array(periodic[44...]) == [255, 255, 0, 0, 0, 64])

        try pcm.withUnsafeBufferPointer { try mic.append($0, now: started.advanced(by: .seconds(2))) }
        try mic.close()
        try system.close()
        #expect(readUInt32(try Data(contentsOf: mic.url), at: 40) == 12)
        #expect(readUInt32(try Data(contentsOf: system.url), at: 40) == 0)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    @Test
    func appendStartsAtPublishedHeaderAndTrimsUnflushedTail() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let first = try WavChunkWriter(paths: paths, id: id, track: .mic)
        try [Int16(1), -2].withUnsafeBufferPointer { try first.append($0) }
        try first.close()
        let handle = try FileHandle(forWritingTo: first.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 255, count: 16))
        try handle.close()

        let second = try WavChunkWriter(paths: paths, id: id, track: .mic, appending: true)
        #expect(second.existingDataBytes == 4)
        try [Int16(3)].withUnsafeBufferPointer { try second.append($0) }
        try second.close()
        let bytes = try Data(contentsOf: first.url)
        #expect(readUInt32(bytes, at: 4) == 42)
        #expect(readUInt32(bytes, at: 40) == 6)
        #expect(Array(bytes.dropFirst(44)) == [1, 0, 254, 255, 3, 0])
    }

    @Test
    func appendRejectsInvalidHeaderAndSymbolicLink() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let writer = try WavChunkWriter(paths: paths, id: id, track: .mic)
        try writer.close()
        let link = writer.url.deletingLastPathComponent().appendingPathComponent(WavChunkWriter.Track.system.rawValue)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: writer.url)
        #expect(throws: POSIXError.self) {
            try WavChunkWriter(paths: paths, id: id, track: .system, appending: true)
        }
        var malformed = try Data(contentsOf: writer.url)
        malformed[22] = 2 // Stereo, with the same published sizes.
        try malformed.write(to: writer.url)
        #expect(throws: WavChunkWriter.WriterError.invalidArchive) {
            try WavChunkWriter(paths: paths, id: id, track: .mic, appending: true)
        }
        #expect(try Data(contentsOf: writer.url) == malformed)
    }

    @Test
    func continuationAlignsMissingTracksToTranscriptEnd() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let id = MeetingID()
        let mic = CaptureFeed(rate: 16_000)
        let writer = try AudioArchiveDrain(paths: paths, id: id, micFeed: mic, systemEnabled: true,
                                           appending: true, minimumStartSec: 1.5)
        #expect(writer.initialOffsets == [.mic: 48_000, .system: 48_000])
        _ = [Float(0.5)].withUnsafeBufferPointer { mic.write(from: $0.baseAddress!, count: $0.count) }
        try writer.stop()
        let micURL = paths.audioDirectory(id: id).appendingPathComponent("mic.wav")
        let bytes = try Data(contentsOf: micURL)
        #expect(readUInt32(bytes, at: 40) == 48_002)
        #expect(bytes[44..<48_044].allSatisfy { $0 == 0 })
        #expect(Array(bytes.suffix(2)) == [0, 64])
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reversed().reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
