import Foundation

/// Transcribes new, flushed portions of the capture archive without handing an open WAV to a provider.
public actor ArchiveTranscriber {
    private let paths: StoragePaths
    private let meeting: MeetingManifest
    private let dispatcher: STTDispatcher
    private let store: MeetingStore
    private var offsets: [AudioTrack: Int] = [:]
    private static let bytesPerSecond = WavChunkWriter.sampleRate * 2

    public init(paths: StoragePaths, meeting: MeetingManifest, dispatcher: STTDispatcher, store: MeetingStore) {
        self.paths = paths
        self.meeting = meeting
        self.dispatcher = dispatcher
        self.store = store
    }

    /// The session calls this serially while recording and once after the writer has closed.
    public func transcribeAvailable(final: Bool = false) async throws -> [TranscriptTurn] {
        var turns: [TranscriptTurn] = []
        for (track, filename) in [(AudioTrack.mic, WavChunkWriter.Track.mic), (.system, .system)]
            where meeting.captureMode.permits(track) {
            while let chunk = try nextChunk(track: track, filename: filename, final: final) {
                if chunk.hasSpeech {
                    let result = try await transcribe(chunk, track: track)
                    try await store.recordSpeechModel(result.speechModelUsed, for: meeting.meetingID)
                    for turn in result.turns {
                        let shifted = TranscriptTurn(
                            turnID: turn.turnID, isFinal: turn.isFinal, startSec: turn.startSec + chunk.start,
                            endSec: turn.endSec + chunk.start, track: turn.track,
                            speaker: turn.speaker, speakerSource: turn.speakerSource, text: turn.text,
                            speakerCluster: meeting.captureMode.needsDiarization(on: track)
                                ? "\(track.rawValue):live:\(chunk.start):\(turn.speaker)" : "mic:me"
                        )
                        try await store.appendTurn(shifted, to: meeting.meetingID)
                        turns.append(shifted)
                    }
                }
                offsets[track, default: 0] += chunk.pcm.count
                if !final { break }
            }
        }
        return turns.sorted { $0.startSec < $1.startSec }
    }

    private func transcribe(_ chunk: Chunk, track: AudioTrack) async throws -> STTResult {
        let directory = try paths.validatedDirectory(paths.audioDirectory(id: meeting.meetingID))
        let url = directory.appendingPathComponent(".stt-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try DurableFile.replace(url, with: WavChunkWriter.header(dataBytes: UInt32(chunk.pcm.count)) + chunk.pcm)
        return try await dispatcher.transcribe(wavURL: url, track: track, captureMode: meeting.captureMode,
                                               privacyMode: meeting.privacyMode)
    }

    private struct Chunk {
        let start: Double
        let pcm: Data

        var hasSpeech: Bool {
            // A fast level gate avoids uploading empty or nearly silent archives.
            pcm.withUnsafeBytes { bytes in
                let sampleCount = bytes.count / 2
                for start in stride(from: 0, to: sampleCount, by: EnergyVAD.frameSamples) {
                    let end = min(start + EnergyVAD.frameSamples, sampleCount)
                    var energy: Double = 0
                    for index in start..<end {
                        let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * index, as: Int16.self)))
                        energy += sample * sample
                    }
                    if energy / Double(end - start) > pow(0.01 * 32_768, 2) { return true }
                }
                return false
            }
        }
    }

    private func nextChunk(track: AudioTrack, filename: WavChunkWriter.Track, final: Bool) throws -> Chunk? {
        let directory = try paths.validatedDirectory(paths.audioDirectory(id: meeting.meetingID))
        let url = directory.appendingPathComponent(filename.rawValue)
        let descriptor: Int32
        do {
            descriptor = try DurableFile.openJournal(url)
        } catch let error as POSIXError where error.code == .ENOENT { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let headerSize = WavChunkWriter.headerByteCount
        guard let header = try handle.read(upToCount: headerSize), header.count == headerSize else { return nil }
        let flushed = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))) }
        let offset = offsets[track, default: 0]
        let count = min(flushed - offset, 15 * Self.bytesPerSecond)
        guard count >= (final ? 2 : 8 * Self.bytesPerSecond) else { return nil }
        try handle.seek(toOffset: UInt64(headerSize + offset))
        guard let pcm = try handle.read(upToCount: count), pcm.count == count, count.isMultiple(of: 2) else {
            return nil
        }
        return Chunk(start: Double(offset) / Double(Self.bytesPerSecond), pcm: pcm)
    }
}
