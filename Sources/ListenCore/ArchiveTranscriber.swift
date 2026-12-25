import Foundation

/// Transcribes flushed portions of the capture archive without handing an open WAV to a provider.
public actor ArchiveTranscriber {
    private let paths: StoragePaths
    private var meeting: MeetingManifest
    private let dispatcher: STTDispatcher
    private let store: MeetingStore
    private let dictionary: PersonalDictionary
    private var offsets: [AudioTrack: Int] = [:]
    private var tailAnchors: [AudioTrack: Int] = [:]
    private var pendingCloud: [AudioTrack: (end: Int, result: STTResult)] = [:]
    private static let bytesPerSecond = FlushedWAV.bytesPerSecond
    private static let tailBytes = 24 * bytesPerSecond
    private static let minimumLocalAdvance = 4 * bytesPerSecond
    private static let localWindowBytes = tailBytes + 8 * bytesPerSecond

    public init(paths: StoragePaths, meeting: MeetingManifest, dispatcher: STTDispatcher, store: MeetingStore,
                initialOffsets: [AudioTrack: Int] = [:], dictionary: PersonalDictionary = PersonalDictionary()) {
        self.paths = paths
        self.meeting = meeting
        self.dispatcher = dispatcher
        self.store = store
        self.dictionary = dictionary
        offsets = initialOffsets
        tailAnchors = initialOffsets
    }

    public func updateCaptureMode(_ captureMode: CaptureMode) {
        meeting.captureMode = captureMode
    }

    /// The session calls this serially while recording and once after the writer has closed.
    public func transcribeAvailable(final: Bool = false) async throws -> [TranscriptTurn] {
        let directory = try paths.validatedDirectory(paths.audioDirectory(id: meeting.meetingID))
        var turns: [TranscriptTurn] = []
        for (track, filename) in [(AudioTrack.mic, WavChunkWriter.Track.mic), (.system, .system)]
            where meeting.captureMode.permits(track) {
            try Task.checkCancellation()
            if let pending = pendingCloud[track] {
                let saved = try await save(pending.result, track: track, end: pending.end)
                if !final { turns += saved }
            }
            guard let wav = try FlushedWAV(directory.appendingPathComponent(filename.rawValue)) else { continue }
            repeat {
                let pass = if dispatcher.isCloud {
                    try await transcribeCloud(wav, track: track, directory: directory, final: final)
                } else {
                    try await transcribeLocal(wav, track: track, directory: directory, final: final)
                }
                guard let pass else { break }
                if !final { turns += pass }
            } while final && offsets[track, default: 0] < wav.byteCount
        }
        if final { turns = try await store.finalizeLiveTurns(for: meeting.meetingID) }
        return turns.sorted { $0.startSec < $1.startSec }
    }

    private func transcribeCloud(_ wav: FlushedWAV, track: AudioTrack, directory: URL,
                                 final: Bool) async throws -> [TranscriptTurn]? {
        let offset = offsets[track, default: 0]
        let available = wav.byteCount - offset
        let limit = 40 * Self.bytesPerSecond
        let count = min(available, limit)
        guard count >= (final ? 2 : 22 * Self.bytesPerSecond) else { return nil }
        let pcm = try wav.read(from: offset, count: count)
        let vad = EnergyVAD()
        let energies = vad.frameEnergies(in: pcm)
        let threshold = Double(vad.threshold * vad.threshold)
        let bytesPerFrame = EnergyVAD.frameSamples * 2
        let cut: Int
        if final && available <= limit {
            cut = count
        } else if let valley = Self.silenceValley(in: energies), valley.energy <= threshold {
            cut = valley.offset
        } else {
            guard available >= limit else { return nil }
            cut = count
        }
        let end = offset + cut
        let voiced = energies.indices.prefix((cut + bytesPerFrame - 1) / bytesPerFrame)
            .filter { energies[$0] > threshold }
        guard voiced.prefix(while: { $0 < cut / bytesPerFrame }).count >= 5,
              let firstVoiced = voiced.first, let lastVoiced = voiced.last else {
            offsets[track] = end
            return []
        }

        let trimStart = max(0, firstVoiced - 15) * bytesPerFrame
        let trimEnd = min(cut, (lastVoiced + 1 + 15) * bytesPerFrame)
        let trimmed = pcm.subdata(in: trimStart..<trimEnd)
        try Task.checkCancellation()
        // Finish an in-flight upload when Stop cancels the recording loop.
        let result = try await Task {
            try await transcribe(trimmed, from: offset + trimStart, track: track, directory: directory)
        }.value
        let committed = STTResult(turns: result.turns.map { $0.withID($0.turnID, isFinal: true) },
                                  speechModelUsed: result.speechModelUsed)
        pendingCloud[track] = (end, committed)
        return try await save(committed, track: track, end: end)
    }

    private static func silenceValley(in energies: [Double]) -> (offset: Int, energy: Double)? {
        let bytesPerFrame = EnergyVAD.frameSamples * 2
        let first = max(8 * bytesPerSecond / bytesPerFrame, energies.count - 10 * bytesPerSecond / bytesPerFrame)
        let last = energies.count - 3
        guard first <= last else { return nil }
        var best = first...first
        var floor = Double.infinity
        var runStart = first
        for frame in first...last {
            let level = (energies[frame - 1] + energies[frame] + energies[frame + 1]) / 3
            if level < floor {
                floor = level
                runStart = frame
                best = frame...frame
            } else if level == floor {
                if frame - runStart >= best.upperBound - best.lowerBound { best = runStart...frame }
            } else {
                runStart = frame + 1
            }
        }
        return ((best.lowerBound + best.upperBound + 1) / 2 * bytesPerFrame, floor)
    }

    private func transcribeLocal(_ wav: FlushedWAV, track: AudioTrack, directory: URL,
                                 final: Bool) async throws -> [TranscriptTurn]? {
        let anchor = tailAnchors[track, default: 0]
        let end = min(wav.byteCount, anchor + Self.localWindowBytes)
        guard end - offsets[track, default: 0] >= (final ? 2 : Self.minimumLocalAdvance) else { return nil }
        let pcm = try wav.read(from: anchor, count: end - anchor)
        let vad = EnergyVAD()
        let result = if vad.containsSpeech(in: pcm) {
            try await transcribe(pcm, from: anchor, track: track, directory: directory)
        } else {
            STTResult(turns: [])
        }
        try Task.checkCancellation()
        let finish = final && end == wav.byteCount
        let cutoff = max(anchor, end - Self.tailBytes)
        let boundary = Double(cutoff) / Double(Self.bytesPerSecond)
        var revised: [TranscriptTurn] = []
        var nextAnchor = finish ? end : cutoff
        for turn in result.turns {
            if finish || turn.endSec <= boundary {
                revised.append(turn.withID(turn.turnID, isFinal: true))
                continue
            }
            if let words = turn.words, let split = words.firstIndex(where: { $0.endSec > boundary }), split > 0 {
                revised.append(turn.slice(words: Array(words[..<split]), id: turn.turnID))
                let tailID = turn.turnID + ":tail"
                revised.append(turn.slice(words: Array(words[split...]), id: tailID).withID(tailID, isFinal: false))
                nextAnchor = min(nextAnchor, Self.byteOffset(words[split].startSec))
            } else {
                revised.append(turn.withID(turn.turnID, isFinal: false))
                nextAnchor = min(nextAnchor, Self.byteOffset(turn.startSec))
            }
        }
        // An untimed result can cover the whole input. Commit that window before reading more audio.
        if !finish && end - anchor == Self.localWindowBytes && nextAnchor - anchor < Self.minimumLocalAdvance {
            revised = revised.map { $0.withID($0.turnID, isFinal: true) }
            nextAnchor = end
        }
        return try await save(STTResult(turns: revised, speechModelUsed: result.speechModelUsed),
                              track: track, end: end, anchor: max(anchor, nextAnchor))
    }

    private static func byteOffset(_ seconds: Double) -> Int {
        Int((seconds * Double(WavChunkWriter.sampleRate)).rounded()) * 2
    }

    private func save(_ result: STTResult, track: AudioTrack, end: Int, anchor: Int? = nil) async throws
        -> [TranscriptTurn] {
        try await store.recordSpeechModel(result.speechModelUsed, for: meeting.meetingID)
        let saved = try await store.replaceLiveTurns(result.turns, on: track, in: meeting.meetingID, dictionary: dictionary)
        // The journal is durable now. Advance even if publishing the derived manifest failed.
        offsets[track] = end
        tailAnchors[track] = anchor
        pendingCloud[track] = nil
        if let error = saved.manifestError { throw error }
        return saved.turns
    }

    private func transcribe(_ pcm: Data, from offset: Int, track: AudioTrack, directory: URL) async throws -> STTResult {
        let result: STTResult
        if !dispatcher.isCloud,
           let direct = try await dispatcher.transcribe(
               pcm16kSamples: Self.pcm16ToFloatSamples(pcm),
               track: track,
               captureMode: meeting.captureMode,
               privacyMode: meeting.privacyMode
           ) {
            result = direct
        } else if dispatcher.isCloud,
                  let direct = try await dispatcher.transcribe(
                      wavData: WavChunkWriter.header(dataBytes: UInt32(pcm.count)) + pcm,
                      track: track,
                      captureMode: meeting.captureMode,
                      privacyMode: meeting.privacyMode
                  ) {
            result = direct
        } else {
            let url = directory.appendingPathComponent(".stt-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try DurableFile.writeEphemeral(url, bytes: WavChunkWriter.header(dataBytes: UInt32(pcm.count)) + pcm)
            result = try await dispatcher.transcribe(wavURL: url, track: track, captureMode: meeting.captureMode,
                                                     privacyMode: meeting.privacyMode)
        }
        let start = Double(offset) / Double(Self.bytesPerSecond)
        let shifted = result.turns.map { turn in
            TranscriptTurn(
                turnID: turn.turnID, startSec: turn.startSec + start, endSec: turn.endSec + start, track: turn.track,
                speaker: turn.speaker, speakerSource: turn.speakerSource, text: turn.text,
                speakerCluster: meeting.captureMode.needsDiarization(on: track)
                    ? "\(track.rawValue):live:\(start):\(turn.speaker)" : "mic:me",
                words: turn.words?.map {
                    TranscriptWord(startSec: $0.startSec + start, endSec: $0.endSec + start, text: $0.text)
                }
            )
        }
        return STTResult(turns: shifted, speechModelUsed: result.speechModelUsed)
    }

    private static func pcm16ToFloatSamples(_ pcm: Data) -> [Float] {
        let sampleCount = pcm.count / 2
        guard sampleCount > 0 else { return [] }
        return pcm.withUnsafeBytes { bytes in
            var samples = [Float](repeating: 0, count: sampleCount)
            for index in 0..<sampleCount {
                let sample = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                samples[index] = Float(sample) / 32_768.0
            }
            return samples
        }
    }
}
