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
    /// Optional separate embeddings (e.g. WeSpeaker 256-d) used for cross-chunk stitching while
    /// keeping `clusterEmbeddings` in the voiceprint store's embedding space (CAM++ 192-d).
    public let stitchEmbeddings: [String: Embedding]?
    /// When set (incremental live mode), only turns ending within this timestamp are resolved.
    public let coveredUntilSec: Double?

    public init(segments: [DiarizedSegment], clusterEmbeddings: [String: Embedding] = [:],
                stitchEmbeddings: [String: Embedding]? = nil, coveredUntilSec: Double? = nil) {
        self.segments = segments
        self.clusterEmbeddings = clusterEmbeddings
        self.stitchEmbeddings = stitchEmbeddings
        self.coveredUntilSec = coveredUntilSec
    }
}

public protocol DiarizationProvider: Sendable {
    func diarize(wavURL: URL, track: AudioTrack) async throws -> DiarizationResult
}

public protocol IncrementalDiarizationProvider: DiarizationProvider {
    func diarizeLiveChunk(meetingID: MeetingID, track: AudioTrack, availableDurationSec: Double,
                          turnRanges: [(startSec: Double, endSec: Double)], startingAt: Double?,
                          readSamples: @Sendable (Double, Double) throws -> [Float]) async throws
        -> LiveDiarizationUpdate
    func endLiveSession(meetingID: MeetingID) async
}

public protocol ZoomSpeakerHintProviding: Sendable {
    func hints() async -> [String]
}

public struct HybridSpeakerResolver: Sendable {
    public static let minAutoMatchDurationSec: TimeInterval = 4.0

    private let diarizer: any DiarizationProvider
    private let voiceprints: VoiceprintStore
    private let meetings: MeetingStore
    private let zoom: (any ZoomSpeakerHintProviding)?
    private let attributionLog: SpeakerAttributionLog?

    public init(diarizer: any DiarizationProvider, voiceprints: VoiceprintStore, meetings: MeetingStore,
                zoom: (any ZoomSpeakerHintProviding)? = nil,
                attributionLog: SpeakerAttributionLog? = nil) {
        self.diarizer = diarizer
        self.voiceprints = voiceprints
        self.meetings = meetings
        self.zoom = zoom
        self.attributionLog = attributionLog
    }

    public struct Resolution: Sendable {
        public let turns: [TranscriptTurn]
        public let clusterEmbeddings: [String: DiarizationResult.Embedding]
        public let failedTracks: Set<AudioTrack>
        public let skippedTracks: Set<AudioTrack>
        let replacements: [String: [TranscriptTurn]]
    }

    public func resolveAndApply(to id: MeetingID, privacyMode: Bool, tracks: [AudioTrack: URL],
                                attendeeHints: [String] = [], zoomHints: [String],
                                threshold: Double = VoiceprintStore.defaultMatchThreshold, startingAt: Double? = nil)
        async throws -> (meeting: MeetingDetails, resolution: Resolution)? {
        guard let meeting = try await meetings.details(for: id, privacyMode: privacyMode) else { return nil }
        let turns = Self.turns(in: meeting, startingAt: startingAt)
        guard !turns.isEmpty else { return nil }
        return try await resolveAndApply(meeting, turns: turns, tracks: tracks, attendeeHints: attendeeHints,
                                         zoomHints: zoomHints, threshold: threshold)
    }

    public func endLiveSession(for id: MeetingID) async {
        if let incremental = diarizer as? any IncrementalDiarizationProvider {
            await incremental.endLiveSession(meetingID: id)
        }
    }

    @concurrent
    public func resolveLiveAndApply(to id: MeetingID, privacyMode: Bool, paths: StoragePaths,
                                    attendeeHints: [String], zoomHints: [String]?,
                                    threshold: Double, startingAt: Double? = nil) async throws
        -> (meeting: MeetingDetails, resolution: Resolution, analyzedSequence: Int)? {
        guard let meeting = try await meetings.details(for: id, privacyMode: privacyMode),
              meeting.manifest.status == .recording else { return nil }
        let turns = Self.turns(in: meeting, startingAt: startingAt)
        guard !turns.isEmpty else { return nil }
        let directory = try paths.validatedDirectory(paths.audioDirectory(id: id))

        if let incremental = diarizer as? any IncrementalDiarizationProvider {
            var precomputed: [AudioTrack: DiarizationResult] = [:]
            var pendingTracks: Set<AudioTrack> = []
            var failedTracks: Set<AudioTrack> = []
            for (track, filename) in [(AudioTrack.mic, WavChunkWriter.Track.mic), (.system, .system)]
                where meeting.manifest.captureMode.needsDiarization(on: track) {
                let trackTurns = turns.filter { $0.track == track }
                guard !trackTurns.isEmpty else { continue }
                try Task.checkCancellation()
                guard let wav = try FlushedWAV(directory.appendingPathComponent(filename.rawValue)),
                      wav.byteCount >= 2 * FlushedWAV.bytesPerSecond else {
                    pendingTracks.insert(track)
                    continue
                }
                let availableSec = Double(wav.byteCount) / Double(FlushedWAV.bytesPerSecond)
                let ranges = trackTurns.map { ($0.startSec, $0.endSec) }
                do {
                    let update = try await incremental.diarizeLiveChunk(
                        meetingID: id, track: track, availableDurationSec: availableSec,
                        turnRanges: ranges, startingAt: startingAt
                    ) { fromSec, toSec in
                        try wav.readSamples(fromSec: fromSec, toSec: toSec)
                    }
                    if let result = update.result {
                        precomputed[track] = result
                    }
                    if update.hasPendingAudio || update.result == nil {
                        pendingTracks.insert(track)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failedTracks.insert(track)
                }
            }
            let result = try await resolveAndApply(meeting, turns: turns, tracks: [:],
                                                   precomputed: precomputed,
                                                   precomputedSkipped: pendingTracks,
                                                   precomputedFailed: failedTracks,
                                                   attendeeHints: attendeeHints, zoomHints: zoomHints,
                                                   threshold: threshold, isFinal: false)
            return (result.meeting, result.resolution, meeting.liveTranscriptSequence)
        }

        var snapshots: [AudioTrack: URL] = [:]
        defer {
            for url in snapshots.values { try? FileManager.default.removeItem(at: url) }
        }
        for (track, filename) in [(AudioTrack.mic, WavChunkWriter.Track.mic), (.system, .system)]
            where meeting.manifest.captureMode.needsDiarization(on: track) && turns.contains(where: { $0.track == track }) {
            try Task.checkCancellation()
            guard let wav = try FlushedWAV(directory.appendingPathComponent(filename.rawValue)),
                  wav.byteCount >= 2 * FlushedWAV.bytesPerSecond else { continue }
            let url = directory.appendingPathComponent(".speakers-\(UUID().uuidString).wav")
            try wav.writeSnapshot(to: url)
            snapshots[track] = url
        }
        let result = try await resolveAndApply(meeting, turns: turns, tracks: snapshots, attendeeHints: attendeeHints,
                                               zoomHints: zoomHints, threshold: threshold, isFinal: false)
        return (result.meeting, result.resolution, meeting.liveTranscriptSequence)
    }

    private static func turns(in meeting: MeetingDetails, startingAt: Double?) -> [TranscriptTurn] {
        guard let startingAt else { return meeting.turns }
        return meeting.turns.filter { $0.startSec >= startingAt && $0.endSec > startingAt }
    }

    private func resolveAndApply(_ meeting: MeetingDetails, turns: [TranscriptTurn], tracks: [AudioTrack: URL],
                                 precomputed: [AudioTrack: DiarizationResult] = [:],
                                 precomputedSkipped: Set<AudioTrack> = [],
                                 precomputedFailed: Set<AudioTrack> = [],
                                 attendeeHints: [String],
                                 zoomHints: [String]?, threshold: Double, isFinal: Bool = true)
        async throws -> (meeting: MeetingDetails, resolution: Resolution) {
        let resolution = try await resolve(mode: meeting.manifest.captureMode, tracks: tracks,
                                           precomputed: precomputed,
                                           precomputedSkipped: precomputedSkipped,
                                           precomputedFailed: precomputedFailed,
                                           turns: turns, attendeeHints: attendeeHints,
                                           zoomHints: zoomHints, threshold: threshold,
                                           meetingID: meeting.manifest.meetingID,
                                           isFinal: isFinal)
        try Task.checkCancellation()
        let updated = try await meetings.applyResolvedSpeakers(resolution.replacements, to: meeting.manifest.meetingID,
            privacyMode: meeting.manifest.privacyMode, basedOn: turns)
        return (updated, resolution)
    }

    public func resolve(mode: CaptureMode, tracks: [AudioTrack: URL], turns: [TranscriptTurn],
                        attendeeHints: [String] = [], zoomHints: [String]? = nil,
                        threshold: Double = VoiceprintStore.defaultMatchThreshold) async throws -> Resolution {
        try await resolve(mode: mode, tracks: tracks, precomputed: [:], precomputedSkipped: [],
                          precomputedFailed: [], turns: turns, attendeeHints: attendeeHints,
                          zoomHints: zoomHints, threshold: threshold)
    }

    private func resolve(mode: CaptureMode, tracks: [AudioTrack: URL],
                         precomputed: [AudioTrack: DiarizationResult],
                         precomputedSkipped: Set<AudioTrack>,
                         precomputedFailed: Set<AudioTrack>,
                         turns: [TranscriptTurn], attendeeHints: [String] = [], zoomHints: [String]? = nil,
                         threshold: Double = VoiceprintStore.defaultMatchThreshold,
                         meetingID: MeetingID? = nil, isFinal: Bool = true) async throws -> Resolution {
        var assignments: [String: (name: String, source: SpeakerSource)] = [:]
        var embeddings: [String: DiarizationResult.Embedding] = [:]
        var piecesByTurnID: [String: [(TranscriptTurn, String)]] = [:]
        var unresolvedSystemClusters: Set<String> = []
        var failedTracks: Set<AudioTrack> = precomputedFailed
        var skippedTracks: Set<AudioTrack> = precomputedSkipped
        for track in [AudioTrack.mic, .system] where mode.permits(track) {
            try Task.checkCancellation()
            let trackTurns = turns.filter { $0.track == track }
            guard !trackTurns.isEmpty else { continue }
            if !mode.needsDiarization(on: track) {
                let key = "mic:me"
                assignments[key] = ("Me", .trackDefault)
                for turn in trackTurns { piecesByTurnID[turn.turnID] = [(turn, key)] }
                continue
            }
            let result: DiarizationResult
            if let existing = precomputed[track] {
                result = existing
            } else if precomputedFailed.contains(track) || precomputedSkipped.contains(track) {
                continue
            } else if let url = tracks[track] {
                do {
                    result = try await diarizer.diarize(wavURL: url, track: track)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failedTracks.insert(track)
                    continue
                }
            } else {
                skippedTracks.insert(track)
                continue
            }
            try Task.checkCancellation()
            for (label, embedding) in result.clusterEmbeddings {
                let key = Self.clusterKey(track, label)
                embeddings[key] = embedding
                guard embedding.durationSec >= Self.minAutoMatchDurationSec else {
                    if let attributionLog {
                        await attributionLog.logMatchAttempt(
                            meetingID: meetingID, captureMode: mode, track: track, cluster: key,
                            durationSec: embedding.durationSec,
                            diagnostics: VoiceprintMatchDiagnostics(
                                modelID: VoiceprintStore.modelID, threshold: threshold,
                                requiredMargin: Double(VoiceprintStore.defaultMatchMargin),
                                outcome: .tooShort, winner: nil, winnerScore: nil, margin: nil, topCandidates: []
                            ),
                            isFinal: isFinal
                        )
                    }
                    continue
                }
                let diag = try await voiceprints.matchWithDiagnostics(
                    vector: embedding.vector, durationSec: embedding.durationSec,
                    attendeeHints: attendeeHints, threshold: threshold
                )
                if let attributionLog {
                    await attributionLog.logMatchAttempt(
                        meetingID: meetingID, captureMode: mode, track: track, cluster: key,
                        durationSec: embedding.durationSec, diagnostics: diag, isFinal: isFinal
                    )
                }
                if let winner = diag.winner {
                    assignments[key] = (winner.displayName, .voiceprint)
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
            var initialPiecesByTurnID: [String: [(TranscriptTurn, String)]] = [:]
            for turn in orderedTurns {
                if let coveredUntil = result.coveredUntilSec, turn.endSec > coveredUntil + 0.05 {
                    continue
                }
                while cursor < segments.count && segments[cursor].endSec <= turn.startSec { cursor += 1 }
                var end = cursor
                while end < segments.count && segments[end].startSec < turn.endSec { end += 1 }
                let overlapping = segments[cursor..<end]
                guard let label = Self.majorityLabel(from: turn.startSec, to: turn.endSec, in: overlapping)
                    ?? Self.nearestLabel(from: turn.startSec, to: turn.endSec, in: segments, cursor: cursor)
                else { continue }
                let wordLabels = turn.words?.map { Self.majorityLabel(from: $0.startSec, to: $0.endSec, in: overlapping) }
                let preserveManual = turn.speakerSource == .manual && turn.speakerCluster != "mic:me"
                let split = preserveManual ? [] : turn.splitByWordLabels(wordLabels ?? [])
                let pieces = split.isEmpty ? [(turn, label)] : split
                initialPiecesByTurnID[turn.turnID] = pieces.map { ($0.0, Self.clusterKey(track, $0.1)) }
            }

            let microClusterRemap = Self.prunedMicroClusters(
                track: track,
                mode: mode,
                piecesByTurnID: initialPiecesByTurnID,
                assignments: assignments,
                embeddings: embeddings
            )

            if mode == .onlineSharedMic, track == .mic, !microClusterRemap.isEmpty {
                let remainingKeys = Set(initialPiecesByTurnID.values.flatMap { pieces in
                    pieces.map { microClusterRemap[$0.1] ?? $0.1 }
                })
                if remainingKeys.count == 1, let onlyKey = remainingKeys.first, assignments[onlyKey] == nil {
                    assignments[onlyKey] = ("Me", .trackDefault)
                }
            }

            for (turnID, pieces) in initialPiecesByTurnID {
                piecesByTurnID[turnID] = pieces.map { piece, rawKey in
                    let key = microClusterRemap[rawKey] ?? rawKey
                    if assignments[key] == nil {
                        let rawLabel = Self.clusterLabel(from: key)
                        let prefix = mode == .onlineSharedMic ? (track == .mic ? "Mic " : "System ") : ""
                        assignments[key] = ("\(prefix)Speaker \(rawLabel)", .diarizer)
                    }
                    if track == .system, assignments[key]?.source == .diarizer {
                        unresolvedSystemClusters.insert(key)
                    }
                    return (piece, key)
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
        if unresolvedSystemClusters.count == 1, let key = unresolvedSystemClusters.first,
           assignments[key]?.source == .diarizer, !attendeeHints.isEmpty,
           !piecesByTurnID.values.contains(where: { pieces in
               pieces.contains { turn, cluster in cluster == key && turn.speakerSource == .manual }
           }) {
            var excluded = Set(assignments.values.filter { $0.source == .voiceprint }
                .map { VoiceprintStore.nameKey($0.name) })
            excluded.formUnion(["", "me"])
            if let owner = try await voiceprints.listProfiles().first(where: \.isSelf) {
                excluded.insert(VoiceprintStore.nameKey(owner.displayName))
            }
            let names = attendeeHints.compactMap { hint -> String? in
                let name = hint.trimmingCharacters(in: .whitespacesAndNewlines)
                return excluded.insert(VoiceprintStore.nameKey(name)).inserted ? name : nil
            }
            if names.count == 1, let name = names.first {
                assignments[key] = (name, .calendarAttendee)
            }
        }
        var replacements: [String: [TranscriptTurn]] = [:]
        let resolved = turns.flatMap { turn -> [TranscriptTurn] in
            if let pieces = piecesByTurnID[turn.turnID] {
                let updated = pieces.map { piece, key in
                    guard let assignment = assignments[key] else { return piece }
                    if Self.preservesManualLabel(for: piece, targetCluster: key) {
                        return piece.assigningSpeaker(piece.speaker, source: .manual, cluster: key)
                    }
                    return piece.assigningSpeaker(assignment.name, source: assignment.source, cluster: key)
                }
                replacements[turn.turnID] = updated
                return updated
            }
            // Earlier live clients persisted Unknown even when the track was known.
            if turn.speaker == "Unknown", turn.speakerSource == .trackDefault,
               turn.track != .mixed, mode.permits(turn.track), tracks[turn.track] != nil {
                let updated = turn.assigningSpeaker(ProvisionalTranscript.speaker(for: turn.track),
                                                    source: .trackDefault, cluster: turn.speakerGroup)
                replacements[turn.turnID] = [updated]
                return [updated]
            }
            return [turn]
        }
        return Resolution(turns: resolved, clusterEmbeddings: embeddings, failedTracks: failedTracks,
                          skippedTracks: skippedTracks, replacements: replacements)
    }

    private static func majorityLabel(from start: Double, to end: Double, in segments: ArraySlice<DiarizedSegment>)
        -> String? {
        var totals: [String: Double] = [:]
        for segment in segments where segment.startSec < end {
            let overlap = min(segment.endSec, end) - max(segment.startSec, start)
            if overlap > 0 { totals[segment.clusterLabel, default: 0] += overlap }
        }
        return totals.keys.sorted().max { totals[$0, default: 0] < totals[$1, default: 0] }
    }

    private static func nearestLabel(from start: Double, to end: Double, in segments: [DiarizedSegment],
                                     cursor: Int) -> String? {
        guard cursor < segments.count else { return segments.last?.clusterLabel }
        let next = segments[cursor]
        guard cursor > 0 else { return next.clusterLabel }
        let previous = segments[cursor - 1]
        let previousGap = max(0, start - previous.endSec)
        let nextGap = max(0, next.startSec - end)
        return previousGap <= nextGap ? previous.clusterLabel : next.clusterLabel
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
        let sampleID = "\(meetingID):\(clusterLabel)"
        let outcome: VoiceprintEnrollmentOutcome
        if let embedding, durationSec >= VoiceprintStore.minSpeechDuration {
            // A correction of the same cluster replaces its enrollment, while guarding against contaminated
            // shared-mic clusters and redundant near-duplicates.
            outcome = try await voiceprints.enrollCleanSample(
                profileID: targetProfile.id, vector: embedding, sourceMeetingID: meetingID,
                durationSec: durationSec, id: sampleID
            )
        } else {
            // Remove any prior enrollment for this cluster so a relabel without a fresh embedding never leaves
            // a stale vector attached to the previous profile.
            try await voiceprints.deleteSample(id: sampleID)
            outcome = .skippedNoEmbedding
        }
        if let attributionLog {
            await attributionLog.logManualRelabel(
                meetingID: meetingID, cluster: clusterLabel, targetProfile: targetProfile.displayName,
                durationSec: durationSec, enrollmentOutcome: outcome
            )
        }
        let pruned = try await voiceprints.pruneContaminatedSamples()
        if let attributionLog, !pruned.isEmpty {
            await attributionLog.logPrunedSamples(pruned)
        }
        return updated
    }

    private static func preservesManualLabel(for turn: TranscriptTurn, targetCluster: String) -> Bool {
        guard turn.speakerSource == .manual else { return false }
        // A manual label on the collapsed solo-mic cluster ("mic:me") must not overwrite
        // newly separated shared-mic clusters when switching back to multi-speaker mic mode.
        return !(turn.speakerCluster == "mic:me" && targetCluster != "mic:me")
    }

    private static func clusterKey(_ track: AudioTrack, _ label: String) -> String {
        "\(track.rawValue):cluster:\(label)"
    }

    private static func clusterLabel(from key: String) -> String {
        if let range = key.range(of: ":cluster:") {
            return String(key[range.upperBound...])
        }
        return key
    }

    private static let backchannelTokens: Set<String> = [
        // Russian backchannels / acknowledgments
        "угу", "ага", "да", "да-да", "да-да-да", "нет", "хм", "мгм", "мм", "ммм",
        "ок", "окей", "понял", "понятно", "ясно", "прикольно", "согласен", "согласна",
        "ладно", "хорошо", "точно", "верно", "супер", "круто", "классно",
        // English backchannels / acknowledgments
        "uh", "uh-huh", "mm", "mm-hmm", "mhm", "hmm", "hm", "yeah", "yes", "yep", "yup",
        "no", "nope", "ok", "okay", "right", "sure", "cool", "gotcha", "agreed", "exactly",
    ]

    private static func analyzeBackchannelTurn(_ text: String) -> (isBackchannel: Bool, wordCount: Int) {
        let trimChars = CharacterSet.punctuationCharacters.union(.symbols)
        var count = 0
        for raw in text.split(whereSeparator: \.isWhitespace) {
            let token = raw.trimmingCharacters(in: trimChars)
                .lowercased()
                .replacingOccurrences(of: "ё", with: "е")
            guard !token.isEmpty else { continue }
            count += 1
            if count > 4 || !backchannelTokens.contains(token) {
                return (false, count)
            }
        }
        return (count > 0, count)
    }

    /// Folds tiny unmatched phantom micro-clusters into a kept speaker on longer recordings (`>= 120 s` of track speech):
    /// - Shared-mic `mic` track: folds `<= 2` turns, `< 15 s`, `< 2%` clusters into a `>= 60%` dominant mic speaker.
    /// - `system` track:
    ///   - Backchannel-only micro-clusters (`<= 6` turns, `<= 12` words all in `backchannelTokens`, `< 10 s`, `< 2%`)
    ///     fold into a single `>= 85%` dominant remote speaker so short `"Угу"` hum clusters do not block 1-on-1 Calendar naming.
    ///   - Other tiny unmatched clusters (`<= 2` turns, `< 10 s`, `< 2%`) fold into a kept remote cluster when
    ///     embedding cosine similarity is `>= 0.55`, or (for single `>= 75%` dominant remote speaker) when unembedded and `< 2.0 s`.
    private static func prunedMicroClusters(
        track: AudioTrack,
        mode: CaptureMode,
        piecesByTurnID: [String: [(TranscriptTurn, String)]],
        assignments: [String: (name: String, source: SpeakerSource)],
        embeddings: [String: DiarizationResult.Embedding]
    ) -> [String: String] {
        let isSharedMic = mode == .onlineSharedMic && track == .mic
        let isSystem = track == .system
        guard isSharedMic || isSystem else { return [:] }

        struct ClusterStats {
            var durationSec: Double = 0
            var turnCount: Int = 0
            var wordCount: Int = 0
            var allTurnsBackchannel = true
            var hasManual = false
        }
        var statsByKey: [String: ClusterStats] = [:]
        var totalTrackSec: Double = 0
        for pieces in piecesByTurnID.values {
            for (piece, key) in pieces {
                let dur = max(0, piece.endSec - piece.startSec)
                var stat = statsByKey[key, default: ClusterStats()]
                stat.durationSec += dur
                stat.turnCount += 1
                let bc = Self.analyzeBackchannelTurn(piece.text)
                stat.wordCount += bc.wordCount
                if !bc.isBackchannel {
                    stat.allTurnsBackchannel = false
                }
                if piece.speakerSource == .manual && piece.speakerCluster != "mic:me" {
                    stat.hasManual = true
                }
                statsByKey[key] = stat
                totalTrackSec += dur
            }
        }
        guard statsByKey.count > 1, totalTrackSec >= 120.0 else { return [:] }

        if isSharedMic {
            guard let dominant = statsByKey.max(by: {
                if $0.value.durationSec != $1.value.durationSec { return $0.value.durationSec < $1.value.durationSec }
                return $0.key > $1.key
            }), dominant.value.durationSec / totalTrackSec >= 0.60 else { return [:] }

            var remap: [String: String] = [:]
            for (key, stat) in statsByKey where key != dominant.key {
                guard !stat.hasManual,
                      assignments[key]?.source != .voiceprint,
                      stat.turnCount <= 2,
                      stat.durationSec < 15.0,
                      stat.durationSec / totalTrackSec < 0.02 else { continue }
                remap[key] = dominant.key
            }
            return remap
        }

        // System track:
        // 1) Separate legacy tiny unmatched clusters (<= 2 turns) from all other speakers (`nonTinyKeys`).
        // 2) Only when a single non-backchannel speaker dominates >= 85% of the track, fold backchannel-only
        //    micro-clusters (<= 6 turns, <= 12 backchannel words, < 10 s, < 2%) into that dominant speaker.
        //    Otherwise, preserved 3..6-turn backchannel clusters remain in `keptKeys` as normal similarity targets.
        var tinyUnmatchedKeys: Set<String> = []
        var backchannelKeys: Set<String> = []
        var nonTinyKeys: [String] = []
        for (key, stat) in statsByKey {
            let eligibleBase = !stat.hasManual
                && assignments[key]?.source != .voiceprint
                && stat.durationSec < 10.0
                && stat.durationSec / totalTrackSec < 0.02
            let isTinyUnmatched = eligibleBase && stat.turnCount <= 2
            let isBackchannel = eligibleBase
                && stat.turnCount <= 6
                && stat.wordCount > 0
                && stat.wordCount <= 12
                && stat.allTurnsBackchannel
            if isBackchannel { backchannelKeys.insert(key) }
            if isTinyUnmatched {
                tinyUnmatchedKeys.insert(key)
            } else {
                nonTinyKeys.append(key)
            }
        }
        guard !nonTinyKeys.isEmpty else { return [:] }
        nonTinyKeys.sort()

        let substantiveNonTiny = nonTinyKeys.filter { !backchannelKeys.contains($0) }
        let backchannelDominantKey: String? = if substantiveNonTiny.count == 1,
            let only = substantiveNonTiny.first,
            (statsByKey[only]?.durationSec ?? 0) / totalTrackSec >= 0.85 {
            only
        } else {
            nil
        }

        var remap: [String: String] = [:]
        if let dominant = backchannelDominantKey {
            for key in backchannelKeys where key != dominant {
                remap[key] = dominant
            }
        }

        // Remaining similarity target pool excludes only backchannel clusters that were actually folded above.
        let keptKeys = nonTinyKeys.filter { remap[$0] == nil }
        guard !keptKeys.isEmpty else { return remap }

        let singleDominantKey: String? = if keptKeys.count == 1,
            let only = keptKeys.first,
            (statsByKey[only]?.durationSec ?? 0) / totalTrackSec >= 0.75 {
            only
        } else {
            nil
        }
        // Preserve pre-backchannel conservatism for non-backchannel unembedded glitches:
        // only allow the sub-2s unembedded fallback when no multi-turn (3+) cluster existed on the track.
        let legacyNonTinyCount = nonTinyKeys.count

        for key in tinyUnmatchedKeys.sorted() where remap[key] == nil {
            if let dominant = singleDominantKey {
                if let candidateVec = embeddings[key]?.vector,
                   let dominantVec = embeddings[dominant]?.vector {
                    if let sim = Self.cosineSimilarity(candidateVec, dominantVec), sim >= 0.55 {
                        remap[key] = dominant
                    }
                } else if legacyNonTinyCount == 1,
                          (statsByKey[key]?.durationSec ?? .infinity) < VoiceprintStore.minSpeechDuration {
                    // Only sub-2s unembedded glitches on a single-speaker remote track fold into the dominant speaker.
                    remap[key] = dominant
                }
                continue
            }
            guard let candidateVec = embeddings[key]?.vector else { continue }
            var bestTarget: String?
            var bestSim = -Double.infinity
            for kept in keptKeys {
                guard let keptVec = embeddings[kept]?.vector,
                      let sim = Self.cosineSimilarity(candidateVec, keptVec),
                      sim >= 0.55, sim > bestSim else { continue }
                bestSim = sim
                bestTarget = kept
            }
            if let bestTarget {
                remap[key] = bestTarget
            }
        }
        return remap
    }

    private static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Double? {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return nil }
        var dot = 0.0
        var normL = 0.0
        var normR = 0.0
        for i in 0..<lhs.count {
            let a = Double(lhs[i])
            let b = Double(rhs[i])
            dot += a * b
            normL += a * a
            normR += b * b
        }
        let denom = sqrt(normL) * sqrt(normR)
        guard denom > 0 else { return nil }
        return dot / denom
    }
}
