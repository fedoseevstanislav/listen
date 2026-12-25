import Darwin
import Foundation

/// Lightweight, strictly private JSONL log of speaker attribution scores, manual relabels,
/// and automatic contamination cleanups under `StoragePaths.privateRoot`.
public actor SpeakerAttributionLog {
    public struct CandidateEntry: Codable, Equatable, Sendable {
        public let name: String
        public let score: Double
        public let centroidScore: Double
        public let maxSampleScore: Double
        public let sampleCount: Int
    }

    public struct MatchAttemptEvent: Codable, Equatable, Sendable {
        public let type: String
        public let ts: String
        public let meetingID: String
        public let captureMode: String
        public let track: String
        public let cluster: String
        public let durationSec: Double
        public let modelID: String
        public let threshold: Double
        public let marginRequired: Double
        public let outcome: String
        public let matchedProfile: String?
        public let winnerScore: Double?
        public let margin: Double?
        public let topCandidates: [CandidateEntry]
    }

    public struct ManualRelabelEvent: Codable, Equatable, Sendable {
        public let type: String
        public let ts: String
        public let meetingID: String
        public let cluster: String
        public let targetProfile: String
        public let durationSec: Double
        public let enrollmentOutcome: String
    }

    public struct ContaminationPrunedEvent: Codable, Equatable, Sendable {
        public let type: String
        public let ts: String
        public let profile: String
        public let sampleID: String
        public let sourceMeetingID: String?
        public let ownMaxScore: Double
        public let conflictingProfile: String
        public let conflictingScore: Double
    }

    private struct LiveAttemptKey: Hashable {
        let meetingID: String
        let track: String
        let cluster: String
    }

    private struct LiveAttemptState: Equatable {
        let outcome: String
        let matchedProfile: String?
        let topCandidateName: String?
    }

    private let paths: StoragePaths
    private let fileName: String
    private let maxBytes: Int
    private let retainBytes: Int
    private let encoder: JSONEncoder
    private var lastLiveAttempt: [LiveAttemptKey: LiveAttemptState] = [:]

    public init(paths: StoragePaths, fileName: String = "speaker-attribution.jsonl",
                maxBytes: Int = 2 * 1024 * 1024, retainBytes: Int = 1024 * 1024) {
        self.paths = paths
        self.fileName = fileName
        self.maxBytes = max(16_384, maxBytes)
        self.retainBytes = min(maxBytes / 2, max(8_192, retainBytes))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }

    public func logMatchAttempt(
        meetingID: MeetingID?,
        captureMode: CaptureMode,
        track: AudioTrack,
        cluster: String,
        durationSec: Double,
        diagnostics: VoiceprintMatchDiagnostics,
        isFinal: Bool = true
    ) {
        if let meetingID {
            let key = LiveAttemptKey(meetingID: meetingID.description, track: track.rawValue, cluster: cluster)
            if isFinal {
                lastLiveAttempt.removeValue(forKey: key)
            } else {
                let state = LiveAttemptState(
                    outcome: diagnostics.outcome.rawValue,
                    matchedProfile: diagnostics.winner?.displayName,
                    topCandidateName: diagnostics.topCandidates.first?.profile.displayName
                )
                if lastLiveAttempt[key] == state {
                    return
                }
                if lastLiveAttempt.count >= 256 {
                    lastLiveAttempt.removeAll(keepingCapacity: true)
                }
                lastLiveAttempt[key] = state
            }
        }
        let event = MatchAttemptEvent(
            type: "match_attempt",
            ts: Self.timestamp(),
            meetingID: meetingID?.description ?? "",
            captureMode: captureMode.rawValue,
            track: track.rawValue,
            cluster: cluster,
            durationSec: Self.round3(durationSec),
            modelID: diagnostics.modelID,
            threshold: Self.round3(diagnostics.threshold),
            marginRequired: Self.round3(diagnostics.requiredMargin),
            outcome: diagnostics.outcome.rawValue,
            matchedProfile: diagnostics.winner?.displayName,
            winnerScore: diagnostics.winnerScore.map(Self.round4),
            margin: diagnostics.margin.map(Self.round4),
            topCandidates: diagnostics.topCandidates.prefix(3).map {
                CandidateEntry(
                    name: $0.profile.displayName,
                    score: Self.round4($0.score),
                    centroidScore: Self.round4($0.centroidScore),
                    maxSampleScore: Self.round4($0.maxSampleScore),
                    sampleCount: $0.sampleCount
                )
            }
        )
        append(event)
    }

    public func logManualRelabel(
        meetingID: MeetingID,
        cluster: String,
        targetProfile: String,
        durationSec: Double,
        enrollmentOutcome: VoiceprintEnrollmentOutcome
    ) {
        let event = ManualRelabelEvent(
            type: "manual_relabel",
            ts: Self.timestamp(),
            meetingID: meetingID.description,
            cluster: cluster,
            targetProfile: targetProfile,
            durationSec: Self.round3(durationSec),
            enrollmentOutcome: enrollmentOutcome.logLabel
        )
        append(event)
    }

    public func logPrunedSamples(_ pruned: [PrunedVoiceSample]) {
        for item in pruned {
            let event = ContaminationPrunedEvent(
                type: "contamination_pruned",
                ts: Self.timestamp(),
                profile: item.profileName,
                sampleID: item.sampleID,
                sourceMeetingID: item.sourceMeetingID,
                ownMaxScore: Self.round4(item.ownMaxScore),
                conflictingProfile: item.conflictingProfileName,
                conflictingScore: Self.round4(item.conflictingScore)
            )
            append(event)
        }
    }

    private func append<T: Encodable>(_ event: T) {
        do {
            let root = try paths.validatedDirectory(paths.privateRoot)
            guard Self.isSafeFileName(fileName) else { return }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let url = root.appendingPathComponent(fileName)
            guard url.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
                  !Self.isSymlink(url) else { return }
            var line = try encoder.encode(event)
            line.append(0x0A)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
            if (st.st_mode & 0o777) != 0o600 {
                guard fchmod(fd, 0o600) == 0 else { return }
            }
            _ = line.withUnsafeBytes { bytes in
                write(fd, bytes.baseAddress, bytes.count)
            }
            if fstat(fd, &st) == 0, Int(st.st_size) > maxBytes {
                trim(url)
            }
        } catch {
            // Private telemetry is strictly best-effort and never interrupts attribution.
        }
    }

    private func trim(_ url: URL) {
        guard !Self.isSymlink(url),
              let data = try? Data(contentsOf: url),
              data.count > retainBytes else { return }
        let startOffset = data.count - retainBytes
        let tailSlice = data[startOffset...]
        let trimmed: Data
        if let newline = tailSlice.firstIndex(of: 0x0A), newline + 1 < data.endIndex {
            trimmed = Data(data[(newline + 1)...])
        } else {
            // Final event exceeds retainBytes: preserve the complete final line rather than truncating mid-JSON.
            let searchEnd = data.last == 0x0A ? data.index(before: data.endIndex) : data.endIndex
            if let prevNewline = data[..<searchEnd].lastIndex(of: 0x0A), prevNewline + 1 < data.endIndex {
                trimmed = Data(data[(prevNewline + 1)...])
            } else {
                trimmed = data
            }
        }
        try? DurableFile.replace(url, with: trimmed)
    }

    private static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0)
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func round3(_ v: Double) -> Double { (v * 1_000).rounded() / 1_000 }
    private static func round4(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }
}
