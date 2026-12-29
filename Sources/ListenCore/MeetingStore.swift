import Darwin
import Foundation

public enum MeetingStoreError: Error, Equatable, Sendable {
    case notRecording
    case invalidJournal
    case invalidScreenshot
    case invalidCompletionStatus
    case invalidTitle
    case invalidMarkdown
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

final class MeetingLock: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit {
        // Explicitly unlock before closing so transient posix_spawn children (between fdcopy and fdexec) cannot delay lock release.
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    static func acquire(in directory: URL) throws -> MeetingLock? {
        let url = directory.appendingPathComponent(".active.lock")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw DurableFile.error() }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
              information.st_nlink == 1 else {
            close(descriptor)
            throw POSIXError(.EINVAL)
        }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let failure = DurableFile.error()
            if failure.code == .EINTR { continue }
            close(descriptor)
            if failure.code == .EWOULDBLOCK { return nil }
            throw failure
        }
        return MeetingLock(descriptor: descriptor)
    }
}

public struct MeetingDetails: Sendable {
    public let manifest: MeetingManifest
    public let notes: String
    public let turns: [TranscriptTurn]
    public let screenshotURLs: [URL]
    public let liveTranscriptSequence: Int
}

public actor MeetingStore {
    private struct TitleUpdate: Codable {
        let title: String
        let source: MeetingTitleSource
        let revision: Int
    }

    private struct Journal {
        var seq = 0
        var turns: [TranscriptTurn] = []
        var turnIndices: [String: Int] = [:]
        var liveDraftIDs: Set<String> = []
        var turnsAreSorted = true
        var liveTranscriptSequence = 0
        var screenshots: [LiveEvent.Screenshot] = []
        var end: LiveEvent.End?
        var endSequence: Int?
        var revision = 1

        func liveDrafts(on track: AudioTrack? = nil) -> [TranscriptTurn] {
            guard !liveDraftIDs.isEmpty else { return [] }
            return liveDraftIDs
                .compactMap { turnIndices[$0] }
                .sorted()
                .compactMap { index in
                    let turn = turns[index]
                    guard track == nil || turn.track == track else { return nil }
                    return turn
                }
        }

        mutating func apply(_ event: LiveEvent) {
            seq = event.seq
            switch event.payload {
            case .start: break
            case .turn(let turn):
                if let index = turnIndices[turn.turnID] {
                    if turns[index] == turn { return }
                    let previousStart = turns[index].startSec
                    turns[index] = turn
                    if turn.startSec != previousStart { turnsAreSorted = false }
                } else {
                    if let last = turns.last, turn.startSec < last.startSec {
                        turnsAreSorted = false
                    }
                    turnIndices[turn.turnID] = turns.count
                    turns.append(turn)
                }
                if turn.isFinal { liveDraftIDs.remove(turn.turnID) }
                revision += 1
            case .replaceTurns(let replacement):
                if replacement.transcription == true && !replacement.turns.isEmpty { liveTranscriptSequence = event.seq }
                let removed = Set(replacement.removedTurnIDs)
                var seenIncoming = Set<String>()
                var deduplicatedReverse: [TranscriptTurn] = []
                deduplicatedReverse.reserveCapacity(replacement.turns.count)
                for turn in replacement.turns.reversed() where seenIncoming.insert(turn.turnID).inserted {
                    deduplicatedReverse.append(turn)
                }
                let incoming = Array(deduplicatedReverse.reversed())
                let incomingIDs = seenIncoming
                let hasOnlyNewIDs = incoming.allSatisfy { turnIndices[$0.turnID] == nil }
                let canFastAppend = removed.isEmpty
                    && turnsAreSorted
                    && hasOnlyNewIDs
                    && zip(incoming, incoming.dropFirst()).allSatisfy { $0.startSec <= $1.startSec }
                    && (turns.last?.startSec ?? -.infinity) <= (incoming.first?.startSec ?? .infinity)
                if canFastAppend {
                    turns.reserveCapacity(turns.count + incoming.count)
                    for turn in incoming {
                        turnIndices[turn.turnID] = turns.count
                        turns.append(turn)
                    }
                } else {
                    if !removed.isEmpty || !hasOnlyNewIDs {
                        turns.removeAll { removed.contains($0.turnID) || incomingIDs.contains($0.turnID) }
                    }
                    turns.append(contentsOf: incoming)
                    turns.sort { $0.startSec < $1.startSec }
                    turnIndices = Dictionary(uniqueKeysWithValues: turns.enumerated().lazy.map { ($0.element.turnID, $0.offset) })
                    turnsAreSorted = true
                }
                let replacesLiveDraft = !removed.isDisjoint(with: liveDraftIDs)
                let draftIDs = incoming.filter {
                    !$0.isFinal && (replacement.transcription == true || replacesLiveDraft || liveDraftIDs.contains($0.turnID))
                }.map(\.turnID)
                liveDraftIDs.subtract(removed)
                liveDraftIDs.formUnion(draftIDs)
                revision += 1
            case .screenshot(let shot): screenshots.append(shot)
            case .end(let event):
                end = event
                endSequence = seq
            case .resume:
                end = nil
                endSequence = nil
                revision += 1
            }
        }
    }

    private struct Meeting {
        let directory: URL
        let lock: MeetingLock
        var manifest: MeetingManifest
        var journal = Journal()
        var lastScreenshotSampleAt: Date?

        var manifestURL: URL { directory.appendingPathComponent("manifest.json") }
        var journalURL: URL { directory.appendingPathComponent("live.jsonl") }
        var markdownURL: URL { directory.appendingPathComponent("meeting.md") }
        var pendingTitleURL: URL { directory.appendingPathComponent(".pending-title.json") }
    }

    private let paths: StoragePaths
    private let onLifecycleEvent: (@Sendable (MeetingLifecycleEvent) -> Void)?
    private var active: [MeetingID: Meeting] = [:]
    private var searchCache: [MeetingID: (revision: Int, privacyMode: Bool, text: String)] = [:]
    private var searchCacheOrder: [MeetingID] = []
    private static let maxSearchCacheEntries = 64

    public init(paths: StoragePaths,
                onLifecycleEvent: (@Sendable (MeetingLifecycleEvent) -> Void)? = nil) {
        self.paths = paths
        self.onLifecycleEvent = onLifecycleEvent
    }

    @discardableResult
    public func startMeeting(id: MeetingID = MeetingID(), title: String, captureMode: CaptureMode,
                             sttEngine: String, privacyMode: Bool = false, participants: [String] = [],
                             titleSource: MeetingTitleSource? = nil, calendarEventID: String? = nil,
                             at date: Date = Date()) throws -> MeetingManifest {
        let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard mkdir(directory.path, 0o700) == 0 else { throw DurableFile.error() }
        guard let lock = try MeetingLock.acquire(in: directory) else { throw POSIXError(.EWOULDBLOCK) }
        var meeting = Meeting(directory: directory, lock: lock, manifest: MeetingManifest(
            id: id, title: title, startedAt: date, privacyMode: privacyMode,
            captureMode: captureMode, sttEngine: sttEngine, participants: participants, titleSource: titleSource,
            calendarEventID: calendarEventID
        ))
        try writeManifest(meeting)
        let descriptor = try DurableFile.openExclusive(meeting.journalURL)
        close(descriptor)
        try append(.start(.init(meetingID: id, title: title, captureMode: captureMode, sttEngine: sttEngine)),
                   at: date, to: &meeting)
        active[id] = meeting
        return meeting.manifest
    }

    public func reopenMeeting(id: MeetingID, privacyMode: Bool, at date: Date = Date()) throws -> MeetingManifest {
        guard active[id] == nil, var meeting = try completedMeeting(id, privacyMode: privacyMode),
              meeting.manifest.endedAt != nil, meeting.journal.end != nil else {
            throw MeetingStoreError.notRecording
        }
        let draft = try draftURL(id)
        // A completed meeting's notes are in Markdown. Discard a draft left after its final write.
        if unlink(draft.path) != 0, errno != ENOENT { throw DurableFile.error() }
        let completed = meeting.manifest
        meeting.manifest.status = .recording
        meeting.manifest.endedAt = nil
        meeting.manifest.heartbeatAt = max(meeting.manifest.heartbeatAt, date)
        meeting.manifest.revision += 1
        do {
            // Until the resume event is durable, recovery uses the previous end event.
            try writeManifest(meeting)
            try append(.resume, at: date, to: &meeting)
        } catch {
            meeting.manifest = completed
            try? writeManifest(meeting)
            throw error
        }
        active[id] = meeting
        return meeting.manifest
    }

    public func appendTurn(_ turn: TranscriptTurn, to id: MeetingID, at date: Date = Date()) throws {
        var meeting = try recording(id)
        let previousRevision = meeting.journal.revision
        let assignment = meeting.journal.turns.last {
            $0.speakerSource == .manual && $0.speakerGroup == turn.speakerGroup
        }
        let effective = assignment.map {
            turn.assigningSpeaker($0.speaker, source: .manual, cluster: turn.speakerGroup)
        } ?? turn
        try append(.turn(effective.normalizingText()), at: date, to: &meeting)
        meeting.manifest.revision += meeting.journal.revision - previousRevision
        active[id] = meeting
        try writeManifest(meeting)
    }

    /// Replace the uncommitted transcript for one track in a single journal event.
    func replaceLiveTurns(_ turns: [TranscriptTurn], on track: AudioTrack, in id: MeetingID,
                          dictionary: PersonalDictionary = PersonalDictionary()) throws
        -> (turns: [TranscriptTurn], manifestError: (any Error)?) {
        var meeting = try recording(id)
        let drafts = meeting.journal.liveDrafts(on: track)
        var availableIDs = Set(drafts.map(\.turnID))
        let labeled = drafts.filter { !$0.speakerGroup.hasPrefix("\(track.rawValue):live:") || $0.speakerSource == .manual }
        let pieces = turns.flatMap { turn -> [TranscriptTurn] in
            let overlapping = labeled.filter { Self.overlap($0, turn) > 0 }
            guard let words = turn.words, !overlapping.isEmpty else { return [turn] }
            let labels = words.map { word -> String? in
                // Keep existing speaker boundaries while the revised text waits for the next live pass.
                let match = overlapping.max {
                    Self.overlap($0, from: word.startSec, to: word.endSec)
                        < Self.overlap($1, from: word.startSec, to: word.endSec)
                }
                if let match, Self.overlap(match, from: word.startSec, to: word.endSec) > 0 { return match.speakerGroup }
                return overlapping.contains { $0.speakerSource == .manual } ? turn.speakerGroup : nil
            }
            let split = turn.splitByWordLabels(labels)
            return split.isEmpty ? [turn] : split.map { $0.0 }
        }
        let revised = pieces.map { turn in
            let overlaps = drafts.filter { Self.overlap($0, turn) > 0 }
            let previous = overlaps.filter { availableIDs.contains($0.turnID) }.max {
                Self.overlap($0, turn) < Self.overlap($1, turn)
            }
            if let previous { availableIDs.remove(previous.turnID) }
            let corrected = dictionary.applyingReplacements(to: turn).normalizingText()
            let identified = corrected.withID(previous?.turnID ?? turn.turnID, isFinal: turn.isFinal)
            let best = overlaps.max {
                Self.overlap($0, turn) < Self.overlap($1, turn)
            }
            if let best, best.speakerSource == .manual {
                return identified.assigningSpeaker(best.speaker, source: .manual, cluster: best.speakerGroup)
            }
            // An ID can be reused from a weaker match after the best match's ID was taken.
            let speaker = previous?.speakerSource == .manual ? best : previous
            if let speaker, !speaker.speakerGroup.hasPrefix("\(track.rawValue):live:") {
                return identified.assigningSpeaker(speaker.speaker, source: speaker.speakerSource,
                                                   cluster: speaker.speakerGroup)
            }
            return identified
        }
        var seenRevised = Set<String>()
        let deduplicatedRevised = Array(revised.reversed().filter { seenRevised.insert($0.turnID).inserted }.reversed())
        // A retry after saving a cloud response can encounter the same final IDs.
        let changed = deduplicatedRevised.filter { turn in
            guard let index = meeting.journal.turnIndices[turn.turnID] else { return true }
            return meeting.journal.turns[index] != turn && meeting.journal.liveDraftIDs.contains(turn.turnID)
        }
        let removed = drafts.filter { !deduplicatedRevised.contains($0) }.map(\.turnID)
        if !removed.isEmpty || !changed.isEmpty {
            try append(.replaceTurns(.init(removedTurnIDs: removed, turns: changed, transcription: true)),
                       at: Date(), to: &meeting)
            meeting.manifest.revision += 1
            updateParticipants(&meeting)
            active[id] = meeting
            do { try writeManifest(meeting) }
            catch { return (changed, error) }
        }
        return (changed, nil)
    }

    func finalizeLiveTurns(for id: MeetingID) throws -> [TranscriptTurn] {
        var meeting = try recording(id)
        if try promoteLiveDrafts(in: &meeting, at: Date()) {
            active[id] = meeting
            try writeManifest(meeting)
        }
        return meeting.journal.turns
    }

    private static func overlap(_ lhs: TranscriptTurn, _ rhs: TranscriptTurn) -> Double {
        overlap(lhs, from: rhs.startSec, to: rhs.endSec)
    }

    private static func overlap(_ turn: TranscriptTurn, from start: Double, to end: Double) -> Double {
        min(turn.endSec, end) - max(turn.startSec, start)
    }

    @discardableResult
    private func promoteLiveDrafts(in meeting: inout Meeting, at date: Date) throws -> Bool {
        let drafts = meeting.journal.liveDrafts()
        guard !drafts.isEmpty else { return false }
        try append(.replaceTurns(.init(removedTurnIDs: drafts.map(\.turnID),
                                      turns: drafts.map { $0.withID($0.turnID, isFinal: true) })),
                   at: date, to: &meeting)
        meeting.manifest.revision += 1
        updateParticipants(&meeting)
        return true
    }

    @discardableResult
    public func appendScreenshot(to id: MeetingID, screenShareActive: Bool, at date: Date = Date(),
                                 threshold: Int = ScreenShareMonitor.defaultThreshold,
                                 interval: TimeInterval = ScreenShareMonitor.defaultInterval,
                                 capture: @Sendable () throws -> ScreenshotFrame) throws -> Bool {
        try appendScreenshot(to: id, screenShareActive: screenShareActive, at: date, threshold: threshold,
                             interval: interval, unencoded: {
            let frame = try capture()
            return UnencodedScreenFrame(differenceHash: frame.differenceHash, appBundle: frame.appBundle) { frame.png }
        })
    }

    func appendScreenshot(to id: MeetingID, screenShareActive: Bool, at date: Date,
                          threshold: Int, interval: TimeInterval,
                          unencoded: @Sendable () throws -> UnencodedScreenFrame) throws -> Bool {
        var meeting = try recording(id)
        guard screenShareActive else { return false }
        if let lastSample = meeting.lastScreenshotSampleAt, date.timeIntervalSince(lastSample) < interval {
            return false
        }
        meeting.lastScreenshotSampleAt = date
        active[id] = meeting
        let frame = try unencoded()
        if let previous = meeting.journal.screenshots.last,
           let hash = UInt64(previous.dhash, radix: 16),
           (hash ^ frame.differenceHash).nonzeroBitCount <= threshold {
            return false
        }
        let png = try frame.encodePNG()
        guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw MeetingStoreError.invalidScreenshot
        }

        let folder = try paths.validatedDirectory(meeting.directory.appendingPathComponent("screenshots"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let number = meeting.journal.screenshots.count + 1
        let name = Self.screenshotName(number)
        let url = folder.appendingPathComponent(name)
        try DurableFile.replace(url, with: png)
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

    public func recordSpeechModel(_ model: String?, for id: MeetingID) throws {
        guard let model, !model.isEmpty else { return }
        var meeting = try recording(id)
        guard meeting.manifest.speechModelUsed != model else { return }
        meeting.manifest.speechModelUsed = model
        try writeManifest(meeting)
        active[id] = meeting
    }

    @discardableResult
    public func finalizeMeeting(_ id: MeetingID, notes: String? = nil, status: MeetingStatus = .final,
                                at date: Date = Date()) throws -> MeetingManifest {
        guard status == .final || status == .failed else { throw MeetingStoreError.invalidCompletionStatus }
        var meeting = try recording(id)
        meeting.manifest.status = .finalizing
        try writeManifest(meeting)
        active.removeValue(forKey: id)
        return try withExtendedLifetime(meeting.lock) {
            try finish(meeting, notes: notes ?? savedNotes(meeting), status: status, at: date)
        }
    }

    public func listMeetings() throws -> [MeetingManifest] {
        try [false, true].flatMap { privacyMode -> [MeetingManifest] in
            let root = try paths.validatedDirectory(paths.meetingsRoot(privacyMode: privacyMode))
            guard FileManager.default.fileExists(atPath: root.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .compactMap { directory in
                    guard let id = MeetingID(rawValue: directory.lastPathComponent) else { return nil }
                    do {
                        let directory = try paths.validatedDirectory(directory)
                        if active[id]?.manifest.privacyMode == privacyMode { return try recording(id).manifest }
                        let manifest = try readManifest(directory, id: id, privacyMode: privacyMode)
                        if try DurableFile.existsWithoutFollowingSymlink(directory.appendingPathComponent(".pending-title.json")),
                           let recovered = try completedMeeting(id, privacyMode: privacyMode) { return recovered.manifest }
                        return manifest
                    } catch {
                        return nil
                    }
                }
        }.sorted { $0.startedAt > $1.startedAt }
    }

    public func meetingContentMatches(_ query: String, in meeting: MeetingManifest) -> Bool {
        guard !query.isEmpty, meeting.endedAt != nil else { return false }
        let id = meeting.meetingID
        let privacyMode = meeting.privacyMode
        if let cached = searchCache[id], cached.revision == meeting.revision, cached.privacyMode == privacyMode {
            return cached.text.localizedStandardContains(query)
        }
        do {
            let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
            let url = directory.appendingPathComponent("meeting.md")
            guard let data = try DurableFile.readIfPresent(url),
                  let markdown = String(data: data, encoding: .utf8) else { return false }
            let body: String
            if markdown.hasPrefix("---\n"), let headerEnd = markdown.range(of: "\n---\n") {
                body = String(markdown[headerEnd.upperBound...])
            } else {
                body = markdown
            }
            if searchCache[id] == nil {
                if searchCache.count >= Self.maxSearchCacheEntries, let oldest = searchCacheOrder.first {
                    searchCacheOrder.removeFirst()
                    searchCache.removeValue(forKey: oldest)
                }
                searchCacheOrder.append(id)
            }
            searchCache[id] = (meeting.revision, privacyMode, body)
            return body.localizedStandardContains(query)
        } catch {
            return false
        }
    }

    public func deleteMeeting(id: MeetingID, privacyMode: Bool) throws {
        guard active[id] == nil else { throw POSIXError(.EBUSY) }
        let root = try paths.validatedDirectory(paths.meetingsRoot(privacyMode: privacyMode))
        let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
        guard directory.pathComponents.dropLast().elementsEqual(root.pathComponents) else {
            throw StoragePathError.redirectedDirectory
        }
        guard try DurableFile.existsWithoutFollowingSymlink(directory) else { return }
        let archive = try paths.validatedDirectory(paths.audioDirectory(id: id))
        guard let lock = try MeetingLock.acquire(in: directory) else { throw POSIXError(.EBUSY) }
        try withExtendedLifetime(lock) {
            // Keep the meeting available for retry if removing its archive fails.
            try DurableFile.removeDirectory(at: archive)
            try DurableFile.removeDirectory(at: directory)
        }
        searchCache.removeValue(forKey: id)
    }

    public func details(for id: MeetingID, privacyMode: Bool) throws -> MeetingDetails? {
        if active[id]?.manifest.privacyMode == privacyMode {
            let meeting = try recording(id)
            return try MeetingDetails(manifest: meeting.manifest, notes: savedNotes(meeting),
                                      turns: meeting.journal.turns, screenshotURLs: screenshotURLs(in: meeting),
                                      liveTranscriptSequence: meeting.journal.liveTranscriptSequence)
        }
        guard let meeting = try completedMeeting(id, privacyMode: privacyMode) else { return nil }
        return try withExtendedLifetime(meeting.lock) {
            try MeetingDetails(manifest: meeting.manifest, notes: savedNotes(meeting),
                               turns: meeting.journal.turns, screenshotURLs: screenshotURLs(in: meeting),
                               liveTranscriptSequence: meeting.journal.liveTranscriptSequence)
        }
    }

    public func availableAudioArchives(for manifests: [MeetingManifest]) -> Set<MeetingID> {
        Set(manifests.compactMap { manifest in
            availableAudioTracks(for: manifest).isEmpty ? nil : manifest.meetingID
        })
    }

    public func availableAudioTracks(for manifest: MeetingManifest) -> Set<AudioTrack> {
        guard !Task.isCancelled, manifest.endedAt != nil else { return [] }
        let id = manifest.meetingID
        let privacyMode = manifest.privacyMode
        do {
            let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
            guard let saved = try readManifest(directory, id: id, privacyMode: privacyMode),
                  saved.endedAt != nil, saved.status == .final || saved.status == .failed else { return [] }
            // Both meeting scopes use the same local-only audio root.
            return Set(try paths.archiveTracks(for: id).keys)
        } catch {
            return []
        }
    }

    public func previousBrief(for current: MeetingManifest, among candidates: [MeetingManifest]) throws
        -> PreviousMeetingBrief? {
        let completed = candidates.filter { $0.endedAt != nil }
        guard let previous = MeetingSeriesMatcher.findPreviousMeeting(for: current, among: completed) else { return nil }
        let directory = try paths.validatedDirectory(
            paths.meetingDirectory(id: previous.meetingID, privacyMode: previous.privacyMode))
        guard let manifest = try readManifest(directory, id: previous.meetingID, privacyMode: previous.privacyMode),
              manifest.endedAt != nil else { return nil }
        let notes = try markdownNotes(at: directory.appendingPathComponent("meeting.md"))
        return MeetingSeriesMatcher.extractBrief(notes: notes, manifest: manifest)
    }

    private func screenshotURLs(in meeting: Meeting) -> [URL] {
        guard !meeting.journal.screenshots.isEmpty,
              let folder = try? paths.validatedDirectory(meeting.directory.appendingPathComponent("screenshots"))
        else { return [] }
        return meeting.journal.screenshots.enumerated().compactMap { index, screenshot in
            let name = Self.screenshotName(index + 1)
            guard screenshot.path == "screenshots/\(name)" else { return nil }
            let url = folder.appendingPathComponent(name)
            return (try? DurableFile.existsWithoutFollowingSymlink(url)) == true ? url : nil
        }
    }

    private static func screenshotName(_ number: Int) -> String {
        String(format: "shot_%04d.png", number)
    }

    @discardableResult
    public func renameMeeting(id: MeetingID, privacyMode: Bool, title: String) throws -> MeetingManifest {
        try renameMeeting(id: id, privacyMode: privacyMode, title: title, source: .manual)
    }

    @discardableResult
    public func applyAutomaticTitle(_ title: String, to id: MeetingID, privacyMode: Bool) throws -> MeetingManifest {
        try renameMeeting(id: id, privacyMode: privacyMode, title: title, source: .automatic)
    }

    private func renameMeeting(id: MeetingID, privacyMode: Bool, title: String,
                               source: MeetingTitleSource) throws -> MeetingManifest {
        guard let title = MeetingTitleGenerator.sanitizedTitle(title) else { throw MeetingStoreError.invalidTitle }
        let isActive = active[id]?.manifest.privacyMode == privacyMode
        guard var meeting = try (isActive ? recording(id) : completedMeeting(id, privacyMode: privacyMode)) else {
            throw MeetingStoreError.notRecording
        }
        let lock = meeting.lock
        return try withExtendedLifetime(lock) {
            if source == .automatic, meeting.manifest.titleSource != .placeholder { return meeting.manifest }
            if meeting.manifest.title == title,
               meeting.manifest.titleSource == source
                || (source == .manual && meeting.manifest.titleSource == .placeholder) {
                return meeting.manifest
            }
            let update = TitleUpdate(title: title, source: source, revision: meeting.manifest.revision + 1)
            let markdown = try markdownRenaming(meeting, to: title)
            // The lock serializes store readers and writers. The durable intent lets either replacement be replayed.
            try DurableFile.replace(meeting.pendingTitleURL, with: Self.encoder().encode(update))
            try publishTitle(update, markdown: markdown, in: &meeting)
            if isActive { active[id] = meeting }
            return meeting.manifest
        }
    }

    private func resumeTitleUpdate(in meeting: inout Meeting) throws {
        guard let data = try DurableFile.readIfPresent(meeting.pendingTitleURL) else { return }
        let update = try Self.decoder().decode(TitleUpdate.self, from: data)
        let markdown = try markdownRenaming(meeting, to: update.title)
        try publishTitle(update, markdown: markdown, in: &meeting)
    }

    private func publishTitle(_ update: TitleUpdate, markdown: Data, in meeting: inout Meeting) throws {
        meeting.manifest.title = update.title
        meeting.manifest.titleSource = update.source
        meeting.manifest.revision = update.revision
        try DurableFile.replace(meeting.markdownURL, with: markdown)
        try writeManifest(meeting)
        if unlink(meeting.pendingTitleURL.path) != 0, errno != ENOENT { throw DurableFile.error() }
        emitLifecycleEvent(.titled, for: meeting.manifest)
    }

    private func markdownRenaming(_ meeting: Meeting, to title: String) throws -> Data {
        guard let data = try DurableFile.readIfPresent(meeting.markdownURL) else {
            var renamed = meeting
            renamed.manifest.title = title
            return try markdownData(renamed, notes: savedNotes(meeting))
        }
        guard var markdown = String(data: data, encoding: .utf8), markdown.hasPrefix("---\n"),
              let headerEnd = markdown.range(of: "\n---\n") else { throw MeetingStoreError.invalidMarkdown }
        let titleLine = "\ntitle: \(try Self.yamlString(title))"
        if let start = markdown[..<headerEnd.lowerBound].range(of: "\ntitle:"),
           let end = markdown[start.upperBound...].firstIndex(of: "\n") {
            markdown.replaceSubrange(start.lowerBound..<end, with: titleLine)
        } else {
            markdown.insert(contentsOf: titleLine, at: headerEnd.lowerBound)
        }
        return Data(markdown.utf8)
    }

    @discardableResult
    public func updateCaptureMode(_ captureMode: CaptureMode, in id: MeetingID,
                                  privacyMode: Bool) throws -> MeetingManifest {
        if active[id]?.manifest.privacyMode == privacyMode {
            var meeting = try recording(id)
            guard meeting.manifest.captureMode != captureMode else { return meeting.manifest }
            meeting.manifest.captureMode = captureMode
            meeting.manifest.revision += 1
            try writeManifest(meeting)
            active[id] = meeting
            return meeting.manifest
        }
        guard var meeting = try completedMeeting(id, privacyMode: privacyMode) else {
            throw MeetingStoreError.notRecording
        }
        let lock = meeting.lock
        return try withExtendedLifetime(lock) {
            guard meeting.manifest.captureMode != captureMode else { return meeting.manifest }
            meeting.manifest.captureMode = captureMode
            meeting.manifest.revision += 1
            try writeManifest(meeting)
            return meeting.manifest
        }
    }

    /// Instantly collapses microphone turns to solo-mic (`Me`) and transitions `captureMode` to `.onlineSolo`
    /// under one meeting lock and a single manifest write, without re-diarizing audio tracks.
    /// Preserves explicit manual labels and normalizes auto-generated `"System Speaker "` prefixes to `"Speaker "`.
    public func collapseMicToSolo(in id: MeetingID, privacyMode: Bool) throws -> MeetingDetails {
        try updateSpeakers(in: id, privacyMode: privacyMode, targetCaptureMode: .onlineSolo) { turns in
            turns.compactMap { turn -> (TranscriptTurn, [TranscriptTurn])? in
                if turn.track == .mic {
                    // Preserve explicit manual speaker labels and their original cluster identity for future reanalysis.
                    guard turn.speakerSource != .manual else { return nil }
                    let updated = turn.assigningSpeaker("Me", source: .trackDefault, cluster: "mic:me")
                    return updated == turn ? nil : (turn, [updated])
                } else if turn.track == .system,
                          turn.speakerSource == .diarizer,
                          turn.speaker.hasPrefix("System Speaker ") {
                    let normalized = String(turn.speaker.dropFirst("System ".count))
                    let updated = turn.assigningSpeaker(normalized, source: .diarizer, cluster: turn.speakerCluster)
                    return updated == turn ? nil : (turn, [updated])
                }
                return nil
            }
        }
    }

    @discardableResult
    public func saveNotes(_ notes: String, for id: MeetingID, privacyMode: Bool) throws -> MeetingManifest {
        if active[id]?.manifest.privacyMode == privacyMode {
            var meeting = try recording(id)
            guard try savedNotes(meeting) != notes else { return meeting.manifest }
            let draft = try draftURL(id)
            try FileManager.default.createDirectory(at: draft.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try DurableFile.replace(draft, with: Data(notes.utf8))
            meeting.manifest.revision += 1
            active[id] = meeting
            try writeManifest(meeting)
            return meeting.manifest
        }
        guard var meeting = try completedMeeting(id, privacyMode: privacyMode) else {
            throw MeetingStoreError.notRecording
        }
        let lock = meeting.lock
        return try withExtendedLifetime(lock) {
            guard try savedNotes(meeting) != notes else { return meeting.manifest }
            try writeMarkdown(meeting, notes: notes)
            meeting.manifest.revision += 1
            try writeManifest(meeting)
            emitLifecycleEvent(.updated, for: meeting.manifest)
            return meeting.manifest
        }
    }

    public func relabelSpeaker(in id: MeetingID, privacyMode: Bool, clusterLabel: String, name: String)
        throws -> MeetingDetails {
        try updateSpeakers(in: id, privacyMode: privacyMode, publishWhileRecording: true) { turns in
            guard let target = turns.first(where: { $0.speakerGroup == clusterLabel }) else { return [] }
            let livePrefix = "\(target.track.rawValue):live:"
            let isLiveCluster = clusterLabel.hasPrefix(livePrefix)
            return turns.filter { turn in
                if isLiveCluster {
                    return turn.track == target.track && turn.speaker == target.speaker
                        && turn.speakerGroup.hasPrefix(livePrefix)
                }
                return turn.speakerGroup == clusterLabel
            }.map {
                ($0, [$0.assigningSpeaker(name, source: .manual, cluster: clusterLabel)])
            }
        }
    }

    public func renameSpeaker(in id: MeetingID, privacyMode: Bool, from oldName: String, to newName: String)
        throws -> MeetingDetails? {
        let oldKey = VoiceprintStore.nameKey(oldName)
        let targetName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldKey.isEmpty, !targetName.isEmpty else { return nil }
        var didChange = false
        let details = try updateSpeakers(in: id, privacyMode: privacyMode, publishWhileRecording: true) { turns in
            let matches = turns.filter {
                VoiceprintStore.nameKey($0.speaker) == oldKey && $0.speaker != targetName
            }
            didChange = !matches.isEmpty
            return matches.map {
                ($0, [$0.assigningSpeaker(targetName, source: .manual, cluster: $0.speakerCluster)])
            }
        }
        return didChange ? details : nil
    }

    public func applyResolvedSpeakers(_ turns: [TranscriptTurn], to id: MeetingID, privacyMode: Bool)
        throws -> MeetingDetails {
        let byID = Dictionary(turns.map { ($0.turnID, [$0]) }, uniquingKeysWith: { first, _ in first })
        return try applyResolvedSpeakers(byID, to: id, privacyMode: privacyMode)
    }

    func applyResolvedSpeakers(_ replacements: [String: [TranscriptTurn]], to id: MeetingID, privacyMode: Bool,
                               basedOn snapshot: [TranscriptTurn]? = nil) throws -> MeetingDetails {
        try Task.checkCancellation()
        let originals = snapshot.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.turnID, $0) }) }
        return try updateSpeakers(in: id, privacyMode: privacyMode) { current in
            var manualNames: [String: Set<String>] = [:]
            let matches = current.compactMap { turn -> (TranscriptTurn, [TranscriptTurn])? in
                guard let resolved = replacements[turn.turnID], !resolved.isEmpty else { return nil }
                if let originals {
                    guard let original = originals[turn.turnID], original.isFinal == turn.isFinal,
                          original.startSec == turn.startSec, original.endSec == turn.endSec,
                          original.text == turn.text, original.words == turn.words else { return nil }
                }
                if turn.speakerSource == .manual {
                    // The label may have arrived while the diarizer was running.
                    guard let best = resolved.max(by: { Self.overlap($0, turn) < Self.overlap($1, turn) }),
                          let cluster = best.speakerCluster else { return nil }
                    // Never propagate a manual label across the catch-all solo-mic cluster ("mic:me"),
                    // and never carry a collapsed solo-mic manual label onto newly separated shared-mic clusters.
                    if cluster == "mic:me" {
                        return (turn, [turn])
                    }
                    if turn.speakerCluster == "mic:me" {
                        return (turn, resolved)
                    }
                    manualNames[cluster, default: []].insert(turn.speaker)
                    return (turn, [turn.assigningSpeaker(turn.speaker, source: .manual, cluster: cluster)])
                }
                return (turn, resolved)
            }
            return matches.map { turn, resolved in
                (turn, resolved.map { piece in
                    guard let cluster = piece.speakerCluster else { return turn }
                    if turn.speakerSource == .manual && turn.speakerCluster != "mic:me" { return piece }
                    let target = (snapshot == nil && resolved.count == 1) ? turn : piece
                    if let names = manualNames[cluster], names.count == 1, let name = names.first {
                        return target.assigningSpeaker(name, source: .manual, cluster: cluster)
                    }
                    return target.assigningSpeaker(piece.speaker, source: piece.speakerSource, cluster: cluster)
                })
            }
        }
    }

    private func updateSpeakers(in id: MeetingID, privacyMode: Bool, publishWhileRecording: Bool = false,
                                targetCaptureMode: CaptureMode? = nil,
                                updates: ([TranscriptTurn]) -> [(TranscriptTurn, [TranscriptTurn])]) throws -> MeetingDetails {
        let isActive = active[id]?.manifest.privacyMode == privacyMode
        guard var meeting = try (isActive ? recording(id) : completedMeeting(id, privacyMode: privacyMode)) else {
            throw MeetingStoreError.notRecording
        }
        _ = try paths.validatedDirectory(meeting.directory)
        let lock = meeting.lock
        return try withExtendedLifetime(lock) {
            let changed = updates(meeting.journal.turns).filter { old, revised in revised != [old] }
            let modeChanged = targetCaptureMode != nil && targetCaptureMode != meeting.manifest.captureMode
            if let (old, revised) = changed.first {
                let payload: LiveEvent.Payload
                if changed.count == 1, revised.count == 1, let turn = revised.first, turn.turnID == old.turnID {
                    payload = .turn(turn)
                } else {
                    payload = .replaceTurns(.init(removedTurnIDs: changed.map { $0.0.turnID },
                                                 turns: changed.flatMap { $0.1 }))
                }
                try append(payload, at: Date(), to: &meeting)
                if let targetCaptureMode {
                    meeting.manifest.captureMode = targetCaptureMode
                }
                if isActive {
                    meeting.manifest.revision += 1
                    updateParticipants(&meeting)
                    active[id] = meeting
                    try writeManifest(meeting)
                } else {
                    try publishSpeakerAmendments(&meeting)
                }
            } else if let targetCaptureMode, modeChanged {
                meeting.manifest.captureMode = targetCaptureMode
                meeting.manifest.revision += 1
                if isActive { active[id] = meeting }
                try writeManifest(meeting)
            }
            let notes = try savedNotes(meeting)
            if !changed.isEmpty && isActive && publishWhileRecording { try writeMarkdown(meeting, notes: notes) }
            return MeetingDetails(manifest: meeting.manifest, notes: notes, turns: meeting.journal.turns,
                                  screenshotURLs: screenshotURLs(in: meeting),
                                  liveTranscriptSequence: meeting.journal.liveTranscriptSequence)
        }
    }

    private func publishSpeakerAmendments(_ meeting: inout Meeting) throws {
        guard let end = meeting.journal.endSequence else { return }
        let committed = max(meeting.manifest.speakerRevisionThrough ?? end, end)
        guard meeting.journal.seq > committed else { return }
        let notes = try savedNotes(meeting)
        updateParticipants(&meeting)
        meeting.manifest.revision += meeting.journal.seq - committed
        meeting.manifest.speakerRevisionThrough = meeting.journal.seq
        try writeMarkdown(meeting, notes: notes)
        try writeManifest(meeting)
        emitLifecycleEvent(.updated, for: meeting.manifest)
    }

    private func updateParticipants(_ meeting: inout Meeting) {
        var seen = Set<String>()
        meeting.manifest.participants = meeting.journal.turns.filter(\.isFinal).map(\.speaker)
            .filter { seen.insert($0).inserted }
    }

    private func completedMeeting(_ id: MeetingID, privacyMode: Bool) throws -> Meeting? {
        let directory = try paths.validatedDirectory(paths.meetingDirectory(id: id, privacyMode: privacyMode))
        guard let lock = try MeetingLock.acquire(in: directory),
              let manifest = try readManifest(directory, id: id, privacyMode: privacyMode),
              manifest.status == .final || manifest.status == .failed else { return nil }
        var meeting = Meeting(directory: directory, lock: lock, manifest: manifest)
        meeting.journal = try readJournal(meeting.journalURL)
        try resumeTitleUpdate(in: &meeting)
        try publishSpeakerAmendments(&meeting)
        return meeting
    }

    private func draftURL(_ id: MeetingID) throws -> URL {
        try paths.validatedDirectory(paths.privateRoot.appendingPathComponent("notes-drafts"))
            .appendingPathComponent(id.description)
    }

    private func savedNotes(_ meeting: Meeting) throws -> String {
        if meeting.manifest.status == .recording || meeting.manifest.status == .finalizing,
           let draft = try DurableFile.readIfPresent(draftURL(meeting.manifest.meetingID)) {
            return String(decoding: draft, as: UTF8.self)
        }
        return try markdownNotes(at: meeting.markdownURL, hasScreenshots: !meeting.journal.screenshots.isEmpty)
    }

    private func markdownNotes(at url: URL, hasScreenshots: Bool? = nil) throws -> String {
        guard let data = try DurableFile.readIfPresent(url) else { return "" }
        let markdown = String(decoding: data, as: UTF8.self)
        guard let start = markdown.range(of: "\n---\n\n## Notes\n\n"),
              let transcript = markdown.range(of: "\n\n## Transcript\n\n", options: .backwards),
              start.upperBound <= transcript.lowerBound else { return "" }
        let body = markdown[start.upperBound..<transcript.lowerBound]
        if let screenshots = body.range(of: "\n\n## Screenshots\n\n", options: .backwards) {
            let links = body[screenshots.upperBound...].split(whereSeparator: \.isNewline)
            if hasScreenshots ?? (!links.isEmpty && links.allSatisfy {
                $0.hasPrefix("![Screenshot](screenshots/shot_") && $0.hasSuffix(".png)")
            }) {
                return String(body[..<screenshots.lowerBound])
            }
        }
        return String(body)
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
        guard let existing = try readManifest(directory, id: id, privacyMode: privacyMode),
              CaptureStateMachine.recoveryState(for: existing.status) == .finalizing,
              let lock = try MeetingLock.acquire(in: directory),
              let manifest = try readManifest(directory, id: id, privacyMode: privacyMode) else { return nil }
        guard CaptureStateMachine.recoveryState(for: manifest.status) == .finalizing else { return nil }
        var meeting = Meeting(directory: directory, lock: lock, manifest: manifest)
        meeting.journal = try readJournal(meeting.journalURL)
        try resumeTitleUpdate(in: &meeting)
        meeting.manifest.revision = max(meeting.manifest.revision, meeting.journal.revision)
        if meeting.journal.seq == 0 {
            try append(.start(.init(meetingID: id, title: manifest.title, captureMode: manifest.captureMode,
                                    sttEngine: manifest.sttEngine)), at: manifest.startedAt, to: &meeting)
        }
        meeting.manifest.status = .finalizing
        try writeManifest(meeting)
        let status = meeting.journal.end?.status ?? (meeting.journal.turns.isEmpty ? .failed : .final)
        return try withExtendedLifetime(lock) {
            try finish(meeting, notes: savedNotes(meeting), status: status, at: date)
        }
    }

    private func readManifest(_ directory: URL, id: MeetingID, privacyMode: Bool) throws -> MeetingManifest? {
        guard let bytes = try DurableFile.readIfPresent(directory.appendingPathComponent("manifest.json")) else {
            return nil
        }
        let manifest = try Self.decoder().decode(MeetingManifest.self, from: bytes)
        guard manifest.meetingID == id, manifest.privacyMode == privacyMode, manifest.schemaVersion == 1 else {
            throw MeetingStoreError.invalidJournal
        }
        return manifest
    }

    private func finish(_ initial: Meeting, notes: String?, status: MeetingStatus,
                        at date: Date) throws -> MeetingManifest {
        var meeting = initial
        if meeting.journal.end == nil { try promoteLiveDrafts(in: &meeting, at: date) }
        let end = meeting.journal.end ?? .init(endedAt: max(date, meeting.manifest.startedAt),
                                              totalTurns: meeting.journal.turns.count, status: status)
        guard var stateMachine = CaptureStateMachine(recovering: meeting.manifest.status),
              stateMachine.handle(.finished(end.status), at: date) else {
            throw MeetingStoreError.invalidCompletionStatus
        }
        if meeting.journal.turns.contains(where: { $0.speakerCluster != nil }) {
            updateParticipants(&meeting)
        }
        if let notes {
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, try savedNotes(meeting) != notes { meeting.manifest.revision += 1 }
            // Persist note revision before publishing the complete Markdown file.
            try writeManifest(meeting)
            try writeMarkdown(meeting, notes: trimmed)
        } else if try !DurableFile.existsWithoutFollowingSymlink(meeting.markdownURL) {
            try writeMarkdown(meeting, notes: savedNotes(meeting))
        }
        if meeting.journal.end == nil {
            try append(.end(end), at: end.endedAt, to: &meeting)
        }
        meeting.manifest.endedAt = end.endedAt
        meeting.manifest.status = end.status
        try writeManifest(meeting)
        if let draft = try? draftURL(meeting.manifest.meetingID) {
            try? FileManager.default.removeItem(at: draft)
        }
        emitLifecycleEvent(.finalized, for: meeting.manifest, at: end.endedAt)
        return meeting.manifest
    }

    private func emitLifecycleEvent(_ kind: MeetingLifecycleEvent.Kind, for manifest: MeetingManifest,
                                    at date: Date = Date()) {
        guard !manifest.privacyMode, manifest.status == .final else { return }
        onLifecycleEvent?(MeetingLifecycleEvent(
            kind: kind,
            meetingID: manifest.meetingID,
            status: manifest.status,
            revision: manifest.revision,
            titleSource: manifest.titleSource,
            timestamp: date
        ))
    }

    func isRecording(_ id: MeetingID) -> Bool {
        active[id]?.manifest.status == .recording
    }

    private func recording(_ id: MeetingID) throws -> Meeting {
        guard var meeting = active[id], meeting.manifest.status == .recording else {
            throw MeetingStoreError.notRecording
        }
        _ = try paths.validatedDirectory(meeting.directory)
        if try DurableFile.existsWithoutFollowingSymlink(meeting.pendingTitleURL) {
            try resumeTitleUpdate(in: &meeting)
            active[id] = meeting
        }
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
        let decoder = Self.decoder()
        var journal = Journal()
        var consumed = 0
        for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
            let event = try decoder.decode(LiveEvent.self, from: Data(line))
            guard event.seq == journal.seq + 1 else { throw MeetingStoreError.invalidJournal }
            if journal.end != nil {
                switch event.payload {
                case .turn(let correction) where correction.speakerCluster != nil
                    && journal.turnIndices[correction.turnID] != nil:
                    break
                case .replaceTurns(let replacement) where replacement.transcription == nil
                    && !replacement.removedTurnIDs.isEmpty && !replacement.turns.isEmpty
                    && replacement.turns.allSatisfy({ $0.speakerCluster != nil }):
                    break
                case .resume: break
                default: throw MeetingStoreError.invalidJournal
                }
            }
            switch event.payload {
            case .start where event.seq == 1: break
            case .start: throw MeetingStoreError.invalidJournal
            case .resume where journal.end == nil: throw MeetingStoreError.invalidJournal
            default: guard event.seq > 1 else { throw MeetingStoreError.invalidJournal }
            }
            if case .replaceTurns(let replacement) = event.payload {
                let removed = Set(replacement.removedTurnIDs)
                let inserted = Set(replacement.turns.map(\.turnID))
                guard removed.count == replacement.removedTurnIDs.count,
                      inserted.count == replacement.turns.count,
                      removed.allSatisfy({ journal.turnIndices[$0] != nil }),
                      inserted.subtracting(removed).allSatisfy({ journal.turnIndices[$0] == nil }) else {
                    throw MeetingStoreError.invalidJournal
                }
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
        try DurableFile.replace(meeting.markdownURL, with: markdownData(meeting, notes: notes))
    }

    private func markdownData(_ meeting: Meeting, notes: String) throws -> Data {
        let manifest = meeting.manifest
        let started = ISO8601DateFormatter().string(from: manifest.startedAt)
        let participants = try manifest.participants.map(Self.yamlString).joined(separator: ", ")
        var lines = [
            "---",
            "source: listen",
            "document_id: '\(manifest.meetingID)'",
            "title: \(try Self.yamlString(manifest.title))",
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
        let paragraphs = TranscriptParagraph.coalescing(meeting.journal.turns.filter(\.isFinal))
        lines += paragraphs.map { paragraph in
            let speaker = Self.singleLine(paragraph.speaker).replacingOccurrences(of: ":", with: "꞉")
            return "\(speaker): \(Self.singleLine(paragraph.text))"
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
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
