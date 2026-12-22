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
    private var embedder: CampPlusEmbedder?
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

    public func diarize(wavURL: URL, track: AudioTrack) async throws -> ListenCore.DiarizationResult {
        try await withExclusiveAccess {
            try Task.checkCancellation()
            let samples: [Float]
            if let direct = try? WavChunkWriter.readFlushed16kMonoSamples(from: wavURL) {
                samples = direct
            } else {
                samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
            }
            guard !samples.isEmpty else { return .init(segments: []) }
            return try await diarizeSamples(samples)
        }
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
        guard !processing, liveSessions.isEmpty, manager != nil || embedder != nil else { return }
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
        embedder = nil
        idleEvictionTask = nil
    }

    private func diarizeSamples(_ samples: [Float], includeStitchEmbeddings: Bool = false) async throws
        -> ListenCore.DiarizationResult {
        let manager = try await loadManager()
        try Task.checkCancellation()
        let output = try await manager.process(samples: samples)
        let segments = output.segments
        var embeddings: [String: ListenCore.DiarizationResult.Embedding] = [:]
        var stitchEmbeddings: [String: ListenCore.DiarizationResult.Embedding] = [:]
        let minimumFrames = Int(16_000 * VoiceprintStore.minSpeechDuration)
        let maximumFrames = 160_000
        let audioDuration = Double(samples.count) / 16_000
        for (label, spans) in Dictionary(grouping: segments, by: \.clusterLabel) {
            try Task.checkCancellation()
            var clip: [Float] = []
            var previousEnd = 0
            var speechFrames = 0
            for span in spans.sorted(by: { $0.startSec < $1.startSec }) {
                let start = max(previousEnd, Int(min(audioDuration, span.startSec) * 16_000))
                let end = min(samples.count, Int(min(audioDuration, span.endSec) * 16_000))
                guard end > start else { continue }
                speechFrames += end - start
                let clipEnd = min(end, start + maximumFrames - clip.count)
                if clipEnd > start { clip.append(contentsOf: samples[start..<clipEnd]) }
                previousEnd = end
            }
            let speechSec = Double(speechFrames) / 16_000
            if includeStitchEmbeddings, speechFrames >= minimumFrames,
               let ws = output.speakerDatabase[label], !ws.isEmpty {
                stitchEmbeddings[label] = (ws, speechSec)
            }
            guard clip.count >= minimumFrames else { continue }
            guard let campPlus = try? await loadEmbedder() else {
                try Task.checkCancellation()
                continue
            }
            if let raw = try? await campPlus.embed(audio: clip), let vector = VoiceprintStore.normalized(raw) {
                embeddings[label] = (vector, speechSec)
            }
        }
        return .init(segments: segments, clusterEmbeddings: embeddings,
                     stitchEmbeddings: includeStitchEmbeddings ? stitchEmbeddings : nil)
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

    private func loadEmbedder() async throws -> CampPlusEmbedder {
        if let embedder { return embedder }
        let loaded = try await Self.loadCampPlusEmbedder(cachedModelsOnly: cachedModelsOnly)
        embedder = loaded
        return loaded
    }

    /// Loads CAM++ strictly on `.cpuOnly` to avoid MPSGraph dynamic-shape Metal buffer leaks.
    static func loadCampPlusEmbedder(cachedModelsOnly: Bool) async throws -> CampPlusEmbedder {
        let directory: URL
        if cachedModelsOnly {
            directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .campPlus)
        } else {
            directory = try await CampPlusModels.download()
        }
        return try loadCampPlusEmbedderCPU(from: directory)
    }

    static func loadCachedCampPlusEmbedder() throws -> CampPlusEmbedder {
        let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .campPlus)
        return try loadCampPlusEmbedderCPU(from: directory)
    }

    private static func loadCampPlusEmbedderCPU(from directory: URL) throws -> CampPlusEmbedder {
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        func loadModel(named name: String) throws -> MLModel {
            let compiled = directory.appendingPathComponent("\(name).mlmodelc")
            let pkg = directory.appendingPathComponent("\(name).mlpackage")
            let url: URL
            if FileManager.default.fileExists(atPath: compiled.path) {
                url = compiled
            } else if FileManager.default.fileExists(atPath: pkg.path) {
                url = try MLModel.compileModel(at: pkg)
            } else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try MLModel(contentsOf: url, configuration: cpu)
        }
        let preprocessor = try loadModel(named: ModelNames.CampPlus.preprocessor)
        let model = try loadModel(named: ModelNames.CampPlus.model)
        return CampPlusEmbedder(models: CampPlusModels(preprocessor: preprocessor, model: model))
    }
}
