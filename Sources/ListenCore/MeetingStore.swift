import Darwin
import Foundation

public enum MeetingStoreError: Error, Equatable, Sendable {
    case notRecording
    case invalidJournal
    case invalidScreenshot
    case invalidCompletionStatus
}

public struct ScreenshotFrame: Sendable {
    public let png: Data
    public let differenceHash: UInt64
    public let appBundle: String

    public init(png: Data, differenceHash: UInt64, appBundle: String) {
        self.png = png
        self.differenceHash = differenceHash
        self.appBundle = appBundle
    }

    // Luminance samples in row-major order from a 9×8 resize.
    public static func differenceHash(luminance: [UInt8]) -> UInt64 {
        precondition(luminance.count == 72)
        var hash: UInt64 = 0
        for row in 0..<8 {
            for column in 0..<8 {
                let offset = row * 9 + column
                hash = (hash << 1) | (luminance[offset] > luminance[offset + 1] ? 1 : 0)
            }
        }
        return hash
    }
}

public actor MeetingStore {
    private struct Journal {
        var seq = 0
        var turns: [TranscriptTurn] = []
        var turnIndices: [String: Int] = [:]
        var screenshots: [LiveEvent.Screenshot] = []
        var end: LiveEvent.End?
        var revision = 1

        mutating func apply(_ event: LiveEvent) {
            seq = event.seq
            switch event.payload {
            case .start: break
            case .turn(let turn):
                if let index = turnIndices[turn.turnID] {
                    if turns[index] == turn { return }
                    turns[index] = turn
                } else {
                    turnIndices[turn.turnID] = turns.count
                    turns.append(turn)
                }
                revision += 1
            case .screenshot(let shot): screenshots.append(shot)
            case .end(let event): end = event
            }
        }
    }

    private struct Meeting {
        let directory: URL
        var manifest: MeetingManifest
        var journal = Journal()
        var lastScreenshotSampleAt: Date?

        var manifestURL: URL { directory.appendingPathComponent("manifest.json") }
        var journalURL: URL { directory.appendingPathComponent("live.jsonl") }
        var markdownURL: URL { directory.appendingPathComponent("meeting.md") }
    }

    private let paths: StoragePaths
    private var active: [MeetingID: Meeting] = [:]

    public init(paths: StoragePaths) {
        self.paths = paths
    }

    @discardableResult
    public func startMeeting(id: MeetingID = MeetingID(), title: String, captureMode: CaptureMode,
                             sttEngine: String, privacyMode: Bool = false, participants: [String] = [],
                             at date: Date = Date()) throws -> MeetingManifest {
        let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard mkdir(directory.path, 0o700) == 0 else { throw DurableFile.error() }
        var meeting = Meeting(directory: directory, manifest: MeetingManifest(
            id: id, title: title, startedAt: date, privacyMode: privacyMode,
            captureMode: captureMode, sttEngine: sttEngine, participants: participants
        ))
        try writeManifest(meeting)
        let descriptor = try DurableFile.openExclusive(meeting.journalURL)
        close(descriptor)
        try append(.start(.init(meetingID: id, title: title, captureMode: captureMode, sttEngine: sttEngine)),
                   at: date, to: &meeting)
        active[id] = meeting
        return meeting.manifest
    }

    public func appendTurn(_ turn: TranscriptTurn, to id: MeetingID, at date: Date = Date()) throws {
        var meeting = try recording(id)
        try append(.turn(turn), at: date, to: &meeting)
        meeting.manifest.revision = meeting.journal.revision
        active[id] = meeting
        try writeManifest(meeting)
    }

    @discardableResult
    public func appendScreenshot(to id: MeetingID, screenShareActive: Bool, at date: Date = Date(),
                                 threshold: Int = 4,
                                 capture: @Sendable () throws -> ScreenshotFrame) throws -> Bool {
        var meeting = try recording(id)
        guard screenShareActive else { return false }
        if let lastSample = meeting.lastScreenshotSampleAt, date.timeIntervalSince(lastSample) < 5 {
            return false
        }
        meeting.lastScreenshotSampleAt = date
        active[id] = meeting
        let frame = try capture()
        if let previous = meeting.journal.screenshots.last,
           let hash = UInt64(previous.dhash, radix: 16),
           (hash ^ frame.differenceHash).nonzeroBitCount <= threshold {
            return false
        }
        guard frame.png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw MeetingStoreError.invalidScreenshot
        }

        let folder = try paths.validatedDirectory(meeting.directory.appendingPathComponent("screenshots"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let number = meeting.journal.screenshots.count + 1
        let name = String(format: "shot_%04d.png", number)
        let url = folder.appendingPathComponent(name)
        try DurableFile.replace(url, with: frame.png)
        let hex = String(frame.differenceHash, radix: 16)
        let shot = LiveEvent.Screenshot(path: "screenshots/\(name)", capturedAt: date,
                                        dhash: String(repeating: "0", count: 16 - hex.count) + hex,
                                        appBundle: frame.appBundle)
        do {
            try append(.screenshot(shot), at: date, to: &meeting)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        active[id] = meeting
        return true
    }

    public func recordHeartbeat(for id: MeetingID, at date: Date = Date()) throws {
        var meeting = try recording(id)
        meeting.manifest.heartbeatAt = max(meeting.manifest.heartbeatAt, date)
        try writeManifest(meeting)
        active[id] = meeting
    }

    @discardableResult
    public func finalizeMeeting(_ id: MeetingID, notes: String = "", status: MeetingStatus = .final,
                                at date: Date = Date()) throws -> MeetingManifest {
        guard status == .final || status == .failed else { throw MeetingStoreError.invalidCompletionStatus }
        var meeting = try recording(id)
        meeting.manifest.status = .finalizing
        try writeManifest(meeting)
        active.removeValue(forKey: id)
        return try finish(meeting, notes: notes, status: status, at: date)
    }

    public static func recoverInterruptedMeetings(in paths: StoragePaths,
                                                  at date: Date = Date()) async throws -> [MeetingManifest] {
        try await MeetingStore(paths: paths).recoverInterruptedMeetings(at: date)
    }

    @discardableResult
    public func recoverInterruptedMeetings(at date: Date = Date(), privateOnly: Bool = false) throws -> [MeetingManifest] {
        var recovered: [MeetingManifest] = []
        var firstError: (any Error)?
        for privacyMode in privateOnly ? [true] : [false, true] {
            do {
                let root = try paths.validatedDirectory(paths.meetingsRoot(privacyMode: privacyMode))
                guard FileManager.default.fileExists(atPath: root.path) else { continue }
                let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                for directory in directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    guard let id = MeetingID(rawValue: directory.lastPathComponent), active[id] == nil else { continue }
                    do {
                        if let manifest = try recover(directory, id: id, privacyMode: privacyMode, at: date) {
                            recovered.append(manifest)
                        }
                    } catch {
                        if firstError == nil { firstError = error }
                    }
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return recovered
    }

    private func recover(_ candidate: URL, id: MeetingID, privacyMode: Bool,
                         at date: Date) throws -> MeetingManifest? {
        let directory = try paths.validatedDirectory(candidate)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let bytes = try DurableFile.readIfPresent(manifestURL) else { return nil }
        let manifest = try Self.decoder().decode(MeetingManifest.self, from: bytes)
        guard manifest.meetingID == id, manifest.privacyMode == privacyMode, manifest.schemaVersion == 1 else {
            throw MeetingStoreError.invalidJournal
        }
        guard CaptureStateMachine.recoveryState(for: manifest.status) == .finalizing else { return nil }
        var meeting = Meeting(directory: directory, manifest: manifest)
        meeting.journal = try readJournal(meeting.journalURL)
        meeting.manifest.revision = max(manifest.revision, meeting.journal.revision)
        if meeting.journal.seq == 0 {
            try append(.start(.init(meetingID: id, title: manifest.title, captureMode: manifest.captureMode,
                                    sttEngine: manifest.sttEngine)), at: manifest.startedAt, to: &meeting)
        }
        meeting.manifest.status = .finalizing
        try writeManifest(meeting)
        let status = meeting.journal.end?.status ?? (meeting.journal.turns.isEmpty ? .failed : .final)
        return try finish(meeting, notes: nil, status: status, at: date)
    }

    private func finish(_ initial: Meeting, notes: String?, status: MeetingStatus,
                        at date: Date) throws -> MeetingManifest {
        var meeting = initial
        let end = meeting.journal.end ?? .init(endedAt: max(date, meeting.manifest.startedAt),
                                              totalTurns: meeting.journal.turns.count, status: status)
        guard var stateMachine = CaptureStateMachine(recovering: meeting.manifest.status),
              stateMachine.handle(.finished(end.status), at: date) else {
            throw MeetingStoreError.invalidCompletionStatus
        }
        if let notes {
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { meeting.manifest.revision += 1 }
            // Persist note revision before publishing the complete Markdown file.
            try writeManifest(meeting)
            try writeMarkdown(meeting, notes: trimmed)
        } else if try !DurableFile.existsWithoutFollowingSymlink(meeting.markdownURL) {
            try writeMarkdown(meeting, notes: "")
        }
        if meeting.journal.end == nil {
            try append(.end(end), at: end.endedAt, to: &meeting)
        }
        meeting.manifest.endedAt = end.endedAt
        meeting.manifest.status = end.status
        try writeManifest(meeting)
        return meeting.manifest
    }

    private func recording(_ id: MeetingID) throws -> Meeting {
        guard let meeting = active[id], meeting.manifest.status == .recording else {
            throw MeetingStoreError.notRecording
        }
        _ = try paths.validatedDirectory(meeting.directory)
        return meeting
    }

    private func append(_ payload: LiveEvent.Payload, at date: Date, to meeting: inout Meeting) throws {
        let event = LiveEvent(seq: meeting.journal.seq + 1, ts: date, payload: payload)
        var line = try Self.encoder().encode(event)
        line.append(10)
        let descriptor = try DurableFile.openJournal(meeting.journalURL)
        defer { close(descriptor) }
        let previousSize = lseek(descriptor, 0, SEEK_END)
        guard previousSize >= 0 else { throw DurableFile.error() }
        do {
            try line.withUnsafeBytes { try DurableFile.write($0, to: descriptor) }
            try DurableFile.sync(descriptor)
        } catch {
            if ftruncate(descriptor, previousSize) == 0 { try? DurableFile.sync(descriptor) }
            throw error
        }
        meeting.journal.apply(event)
    }

    private func readJournal(_ url: URL) throws -> Journal {
        let descriptor: Int32
        do {
            descriptor = try DurableFile.openJournal(url)
        } catch let error as POSIXError where error.code == .ENOENT {
            let created = try DurableFile.openExclusive(url)
            close(created)
            return Journal()
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.readToEnd() ?? Data()
        var journal = Journal()
        var consumed = 0
        for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
            let event = try Self.decoder().decode(LiveEvent.self, from: Data(line))
            guard event.seq == journal.seq + 1, journal.end == nil else { throw MeetingStoreError.invalidJournal }
            switch event.payload {
            case .start where event.seq == 1: break
            case .start: throw MeetingStoreError.invalidJournal
            default: guard event.seq > 1 else { throw MeetingStoreError.invalidJournal }
            }
            journal.apply(event)
            consumed += line.count + 1
        }
        if consumed < data.count {
            // A crash can leave a partial last line. Complete flushed lines stay untouched.
            guard ftruncate(descriptor, Int64(consumed)) == 0 else { throw DurableFile.error() }
            try DurableFile.sync(descriptor)
        }
        return journal
    }

    private func writeManifest(_ meeting: Meeting) throws {
        try DurableFile.replace(meeting.manifestURL, with: Self.encoder().encode(meeting.manifest))
    }

    private func writeMarkdown(_ meeting: Meeting, notes: String) throws {
        let manifest = meeting.manifest
        let started = ISO8601DateFormatter().string(from: manifest.startedAt)
        let participants = try manifest.participants.map(Self.yamlString).joined(separator: ", ")
        var lines = [
            "---",
            "source: listen",
            "document_id: '\(manifest.meetingID)'",
            "meeting_date: '\(started.prefix(10))'",
            "started_at: '\(started)'",
            "stt_engine: \(try Self.yamlString(manifest.sttEngine))",
            "participants: [\(participants)]",
            "privacy_mode: \(manifest.privacyMode)",
            "---",
        ]
        if !notes.isEmpty { lines += ["", "## Notes", "", notes] }
        if !meeting.journal.screenshots.isEmpty {
            lines += ["", "## Screenshots", ""]
            lines += meeting.journal.screenshots.map { "![Screenshot](\($0.path))" }
        }
        lines += ["", "## Transcript", ""]
        lines += meeting.journal.turns.sorted { $0.startSec < $1.startSec }.map { turn in
            let speaker = Self.singleLine(turn.speaker).replacingOccurrences(of: ":", with: "꞉")
            return "\(speaker): \(Self.singleLine(turn.text))"
        }
        try DurableFile.replace(meeting.markdownURL, with: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private static func yamlString(_ value: String) throws -> String {
        if value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 && !CharacterSet.newlines.contains($0) }) {
            return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func singleLine(_ value: String) -> String {
        value.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
