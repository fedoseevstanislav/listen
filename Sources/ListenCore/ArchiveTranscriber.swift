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
        let frameCount = (cut + bytesPerFrame - 1) / bytesPerFrame
        guard let compacted = SpeechCompactor.compact(
            pcm: pcm,
            energies: energies,
            frameCount: frameCount,
            threshold: threshold,
            cut: cut,
            baseOffsetBytes: offset
        ) else {
            offsets[track] = end
            return []
        }
        try Task.checkCancellation()
        // Finish an in-flight upload when Stop cancels the recording loop.
        let result = try await Task {
            try await transcribe(compacted.pcm, segments: compacted.segments, track: track, directory: directory)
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

    private func transcribe(
        _ pcm: Data,
        from offset: Int,
        track: AudioTrack,
        directory: URL
    ) async throws -> STTResult {
        let startSec = Double(offset) / Double(Self.bytesPerSecond)
        let durationSec = Double(pcm.count) / Double(Self.bytesPerSecond)
        let segment = SpeechCompactor.Segment(compactStartSec: 0, originalStartSec: startSec, durationSec: durationSec)
        return try await transcribe(pcm, segments: [segment], track: track, directory: directory)
    }

    private func transcribe(
        _ pcm: Data,
        segments: [SpeechCompactor.Segment],
        track: AudioTrack,
        directory: URL
    ) async throws -> STTResult {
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
        let remapped = SpeechCompactor.remapTurns(
            result.turns,
            segments: segments,
            track: track,
            needsDiarization: meeting.captureMode.needsDiarization(on: track)
        )
        return STTResult(turns: remapped, speechModelUsed: result.speechModelUsed)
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

/// Removes interior silence runs (`> 1.5 s`) from cloud STT chunks while keeping natural padding
/// around every speech island and mapping returned word/turn timestamps back to original offsets.
public enum SpeechCompactor {
    public struct Segment: Equatable, Sendable {
        public let compactStartSec: Double
        public let originalStartSec: Double
        public let durationSec: Double

        public init(compactStartSec: Double, originalStartSec: Double, durationSec: Double) {
            self.compactStartSec = compactStartSec
            self.originalStartSec = originalStartSec
            self.durationSec = durationSec
        }
    }

    public struct Compacted: Equatable, Sendable {
        public let pcm: Data
        public let segments: [Segment]
    }

    static let maxBridgeGapFrames = 75   // 1.50 s
    static let paddingFrames = 15        // 0.30 s
    static let minVoicedFrames = 5       // 0.10 s

    public static func compact(
        pcm: Data,
        energies: [Double],
        frameCount: Int,
        threshold: Double,
        cut: Int,
        baseOffsetBytes: Int
    ) -> Compacted? {
        let bytesPerFrame = EnergyVAD.frameSamples * 2
        let boundedCut = min(cut, pcm.count) & ~1
        let fullFrameCount = min(energies.count, boundedCut / bytesPerFrame)
        let boundedFrames = min(energies.count, frameCount)
        guard boundedFrames > 0, boundedCut > 0 else { return nil }

        // Single pass: count voiced full frames for the chunk-level VAD gate and group every voiced
        // frame into islands bridging gaps <= maxBridgeGapFrames (1.5s) so short isolated speech
        // islands are never discarded once the chunk passes the sustained-speech gate.
        var totalFullVoiced = 0
        var islands: [(start: Int, end: Int)] = []
        var frame = 0
        while frame < boundedFrames {
            guard energies[frame] > threshold else {
                frame += 1
                continue
            }
            let runStart = frame
            while frame < boundedFrames && energies[frame] > threshold {
                if frame < fullFrameCount { totalFullVoiced += 1 }
                frame += 1
            }
            let runEnd = frame // exclusive
            if let last = islands.last, runStart - last.end <= maxBridgeGapFrames {
                islands[islands.count - 1].end = runEnd
            } else {
                islands.append((start: runStart, end: runEnd))
            }
        }
        guard totalFullVoiced >= minVoicedFrames, !islands.isEmpty else { return nil }

        // Pad each island by +/- 15 frames (0.30s), clamp to [0, boundedCut], and merge overlapping/touching byte ranges.
        var byteRanges: [Range<Int>] = []
        byteRanges.reserveCapacity(islands.count)
        for island in islands {
            let startByte = max(0, island.start - paddingFrames) * bytesPerFrame
            let endByte = min(boundedCut, (island.end + paddingFrames) * bytesPerFrame) & ~1
            guard endByte > startByte else { continue }
            if let prev = byteRanges.last, startByte <= prev.upperBound {
                byteRanges[byteRanges.count - 1] = prev.lowerBound..<max(prev.upperBound, endByte)
            } else {
                byteRanges.append(startByte..<endByte)
            }
        }
        guard !byteRanges.isEmpty else { return nil }

        let bytesPerSec = Double(FlushedWAV.bytesPerSecond)
        // Fast path: unchanged full buffer reuses the original PCM buffer without copying PCM bytes.
        if byteRanges.count == 1, let single = byteRanges.first,
           single.lowerBound == 0, single.upperBound == pcm.count {
            return Compacted(
                pcm: pcm,
                segments: [Segment(
                    compactStartSec: 0,
                    originalStartSec: Double(baseOffsetBytes) / bytesPerSec,
                    durationSec: Double(pcm.count) / bytesPerSec
                )]
            )
        }

        let totalBytes = byteRanges.reduce(0) { $0 + $1.count }
        var compactedPCM = Data(capacity: totalBytes)
        var segments: [Segment] = []
        segments.reserveCapacity(byteRanges.count)
        let pcmBase = pcm.startIndex
        var compactBytes = 0
        for range in byteRanges {
            compactedPCM.append(pcm[(pcmBase + range.lowerBound)..<(pcmBase + range.upperBound)])
            segments.append(Segment(
                compactStartSec: Double(compactBytes) / bytesPerSec,
                originalStartSec: Double(baseOffsetBytes + range.lowerBound) / bytesPerSec,
                durationSec: Double(range.count) / bytesPerSec
            ))
            compactBytes += range.count
        }
        return Compacted(pcm: compactedPCM, segments: segments)
    }

    public static func remapTimestamp(
        _ compactSec: Double,
        segments: [Segment],
        isEnd: Bool = false
    ) -> (time: Double, segmentIndex: Int) {
        guard !segments.isEmpty else { return (compactSec, 0) }
        if compactSec <= segments[0].compactStartSec {
            return (segments[0].originalStartSec, 0)
        }
        for (index, seg) in segments.enumerated() {
            // Use the next segment's compactStartSec as the canonical interior boundary to avoid
            // floating-point drift from `compactStartSec + durationSec`.
            let segEnd = (index + 1 < segments.count)
                ? segments[index + 1].compactStartSec
                : (seg.compactStartSec + seg.durationSec)
            let matchesSegment = isEnd ? (compactSec <= segEnd) : (compactSec < segEnd)
            if matchesSegment || index == segments.count - 1 {
                let offset = min(max(0, compactSec - seg.compactStartSec), seg.durationSec)
                return (seg.originalStartSec + offset, index)
            }
        }
        let last = segments[segments.count - 1]
        return (last.originalStartSec + last.durationSec, segments.count - 1)
    }

    static func remapTurns(
        _ turns: [TranscriptTurn],
        segments: [Segment],
        track: AudioTrack,
        needsDiarization: Bool
    ) -> [TranscriptTurn] {
        guard let firstSeg = segments.first else { return turns }
        var usedIDs = Set<String>()
        usedIDs.reserveCapacity(turns.count)
        for turn in turns { usedIDs.insert(turn.turnID) }

        func nextSplitID(base: String, partIndex: Int) -> String {
            guard partIndex > 0 else { return base }
            var suffix = partIndex
            var candidate = "\(base)#s\(suffix)"
            while !usedIDs.insert(candidate).inserted {
                suffix += 1
                candidate = "\(base)#s\(suffix)"
            }
            return candidate
        }

        var output: [TranscriptTurn] = []
        output.reserveCapacity(turns.count)

        for turn in turns {
            let cluster = needsDiarization
                ? "\(track.rawValue):live:\(firstSeg.originalStartSec):\(turn.speaker)"
                : "mic:me"
            if let words = turn.words, !words.isEmpty {
                var remappedWords: [(word: TranscriptWord, segIdx: Int)] = []
                remappedWords.reserveCapacity(words.count)
                for w in words {
                    let mappedStart = remapTimestamp(w.startSec, segments: segments, isEnd: false)
                    let startSec = mappedStart.time
                    let endSec: Double
                    if w.endSec <= w.startSec {
                        endSec = startSec
                    } else {
                        let mappedEnd = remapTimestamp(w.endSec, segments: segments, isEnd: true)
                        if mappedEnd.segmentIndex == mappedStart.segmentIndex {
                            endSec = max(startSec, mappedEnd.time)
                        } else if mappedEnd.segmentIndex > mappedStart.segmentIndex {
                            endSec = max(startSec, segments[mappedStart.segmentIndex].originalStartSec
                                         + segments[mappedStart.segmentIndex].durationSec)
                        } else {
                            endSec = startSec
                        }
                    }
                    remappedWords.append((TranscriptWord(startSec: startSec, endSec: endSec, text: w.text),
                                          mappedStart.segmentIndex))
                }
                // Split any turn whose words crossed a spliced interior-silence gap so turn spans never bridge silence.
                var sliceStart = 0
                var partIndex = 0
                while sliceStart < remappedWords.count {
                    var sliceEnd = sliceStart + 1
                    while sliceEnd < remappedWords.count
                        && remappedWords[sliceEnd].segIdx == remappedWords[sliceStart].segIdx {
                        sliceEnd += 1
                    }
                    let sliceWords = remappedWords[sliceStart..<sliceEnd].map(\.word)
                    let id = nextSplitID(base: turn.turnID, partIndex: partIndex)
                    let text = (sliceStart == 0 && sliceEnd == remappedWords.count)
                        ? turn.text
                        : TranscriptTextFormatter.normalize(sliceWords.map(\.text).joined(separator: " "))
                    let partStart = sliceWords.reduce(sliceWords[0].startSec) { min($0, $1.startSec) }
                    let partEnd = max(partStart, sliceWords.reduce(sliceWords[0].endSec) { max($0, $1.endSec) })
                    output.append(TranscriptTurn(
                        turnID: id, isFinal: turn.isFinal, startSec: partStart, endSec: partEnd,
                        track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource,
                        text: text, speakerCluster: cluster, words: sliceWords
                    ))
                    partIndex += 1
                    sliceStart = sliceEnd
                }
            } else {
                let mappedStart = remapTimestamp(turn.startSec, segments: segments, isEnd: false)
                if turn.endSec <= turn.startSec {
                    output.append(TranscriptTurn(
                        turnID: turn.turnID, isFinal: turn.isFinal,
                        startSec: mappedStart.time, endSec: mappedStart.time,
                        track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource,
                        text: turn.text, speakerCluster: cluster, words: nil
                    ))
                } else {
                    let mappedEnd = remapTimestamp(turn.endSec, segments: segments, isEnd: true)
                    if mappedStart.segmentIndex == mappedEnd.segmentIndex {
                        let startSec = mappedStart.time
                        let endSec = max(startSec, mappedEnd.time)
                        output.append(TranscriptTurn(
                            turnID: turn.turnID, isFinal: turn.isFinal, startSec: startSec, endSec: endSec,
                            track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource,
                            text: turn.text, speakerCluster: cluster, words: nil
                        ))
                    } else if mappedEnd.segmentIndex < mappedStart.segmentIndex {
                        output.append(TranscriptTurn(
                            turnID: turn.turnID, isFinal: turn.isFinal,
                            startSec: mappedStart.time, endSec: mappedStart.time,
                            track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource,
                            text: turn.text, speakerCluster: cluster, words: nil
                        ))
                    } else {
                        // Wordless turn crossed one or more spliced gaps: split across overlapping segments
                        // so no turn bridges removed silence.
                        let overlaps: [(segIndex: Int, origStart: Double, origEnd: Double, duration: Double)] =
                            (mappedStart.segmentIndex...mappedEnd.segmentIndex).compactMap { i in
                            let seg = segments[i]
                            let segEnd = (i + 1 < segments.count)
                                ? segments[i + 1].compactStartSec
                                : (seg.compactStartSec + seg.durationSec)
                            let cStart = max(turn.startSec, seg.compactStartSec)
                            let cEnd = min(turn.endSec, segEnd)
                            let dur = cEnd - cStart
                            guard dur > 0 else { return nil }
                            let oStart = seg.originalStartSec + min(max(0, cStart - seg.compactStartSec), seg.durationSec)
                            let oEnd = seg.originalStartSec + min(max(0, cEnd - seg.compactStartSec), seg.durationSec)
                            return (segIndex: i, origStart: oStart, origEnd: max(oStart, oEnd), duration: dur)
                        }
                        let tokens = turn.text.split(whereSeparator: \.isWhitespace).map(String.init)
                        if overlaps.count <= 1 || tokens.count <= 1 {
                            let chosen = overlaps.max(by: { $0.duration < $1.duration })
                            let startSec = chosen?.origStart ?? mappedStart.time
                            let endSec = chosen?.origEnd ?? mappedStart.time
                            output.append(TranscriptTurn(
                                turnID: turn.turnID, isFinal: turn.isFinal, startSec: startSec, endSec: endSec,
                                track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource,
                                text: turn.text, speakerCluster: cluster, words: nil
                            ))
                        } else {
                            // When fewer tokens exist than overlapping segments, pick the most representative
                            // overlaps by duration while preserving chronological order.
                            let targetOverlaps: [(segIndex: Int, origStart: Double, origEnd: Double, duration: Double)]
                            if tokens.count < overlaps.count {
                                targetOverlaps = overlaps
                                    .sorted { lhs, rhs in
                                        lhs.duration != rhs.duration ? lhs.duration > rhs.duration : lhs.segIndex < rhs.segIndex
                                    }
                                    .prefix(tokens.count)
                                    .sorted { $0.segIndex < $1.segIndex }
                            } else {
                                targetOverlaps = overlaps
                            }
                            let totalDuration = targetOverlaps.reduce(0.0) { $0 + $1.duration }
                            var tokenCursor = 0
                            var partIndex = 0
                            for (idx, ov) in targetOverlaps.enumerated() {
                                guard tokenCursor < tokens.count else { break }
                                let remainingTokens = tokens.count - tokenCursor
                                let remainingSegs = targetOverlaps.count - idx
                                let count: Int
                                if idx == targetOverlaps.count - 1 {
                                    count = remainingTokens
                                } else {
                                    let proportional = Int((Double(tokens.count) * (ov.duration / totalDuration)).rounded())
                                    let maxAllowed = remainingTokens - max(0, remainingSegs - 1)
                                    count = min(max(1, proportional), max(1, maxAllowed))
                                }
                                let pieceText = TranscriptTextFormatter.normalize(
                                    tokens[tokenCursor..<(tokenCursor + count)].joined(separator: " ")
                                )
                                tokenCursor += count
                                output.append(TranscriptTurn(
                                    turnID: nextSplitID(base: turn.turnID, partIndex: partIndex),
                                    isFinal: turn.isFinal, startSec: ov.origStart, endSec: ov.origEnd,
                                    track: turn.track, speaker: turn.speaker, speakerSource: turn.speakerSource,
                                    text: pieceText, speakerCluster: cluster, words: nil
                                ))
                                partIndex += 1
                            }
                        }
                    }
                }
            }
        }
        return output
    }
}
