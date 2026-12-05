import CoreML
import FluidAudio
import Foundation
import ListenCore

public struct FluidAudioParakeetProvider: STTProvider {
    public let id = "fluidaudio-parakeet-ultra"
    public let isCloud = false

    private let manager: AsrManager
    private let vad: FluidAudioVAD
    private let voiceprints: (any SpeakerVoiceprintMatching)?
    private let diarizeChunks: Bool

    public init(voiceprints: (any SpeakerVoiceprintMatching)? = nil, diarizeChunks: Bool = true) async throws {
        self.diarizeChunks = diarizeChunks
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        // Model preparation may fetch weights. Audio is passed only to local inference.
        let models = try await AsrModels.downloadAndLoad(
            configuration: configuration, version: .ultra, encoderComputeUnits: .cpuAndNeuralEngine
        )
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
        self.vad = try await FluidAudioVAD()
        self.voiceprints = voiceprints
    }

    public func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                           privacyMode: Bool) async throws -> [TranscriptTurn] {
        guard captureMode.permits(track) else { throw STTError.unsupportedTrack }
        let samples = try AudioConverter(sampleRate: 16_000).resampleAudioFile(wavURL)
        guard try await vad.detect(in: samples).contains(true) else { return [] }
        var decoder = try TdtDecoderState(decoderLayers: AsrModelVersion.ultra.decoderLayers)
        let input = samples.count >= 4_800 ? samples : samples + [Float](repeating: 0, count: 4_800 - samples.count)
        let result = try await manager.transcribe(input, decoderState: &decoder)
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let duration = Double(samples.count) / 16_000
        guard captureMode.needsDiarization(on: track) else {
            return [TranscriptTurn(startSec: 0, endSec: duration, track: track,
                                   speaker: "Me", speakerSource: .trackDefault, text: result.text)]
        }
        if !diarizeChunks { return Self.provisionalTurns(result, track: track, duration: duration) }
        let segments = try await Self.diarize(samples)
        let turns = Self.align(result, to: segments, track: track, duration: duration)
        if let voiceprints { return try await voiceprints.match(wavURL: wavURL, turns: turns) }
        return turns
    }

    private static func provisionalTurns(_ result: ASRResult, track: AudioTrack, duration: Double) -> [TranscriptTurn] {
        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            return [TranscriptTurn(startSec: 0, endSec: duration, track: track, speaker: "Unknown",
                                   speakerSource: .trackDefault, text: result.text)]
        }
        var turns: [TranscriptTurn] = []
        var start = words[0].startTime
        var end = start
        var line: [String] = []
        for word in words {
            if !line.isEmpty && (word.startTime - end > 0.6 || word.endTime - start > 3) {
                turns.append(TranscriptTurn(startSec: min(duration, start), endSec: min(duration, end),
                                            track: track, speaker: "Unknown", speakerSource: .trackDefault,
                                            text: line.joined(separator: " ")))
                start = word.startTime
                line.removeAll(keepingCapacity: true)
            }
            line.append(word.word)
            end = word.endTime
        }
        turns.append(TranscriptTurn(startSec: min(duration, start), endSec: min(duration, end),
                                    track: track, speaker: "Unknown", speakerSource: .trackDefault,
                                    text: line.joined(separator: " ")))
        return turns
    }

    private struct Segment: Sendable {
        let start: Double
        let end: Double
        let speaker: String
    }

    private static func diarize(_ samples: [Float]) async throws -> [Segment] {
        let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        try await manager.prepareModels(configuration: configuration)
        let result = try await manager.process(audio: samples)
        return result.segments.map {
            Segment(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), speaker: $0.speakerId)
        }.sorted { $0.start < $1.start }
    }

    private static func align(_ result: ASRResult, to segments: [Segment],
                              track: AudioTrack, duration: Double) -> [TranscriptTurn] {
        let speakers = Set(segments.map(\.speaker))
        let words = buildWordTimings(from: result.tokenTimings ?? [])
        if speakers.count <= 1 || words.isEmpty {
            let speaker = speakers.count == 1 ? speakers.first : nil
            return [TranscriptTurn(startSec: 0, endSec: duration, track: track,
                                   speaker: speaker.map { "Speaker \($0)" } ?? "Unknown",
                                   speakerSource: speaker == nil ? .trackDefault : .diarizer, text: result.text)]
        }

        struct Line {
            var speaker: String?
            var start: Double
            var end: Double
            var words: [String]
        }
        var lines: [Line] = []
        var openSegments: [Segment] = []
        var nextSegment = 0
        for word in words {
            openSegments.removeAll { $0.end <= word.startTime }
            while nextSegment < segments.count, segments[nextSegment].start < word.endTime {
                let segment = segments[nextSegment]
                if segment.end > word.startTime { openSegments.append(segment) }
                nextSegment += 1
            }
            let speaker = openSegments.max {
                min($0.end, word.endTime) - max($0.start, word.startTime)
                    < min($1.end, word.endTime) - max($1.start, word.startTime)
            }?.speaker
            if let index = lines.indices.last, lines[index].speaker == speaker {
                lines[index].words.append(word.word)
                lines[index].end = word.endTime
            } else {
                lines.append(Line(speaker: speaker, start: word.startTime, end: word.endTime, words: [word.word]))
            }
        }
        return lines.map { line in
            TranscriptTurn(startSec: min(duration, line.start), endSec: min(duration, line.end), track: track,
                           speaker: line.speaker.map { "Speaker \($0)" } ?? "Unknown",
                           speakerSource: line.speaker == nil ? .trackDefault : .diarizer,
                           text: line.words.joined(separator: " "))
        }
    }
}
