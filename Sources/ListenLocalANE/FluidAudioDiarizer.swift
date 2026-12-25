import AVFoundation
import CoreML
import FluidAudio
import Foundation
import ListenCore

public actor FluidAudioDiarizer: IncrementalDiarizationProvider {
    private struct SessionKey: Hashable {
        let meetingID: MeetingID
        let track: AudioTrack
    }

    private let cachedModelsOnly: Bool
    private let idleEvictionDelay: Duration
    private var manager: PreparedManager?
    private var liveSessions: [SessionKey: LiveDiarizationSession] = [:]
    private var processing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var idleEvictionTask: Task<Void, Never>?
    private var evictionGeneration: UInt64 = 0

    public init(cachedModelsOnly: Bool = false, idleEvictionDelay: Duration = .seconds(180)) {
        self.cachedModelsOnly = cachedModelsOnly
        self.idleEvictionDelay = idleEvictionDelay
    }

    deinit {
        idleEvictionTask?.cancel()
    }

    private static let chunkedFinalThresholdSec: Double = 180.0
    private static let chunkedFinalWindowSec: Double = 180.0
    private static let chunkedFinalOverlapSec: Double = 10.0

    public func diarize(wavURL: URL, track: AudioTrack) async throws -> ListenCore.DiarizationResult {
        try await withExclusiveAccess {
            try Task.checkCancellation()
            if let wav = try? FlushedWAV(wavURL) {
                let durationSec = Double(wav.byteCount) / Double(FlushedWAV.bytesPerSecond)
                guard durationSec > 0 else { return .init(segments: []) }
                if durationSec > Self.chunkedFinalThresholdSec {
                    return try await diarizeChunkedFlushedWAV(wav, durationSec: durationSec)
                }
                let samples = try wav.readSamples(fromSec: 0, toSec: durationSec)
                guard !samples.isEmpty else { return .init(segments: []) }
                return try await diarizeSamples(samples)
            }
            let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
            guard !samples.isEmpty else { return .init(segments: []) }
            return try await diarizeSamples(samples)
        }
    }

    private func diarizeChunkedFlushedWAV(_ wav: FlushedWAV, durationSec: Double) async throws
        -> ListenCore.DiarizationResult {
        var session = LiveDiarizationSession(
            startingAt: 0,
            config: .init(overlapSec: Self.chunkedFinalOverlapSec, maxWindowSec: Self.chunkedFinalWindowSec)
        )
        let windows = LiveDiarizationSession.planChunkedArchiveWindows(
            durationSec: durationSec,
            windowSec: Self.chunkedFinalWindowSec,
            overlapSec: Self.chunkedFinalOverlapSec
        )
        for window in windows {
            try Task.checkCancellation()
            let samples = try wav.readSamples(fromSec: window.windowStartSec, toSec: window.windowEndSec)
            let chunkResult: ListenCore.DiarizationResult = samples.isEmpty
                ? .init(segments: [])
                : try await diarizeSamples(samples, includeStitchEmbeddings: true)
            _ = session.ingest(window: window, chunkResult: chunkResult)
        }
        let stitched = session.currentResult()
        return ListenCore.DiarizationResult(
            segments: stitched.segments,
            clusterEmbeddings: stitched.clusterEmbeddings,
            stitchEmbeddings: nil,
            coveredUntilSec: nil
        )
    }

    public func diarizeLiveChunk(
        meetingID: MeetingID,
        track: AudioTrack,
        availableDurationSec: Double,
        turnRanges: [(startSec: Double, endSec: Double)],
        startingAt: Double?,
        readSamples: @Sendable (Double, Double) throws -> [Float]
    ) async throws -> LiveDiarizationUpdate {
        try await withExclusiveAccess {
            let key = SessionKey(meetingID: meetingID, track: track)
            var session = liveSessions.removeValue(forKey: key) ?? LiveDiarizationSession(startingAt: startingAt ?? 0)
            defer { liveSessions[key] = session }
            let maxWindowsPerPass = 4
            var windowsProcessed = 0
            var hasPending = false

            while windowsProcessed < maxWindowsPerPass {
                try Task.checkCancellation()
                let plan = session.planNextWindow(availableDurationSec: availableDurationSec, turnRanges: turnRanges)
                hasPending = plan.hasPendingAudio
                guard let window = plan.window else { break }

                let samples = try readSamples(window.windowStartSec, window.windowEndSec)
                let chunkResult = samples.isEmpty ? ListenCore.DiarizationResult(segments: [])
                    : try await diarizeSamples(samples, includeStitchEmbeddings: true)
                _ = session.ingest(window: window, chunkResult: chunkResult)
                windowsProcessed += 1
            }

            if windowsProcessed == maxWindowsPerPass {
                let remaining = session.planNextWindow(availableDurationSec: availableDurationSec,
                                                       turnRanges: turnRanges)
                hasPending = remaining.hasPendingAudio
            }
            let result = session.hasProcessedChunk ? session.currentResult() : nil
            return LiveDiarizationUpdate(result: result, hasPendingAudio: hasPending)
        }
    }

    public func endLiveSession(meetingID: MeetingID) async {
        await withExclusiveAccess {
            liveSessions = liveSessions.filter { $0.key.meetingID != meetingID }
        }
    }

    private func withExclusiveAccess<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        // An actor can reenter while Core ML is running. Keep each pass exclusive.
        evictionGeneration &+= 1
        idleEvictionTask?.cancel()
        idleEvictionTask = nil
        if processing {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            processing = true
        }
        defer {
            if waiters.isEmpty {
                processing = false
                scheduleIdleEvictionIfNeeded()
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    private func scheduleIdleEvictionIfNeeded() {
        guard !processing, liveSessions.isEmpty, manager != nil else { return }
        evictionGeneration &+= 1
        let generation = evictionGeneration
        let delay = idleEvictionDelay
        let tolerance: Duration = delay >= .seconds(30) ? .seconds(15) : .milliseconds(10)
        idleEvictionTask = Task { [weak self] in
            do { try await Task.sleep(for: delay, tolerance: tolerance) } catch { return }
            await self?.evictIdleModels(generation: generation)
        }
    }

    private func evictIdleModels(generation: UInt64) {
        guard generation == evictionGeneration, !Task.isCancelled,
              !processing, waiters.isEmpty, liveSessions.isEmpty else { return }
        manager = nil
        idleEvictionTask = nil
    }

    /// Extracts a normalized WeSpeaker 256-d voiceprint embedding from an archived WAV file or time clip,
    /// reusing the same `OfflineDiarizerManager` already loaded for diarization (zero duplicate models).
    public func extractEmbedding(
        from wavURL: URL,
        startSec: Double? = nil,
        endSec: Double? = nil
    ) async throws -> (vector: [Float], durationSec: Double) {
        try await withExclusiveAccess {
            try Task.checkCancellation()
            let sampleRate = 16_000.0
            let maximumSeconds = AudioClipRange.maxEmbeddingDurationSec
            let converter = AudioConverter(sampleRate: sampleRate)
            let file = try AVAudioFile(forReading: wavURL)
            let sourceRate = file.processingFormat.sampleRate
            let frameLimit = AVAudioFramePosition(sourceRate * maximumSeconds)
            let samples: [Float]
            if startSec != nil || endSec != nil {
                let duration = Double(file.length) / sourceRate
                let clip = try AudioClipRange(startSec: startSec ?? 0, endSec: endSec ?? duration,
                                              totalDurationSec: duration)
                guard let frames = clip.embeddingFrames(sampleRate: sourceRate) else {
                    throw VoiceprintStoreError.insufficientSpeech
                }
                samples = try converter.resampleBuffer(
                    Self.readFrames(in: file, offset: frames.offset, count: frames.count)
                )
            } else if file.length > frameLimit {
                samples = try converter.resampleBuffer(Self.readFrames(in: file, offset: 0, count: frameLimit))
            } else {
                samples = try converter.resampleAudioFile(wavURL)
            }
            let sampleCount = min(samples.count, Int(sampleRate * maximumSeconds))
            let durationSec = Double(sampleCount) / sampleRate
            guard durationSec >= VoiceprintStore.minSpeechDuration else {
                throw VoiceprintStoreError.insufficientSpeech
            }
            try Task.checkCancellation()
            let slice = sampleCount == samples.count ? samples : Array(samples.prefix(sampleCount))
            let spans = Self.splitClipSpans(durationSec: durationSec)
            let prepared = try await loadManager()
            let rawVectors = try await prepared.embedSpans(samples: slice, spans: spans)
            guard let vector = Self.meanNormalized(rawVectors) else {
                throw VoiceprintStoreError.invalidVector
            }
            return (vector, durationSec)
        }
    }

    private func diarizeSamples(_ samples: [Float], includeStitchEmbeddings: Bool = false) async throws
        -> ListenCore.DiarizationResult {
        let prepared = try await loadManager()
        try Task.checkCancellation()
        let output = try await prepared.process(samples: samples)
        let segments = output.segments
        var embeddings: [String: ListenCore.DiarizationResult.Embedding] = [:]
        var stitchEmbeddings: [String: ListenCore.DiarizationResult.Embedding] = [:]
        let minimumFrames = Int(16_000 * VoiceprintStore.minSpeechDuration)
        let maximumConcatFrames = 160_000
        let audioDuration = Double(samples.count) / 16_000
        for (label, spans) in Dictionary(grouping: segments, by: \.clusterLabel) {
            try Task.checkCancellation()
            var previousEnd = 0
            var speechFrames = 0
            let orderedSpans = spans.sorted(by: { $0.startSec < $1.startSec })
            for span in orderedSpans {
                let start = max(previousEnd, Int(min(audioDuration, span.startSec) * 16_000))
                let end = min(samples.count, Int(min(audioDuration, span.endSec) * 16_000))
                guard end > start else { continue }
                speechFrames += end - start
                previousEnd = end
            }
            let speechSec = Double(speechFrames) / 16_000
            let diarizerVector = output.speakerDatabase[label].flatMap(VoiceprintStore.normalized)
            if includeStitchEmbeddings, speechFrames >= minimumFrames, let ws = diarizerVector {
                stitchEmbeddings[label] = (ws, speechSec)
            }
            guard speechFrames >= minimumFrames else { continue }

            let cleanIntervals = Self.cleanIntervals(
                for: label,
                allSegments: segments,
                audioDuration: audioDuration
            )
            // Fall back to raw intervals only when clean coverage is strictly zero (100% overlapped),
            // never reintroducing crosstalk into either span or concatenated embeddings on partial overlap.
            let embeddingIntervals: [(start: Double, end: Double)] = !cleanIntervals.isEmpty
                ? cleanIntervals
                : orderedSpans.compactMap { span in
                    let s = max(0, min(audioDuration, span.startSec))
                    let e = max(0, min(audioDuration, span.endSec))
                    return e > s ? (s, e) : nil
                }
            let representativeSpans = Self.selectRepresentativeSpans(from: embeddingIntervals)
            let resolvedVector: [Float]?
            if !representativeSpans.isEmpty,
               let spanVectors = try? await prepared.embedSpans(samples: samples, spans: representativeSpans),
               let averaged = Self.meanNormalized(spanVectors) {
                resolvedVector = averaged
            } else if let ws = diarizerVector {
                resolvedVector = ws
            } else {
                let cleanClip = Self.concatenateSamples(from: embeddingIntervals, in: samples,
                                                        maximumFrames: maximumConcatFrames)
                if cleanClip.count >= minimumFrames {
                    let concatDur = Double(cleanClip.count) / 16_000
                    let spanVectors = try? await prepared.embedSpans(samples: cleanClip,
                                                                     spans: [0..<min(10.0, concatDur)])
                    resolvedVector = spanVectors.flatMap(Self.meanNormalized)
                } else {
                    resolvedVector = nil
                }
            }
            if let vector = resolvedVector {
                embeddings[label] = (vector, speechSec)
            }
        }
        return .init(segments: segments, clusterEmbeddings: embeddings,
                     stitchEmbeddings: includeStitchEmbeddings ? stitchEmbeddings : nil)
    }

    /// Returns all non-overlapping time intervals for `label` after subtracting intervals where any
    /// other speaker is active.
    private static func cleanIntervals(
        for label: String,
        allSegments: [ListenCore.DiarizedSegment],
        audioDuration: Double
    ) -> [(start: Double, end: Double)] {
        let ownSpans = allSegments.compactMap { seg -> (start: Double, end: Double)? in
            guard seg.clusterLabel == label else { return nil }
            let s = max(0, min(audioDuration, seg.startSec))
            let e = max(0, min(audioDuration, seg.endSec))
            return e > s ? (s, e) : nil
        }.sorted { $0.start < $1.start }
        let otherSpans = allSegments.compactMap { seg -> (start: Double, end: Double)? in
            guard seg.clusterLabel != label else { return nil }
            let s = max(0, min(audioDuration, seg.startSec))
            let e = max(0, min(audioDuration, seg.endSec))
            return e > s ? (s, e) : nil
        }.sorted { $0.start < $1.start }

        var clean: [(start: Double, end: Double)] = []
        for span in ownSpans {
            var pieces: [(Double, Double)] = [(span.start, span.end)]
            for other in otherSpans {
                if other.start >= span.end { break }
                if other.end <= span.start { continue }
                var nextPieces: [(Double, Double)] = []
                for (a, b) in pieces {
                    if other.end <= a || other.start >= b {
                        nextPieces.append((a, b))
                    } else {
                        if other.start > a { nextPieces.append((a, other.start)) }
                        if other.end < b { nextPieces.append((other.end, b)) }
                    }
                }
                pieces = nextPieces
                if pieces.isEmpty { break }
            }
            for (a, b) in pieces where b > a {
                clean.append((a, b))
            }
        }
        return clean
    }

    private static func concatenateSamples(
        from intervals: [(start: Double, end: Double)],
        in samples: [Float],
        maximumFrames: Int
    ) -> [Float] {
        var clip: [Float] = []
        var previousEnd = 0
        for (startSec, endSec) in intervals.sorted(by: { $0.start < $1.start }) {
            let start = max(previousEnd, Int(startSec * 16_000))
            let end = min(samples.count, Int(endSec * 16_000))
            guard end > start else { continue }
            let clipEnd = min(end, start + maximumFrames - clip.count)
            if clipEnd > start { clip.append(contentsOf: samples[start..<clipEnd]) }
            previousEnd = end
            if clip.count >= maximumFrames { break }
        }
        return clip
    }

    /// Selects up to 3 longest spans (>= 2 s, capped at 10 s each) spread across earliest, midpoint,
    /// and latest positions for temporal separation.
    private static func selectRepresentativeSpans(
        from intervals: [(start: Double, end: Double)]
    ) -> [Range<TimeInterval>] {
        let candidates = intervals.filter { $0.end - $0.start >= VoiceprintStore.minSpeechDuration }
        guard !candidates.isEmpty else { return [] }

        let topLongest = candidates.sorted { ($0.end - $0.start) > ($1.end - $1.start) }.prefix(12)
        let chronological = topLongest.sorted { $0.start < $1.start }
        let picks: [(start: Double, end: Double)]
        if chronological.count <= 3 {
            picks = chronological
        } else {
            // Pick earliest, latest, and the candidate closest to the midpoint between them for temporal spread.
            let first = chronological[0]
            let last = chronological[chronological.count - 1]
            let midTarget = 0.5 * (first.start + last.start)
            let middle = chronological.dropFirst().dropLast().min {
                abs($0.start - midTarget) < abs($1.start - midTarget)
            } ?? chronological[chronological.count / 2]
            picks = [first, middle, last]
        }
        return picks.map { span in
            let dur = min(10.0, span.end - span.start)
            return span.start..<(span.start + dur)
        }
    }

    private static func splitClipSpans(durationSec: Double) -> [Range<TimeInterval>] {
        guard durationSec > 10.0 else { return [0..<durationSec] }
        var spans: [Range<TimeInterval>] = []
        var offset = 0.0
        while offset < durationSec, spans.count < 3 {
            let end = min(durationSec, offset + 10.0)
            if end - offset >= VoiceprintStore.minSpeechDuration {
                spans.append(offset..<end)
            }
            offset = end
        }
        return spans.isEmpty ? [0..<min(10.0, durationSec)] : spans
    }

    private static func meanNormalized(_ vectors: [[Float]]) -> [Float]? {
        var sum = [Double](repeating: 0, count: VoiceprintStore.dim)
        var count = 0
        for raw in vectors {
            guard let unit = VoiceprintStore.normalized(raw) else { continue }
            for i in unit.indices { sum[i] += Double(unit[i]) }
            count += 1
        }
        guard count > 0 else { return nil }
        return VoiceprintStore.normalized(sum.map(Float.init))
    }

    private static func readFrames(in file: AVAudioFile, offset: AVAudioFramePosition,
                                   count: AVAudioFramePosition) throws -> AVAudioPCMBuffer {
        guard offset < file.length, let count = AVAudioFrameCount(exactly: min(count, file.length - offset)),
              count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
            throw CocoaError(.fileReadUnknown)
        }
        file.framePosition = offset
        try file.read(into: buffer, frameCount: count)
        return buffer
    }

    private func loadManager() async throws -> PreparedManager {
        if let manager { return manager }
        let loaded = try await PreparedManager.load(cachedModelsOnly: cachedModelsOnly)
        manager = loaded
        return loaded
    }

    // The manager stays private to the provider, which serializes every call.
    private struct PreparedManager: @unchecked Sendable {
        let manager: OfflineDiarizerManager

        static func load(cachedModelsOnly: Bool) async throws -> Self {
            let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
            if cachedModelsOnly {
                manager.initialize(models: try FluidAudioDiarizer.loadCachedModels())
            } else {
                try await manager.prepareModels(configuration: MLModelConfigurationUtils.defaultConfiguration())
            }
            return Self(manager: manager)
        }

        func process(samples: [Float]) async throws
            -> (segments: [ListenCore.DiarizedSegment], speakerDatabase: [String: [Float]]) {
            do {
                let result = try await manager.process(audio: samples)
                let segs = result.segments.compactMap { segment -> ListenCore.DiarizedSegment? in
                    let start = Double(segment.startTimeSeconds)
                    let end = Double(segment.endTimeSeconds)
                    guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
                    return .init(startSec: start, endSec: end, clusterLabel: segment.speakerId)
                }
                return (segs, result.speakerDatabase ?? [:])
            } catch OfflineDiarizationError.noSpeechDetected {
                return ([], [:])
            }
        }

        func embedSpans(samples: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] {
            let source = ArrayAudioSampleSource(samples: samples)
            return try await manager.embedSpans(audioSource: source, spans: spans)
        }
    }

    static func loadCachedModels() throws -> OfflineDiarizerModels {
        struct Parameters: Decodable {
            struct Tensor: Decodable {
                let data: String
                enum CodingKeys: String, CodingKey { case data = "data_base64" }
            }
            let tensors: [String: Tensor]
        }
        typealias Names = ModelNames.OfflineDiarizer
        let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .diarizer)
        let data = try Data(contentsOf: directory.appendingPathComponent(Names.pldaParameters))
        let parameters = try JSONDecoder().decode(Parameters.self, from: data)
        guard let psi = parameters.tensors["psi"],
              let bytes = Data(base64Encoded: psi.data, options: .ignoreUnknownCharacters),
              !bytes.isEmpty, bytes.count.isMultiple(of: 4) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let values = bytes.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count, by: 4).map { offset in
                let bits = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                return Double(Float(bitPattern: UInt32(littleEndian: bits)))
            }
        }
        func model(_ file: String, units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
            try MLModel(contentsOf: directory.appendingPathComponent(file),
                        configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: units))
        }
        return try OfflineDiarizerModels(segmentationModel: model(Names.segmentationPath),
            fbankModel: model(Names.fbankPath, units: .cpuOnly), embeddingModel: model(Names.embeddingPath),
            pldaRhoModel: model(Names.pldaRhoPath), pldaPsi: values, compilationDuration: 0)
    }
}
