import Foundation

public struct DiarizedSegment: Equatable, Sendable {
    public let startSec: Double
    public let endSec: Double
    public let clusterLabel: String

    public init(startSec: Double, endSec: Double, clusterLabel: String) {
        self.startSec = startSec
        self.endSec = endSec
        self.clusterLabel = clusterLabel
    }
}

public struct DiarizationResult: Sendable {
    public typealias Embedding = (vector: [Float], durationSec: Double)
    public let segments: [DiarizedSegment]
    public let clusterEmbeddings: [String: Embedding]

    public init(segments: [DiarizedSegment], clusterEmbeddings: [String: Embedding] = [:]) {
        self.segments = segments
        self.clusterEmbeddings = clusterEmbeddings
    }
}

public protocol DiarizationProvider: Sendable {
    func diarize(wavURL: URL, track: AudioTrack) async throws -> DiarizationResult
}

public protocol ZoomSpeakerHintProviding: Sendable {
    func hints() async -> [String]
}

public struct HybridSpeakerResolver: Sendable {
    private let diarizer: any DiarizationProvider
    private let voiceprints: VoiceprintStore
    private let meetings: MeetingStore
    private let zoom: (any ZoomSpeakerHintProviding)?

    public init(diarizer: any DiarizationProvider, voiceprints: VoiceprintStore, meetings: MeetingStore,
                zoom: (any ZoomSpeakerHintProviding)? = nil) {
        self.diarizer = diarizer
        self.voiceprints = voiceprints
        self.meetings = meetings
        self.zoom = zoom
    }

    public struct Resolution: Sendable {
        public let turns: [TranscriptTurn]
        public let clusterEmbeddings: [String: DiarizationResult.Embedding]
        public let failedTracks: Set<AudioTrack>
    }

    public func resolveAndApply(to id: MeetingID, privacyMode: Bool, tracks: [AudioTrack: URL],
                                attendeeHints: [String] = [], zoomHints: [String],
                                threshold: Double = VoiceprintStore.defaultMatchThreshold)
        async throws -> (meeting: MeetingDetails, resolution: Resolution)? {
        guard let meeting = try await meetings.details(for: id, privacyMode: privacyMode),
              !meeting.turns.isEmpty else { return nil }
        let resolution = try await resolve(mode: meeting.manifest.captureMode, tracks: tracks, turns: meeting.turns,
                                           attendeeHints: attendeeHints, zoomHints: zoomHints, threshold: threshold)
        let updated = try await meetings.applyResolvedSpeakers(resolution.turns, to: id, privacyMode: privacyMode)
        return (updated, resolution)
    }

    public func resolve(mode: CaptureMode, tracks: [AudioTrack: URL], turns: [TranscriptTurn],
                        attendeeHints: [String] = [], zoomHints: [String]? = nil,
                        threshold: Double = VoiceprintStore.defaultMatchThreshold) async throws -> Resolution {
        var assignments: [String: (name: String, source: SpeakerSource)] = [:]
        var embeddings: [String: DiarizationResult.Embedding] = [:]
        var clusterByTurnID: [String: String] = [:]
        var unresolvedSystemClusters: Set<String> = []
        var failedTracks: Set<AudioTrack> = []
        for track in [AudioTrack.mic, .system] where mode.permits(track) {
            let trackTurns = turns.filter { $0.track == track }
            guard !trackTurns.isEmpty else { continue }
            if !mode.needsDiarization(on: track) {
                let key = "mic:me"
                assignments[key] = ("Me", .trackDefault)
                for turn in trackTurns { clusterByTurnID[turn.turnID] = key }
                continue
            }
            guard let url = tracks[track] else { continue }
            let result: DiarizationResult
            do {
                result = try await diarizer.diarize(wavURL: url, track: track)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                failedTracks.insert(track)
                continue
            }
            for (label, embedding) in result.clusterEmbeddings {
                let key = Self.clusterKey(track, label)
                embeddings[key] = embedding
                if let match = try await voiceprints.match(vector: embedding.vector, durationSec: embedding.durationSec,
                                                            attendeeHints: attendeeHints, threshold: threshold) {
                    assignments[key] = (match.profile.displayName, .voiceprint)
                }
            }
            let segments = result.segments.sorted { $0.startSec < $1.startSec }
            if mode == .onlineSharedMic, track == .mic, let label = segments.first?.clusterLabel,
               segments.allSatisfy({ $0.clusterLabel == label }) {
                let key = Self.clusterKey(track, label)
                if assignments[key] == nil { assignments[key] = ("Me", .trackDefault) }
            }
            let orderedTurns = trackTurns.sorted { $0.startSec < $1.startSec }
            var cursor = 0
            for turn in orderedTurns {
                while cursor < segments.count && segments[cursor].endSec <= turn.startSec { cursor += 1 }
                var totals: [String: Double] = [:]
                var index = cursor
                while index < segments.count && segments[index].startSec < turn.endSec {
                    let segment = segments[index]
                    let overlap = min(segment.endSec, turn.endSec) - max(segment.startSec, turn.startSec)
                    if overlap > 0 { totals[segment.clusterLabel, default: 0] += overlap }
                    index += 1
                }
                guard let label = totals.keys.sorted().max(by: { totals[$0, default: 0] < totals[$1, default: 0] })
                else { continue }
                let key = Self.clusterKey(track, label)
                clusterByTurnID[turn.turnID] = key
                if assignments[key] == nil {
                    let prefix = mode == .onlineSharedMic ? (track == .mic ? "Mic " : "System ") : ""
                    assignments[key] = ("\(prefix)Speaker \(label)", .diarizer)
                }
                if track == .system, assignments[key]?.source == .diarizer {
                    unresolvedSystemClusters.insert(key)
                }
            }
        }
        // A Zoom snapshot can help name a single unresolved system cluster.
        if unresolvedSystemClusters.count == 1, let key = unresolvedSystemClusters.first {
            let hints: [String]
            if let zoomHints { hints = zoomHints }
            else { hints = await zoom?.hints() ?? [] }
            let names = Set(hints.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            if names.count == 1, let name = names.first,
               !assignments.values.contains(where: {
                   $0.source == .voiceprint && VoiceprintStore.nameKey($0.name) == VoiceprintStore.nameKey(name)
               }) {
                assignments[key] = (name, .zoomAX)
            }
        }
        let resolved = turns.map { turn in
            if let key = clusterByTurnID[turn.turnID], let assignment = assignments[key] {
                if turn.speakerSource == .manual {
                    return turn.assigningSpeaker(turn.speaker, source: .manual, cluster: key)
                }
                return turn.assigningSpeaker(assignment.name, source: assignment.source, cluster: key)
            }
            // Earlier live clients persisted Unknown even when the track was known.
            if turn.speaker == "Unknown", turn.speakerSource == .trackDefault,
               turn.track != .mixed, mode.permits(turn.track), tracks[turn.track] != nil {
                return turn.assigningSpeaker(ProvisionalTranscript.speaker(for: turn.track), source: .trackDefault,
                                             cluster: turn.speakerGroup)
            }
            return turn
        }
        return Resolution(turns: resolved, clusterEmbeddings: embeddings, failedTracks: failedTracks)
    }

    public func relabelSpeaker(meetingID: MeetingID, clusterLabel: String, targetProfile: SpeakerProfile,
                               embedding: [Float]? = nil, durationSec: Double = 0, privacyMode: Bool = false)
        async throws -> MeetingDetails {
        guard let current = try await meetings.details(for: meetingID, privacyMode: privacyMode),
              current.turns.contains(where: { $0.speakerGroup == clusterLabel }) else {
            throw MeetingStoreError.notRecording
        }
        let updated = try await meetings.relabelSpeaker(in: meetingID, privacyMode: privacyMode,
                                                        clusterLabel: clusterLabel, name: targetProfile.displayName)
        if let embedding, durationSec >= VoiceprintStore.minSpeechDuration {
            // A correction of the same cluster replaces its enrollment, including after retry.
            try await voiceprints.enrollSample(profileID: targetProfile.id, vector: embedding, sourceMeetingID: meetingID,
                                              durationSec: durationSec, id: "\(meetingID):\(clusterLabel)")
        }
        return updated
    }

    private static func clusterKey(_ track: AudioTrack, _ label: String) -> String {
        "\(track.rawValue):cluster:\(label)"
    }
}
