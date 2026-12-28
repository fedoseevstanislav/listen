import CoreML
import FluidAudio
import Foundation
import ListenCore

public struct FluidAudioParakeetProvider: STTProvider {
    public let id = "fluidaudio-parakeet-ultra"
    public let isCloud = false

    private let manager: AsrManager
    private let vad: FluidAudioVAD?
    private let voiceprints: (any SpeakerVoiceprintMatching)?
    private let diarizeChunks: Bool
    private let cachedModelsOnly: Bool

    public init(voiceprints: (any SpeakerVoiceprintMatching)? = nil, diarizeChunks: Bool = true,
                cachedModelsOnly: Bool = false, skipVAD: Bool = false) async throws {
        self.diarizeChunks = diarizeChunks
        self.cachedModelsOnly = cachedModelsOnly
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        try Task.checkCancellation()
        // Model preparation may fetch weights. Audio is passed only to local inference.
        let models = if cachedModelsOnly {
            try AsrModels.loadLocal(from: AsrModels.defaultCacheDirectory(for: .ultra), version: .ultra,
                                    configuration: configuration, encoderComputeUnits: .cpuAndNeuralEngine)
        } else {
            try await AsrModels.downloadAndLoad(
                configuration: configuration, version: .ultra, encoderComputeUnits: .cpuAndNeuralEngine)
        }
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        try Task.checkCancellation()
        self.manager = manager
        self.vad = skipVAD ? nil : try await FluidAudioVAD(cachedModelsOnly: cachedModelsOnly)
        self.voiceprints = voiceprints
    }

    public func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                           privacyMode: Bool) async throws -> [TranscriptTurn] {
        guard captureMode.permits(track) else { throw STTError.unsupportedTrack }
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
        return try await transcribeSamples(samples, wavURL: wavURL, track: track, captureMode: captureMode)
    }

    public func transcription(pcm16kSamples: [Float], track: AudioTrack, captureMode: CaptureMode,
                              privacyMode: Bool) async throws -> STTResult? {
        // Voiceprint matching requires a WAV URL; fall back to file-backed transcription when configured.
        guard voiceprints == nil else { return nil }
        guard captureMode.permits(track) else { throw STTError.unsupportedTrack }
        let turns = try await transcribeSamples(pcm16kSamples, wavURL: nil, track: track, captureMode: captureMode)
        return STTResult(turns: turns)
    }

    private func transcribeSamples(_ samples: [Float], wavURL: URL?, track: AudioTrack,
                                   captureMode: CaptureMode) async throws -> [TranscriptTurn] {
        guard !samples.isEmpty else { return [] }
        if let vad {
            guard try await vad.detect(in: samples).contains(true) else { return [] }
        }
        var decoder = try TdtDecoderState(decoderLayers: AsrModelVersion.ultra.decoderLayers)
        let input = samples.count >= 4_800 ? samples : samples + [Float](repeating: 0, count: 4_800 - samples.count)
        let result = try await manager.transcribe(input, decoderState: &decoder)
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let duration = Double(samples.count) / 16_000
        let rawWords = buildWordTimings(from: result.tokenTimings ?? []).map {
            TranscriptWord(startSec: min(duration, $0.startTime), endSec: min(duration, $0.endTime), text: $0.word)
        }
        let words: [TranscriptWord]
        let text: String
        if !rawWords.isEmpty {
            words = FillerLoopFilter.filterWords(rawWords)
            guard !words.isEmpty else { return [] }
            text = words.count == rawWords.count
                ? result.text
                : words.map(\.text).joined(separator: " ")
        } else {
            words = []
            text = FillerLoopFilter.filterText(result.text)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        }
        if !diarizeChunks {
            return ProvisionalTranscript.turns(words: words, text: text, track: track, duration: duration)
        }
        guard captureMode.needsDiarization(on: track) else {
            let turnStart = (words.count == rawWords.count) ? 0 : (words.map(\.startSec).min() ?? 0)
            let turnEnd = (words.count == rawWords.count)
                ? duration
                : max(turnStart, words.map(\.endSec).max() ?? duration)
            return [TranscriptTurn(startSec: turnStart, endSec: turnEnd, track: track,
                                   speaker: "Me", speakerSource: .trackDefault, text: text,
                                   words: words.isEmpty ? nil : words)]
        }
        let segments = try await Self.diarize(samples, cachedModelsOnly: cachedModelsOnly)
        let turns = Self.align(text: text, words: words, to: segments, track: track, duration: duration)
        if let voiceprints, let wavURL { return try await voiceprints.match(wavURL: wavURL, turns: turns) }
        return turns
    }

    private struct Segment: Sendable {
        let start: Double
        let end: Double
        let speaker: String
    }

    private static func diarize(_ samples: [Float], cachedModelsOnly: Bool) async throws -> [Segment] {
        let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
        if cachedModelsOnly {
            manager.initialize(models: try FluidAudioDiarizer.loadCachedModels())
        } else {
            try await manager.prepareModels(configuration: MLModelConfigurationUtils.defaultConfiguration())
        }
        let result = try await manager.process(audio: samples)
        return result.segments.map {
            Segment(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), speaker: $0.speakerId)
        }.sorted { $0.start < $1.start }
    }

    private static func align(text: String, words: [TranscriptWord], to segments: [Segment],
                              track: AudioTrack, duration: Double) -> [TranscriptTurn] {
        let speakers = Set(segments.map(\.speaker))
        if speakers.count <= 1 || words.isEmpty {
            let speaker = speakers.count == 1 ? speakers.first : nil
            return [TranscriptTurn(startSec: 0, endSec: duration, track: track,
                                   speaker: speaker.map { "Speaker \($0)" } ?? "Unknown",
                                   speakerSource: speaker == nil ? .trackDefault : .diarizer, text: text,
                                   words: words.isEmpty ? nil : words)]
        }

        struct Line {
            var speaker: String?
            var start: Double
            var end: Double
            var words: [TranscriptWord]
        }
        var lines: [Line] = []
        var openSegments: [Segment] = []
        var nextSegment = 0
        for word in words {
            openSegments.removeAll { $0.end <= word.startSec }
            while nextSegment < segments.count, segments[nextSegment].start < word.endSec {
                let segment = segments[nextSegment]
                if segment.end > word.startSec { openSegments.append(segment) }
                nextSegment += 1
            }
            let speaker = openSegments.max {
                min($0.end, word.endSec) - max($0.start, word.startSec)
                    < min($1.end, word.endSec) - max($1.start, word.startSec)
            }?.speaker
            if let index = lines.indices.last, lines[index].speaker == speaker {
                lines[index].words.append(word)
                lines[index].end = word.endSec
            } else {
                lines.append(Line(speaker: speaker, start: word.startSec, end: word.endSec, words: [word]))
            }
        }
        return lines.map { line in
            TranscriptTurn(startSec: min(duration, line.start), endSec: min(duration, line.end), track: track,
                           speaker: line.speaker.map { "Speaker \($0)" } ?? "Unknown",
                           speakerSource: line.speaker == nil ? .trackDefault : .diarizer,
                           text: line.words.map(\.text).joined(separator: " "), words: line.words)
        }
    }
}
