import Darwin
import Foundation

public enum TranscriptShareExport: Sendable {
    /// Supported official macOS Telegram clients (Telegram Desktop and Mac App Store Telegram).
    public static let telegramBundleIdentifiers = [
        "com.tdesktop.Telegram",
        "ru.keepcoder.Telegram",
    ]

    public static let temporaryFolderName = "ListenShare"
    public static let maxRetainedFiles = 5
    public static let maxFileAgeSec: TimeInterval = 600
    private static let maxTitleUTF8Bytes = 120

    public static func formatTranscript(
        title: String,
        startedAt: Date,
        endedAt: Date?,
        participants: [String],
        paragraphs: [TranscriptParagraph],
        timeZone: TimeZone = .current
    ) -> String {
        let bodyBlocks = paragraphs.compactMap { paragraph -> String? in
            let text = paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let speaker = paragraph.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = speaker.isEmpty ? "Unknown" : speaker
            return "\(label) (\(formatTimestamp(paragraph.startSec))): \(text)"
        }
        guard !bodyBlocks.isEmpty else { return "" }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let headerTitle = cleanTitle.isEmpty ? "Untitled Meeting" : cleanTitle

        var metaParts = [formatDateTime(startedAt, timeZone: timeZone)]
        if let endedAt, endedAt >= startedAt {
            let duration = formatDuration(endedAt.timeIntervalSince(startedAt))
            if !duration.isEmpty { metaParts.append(duration) }
        }
        let cleanParticipants = deduplicatedParticipants(participants)
        if !cleanParticipants.isEmpty {
            metaParts.append(cleanParticipants.joined(separator: ", "))
        }

        return "\(headerTitle)\n\(metaParts.joined(separator: " · "))\n\n\(bodyBlocks.joined(separator: "\n\n"))\n"
    }

    public static func filename(title: String, startedAt: Date, timeZone: TimeZone = .current) -> String {
        let datePrefix = formatDatePrefix(startedAt, timeZone: timeZone)
        let safeTitle = sanitizeFilenameComponent(title)
        return "\(datePrefix) \(safeTitle).txt"
    }

    public static func writeTemporaryFile(
        title: String,
        startedAt: Date,
        endedAt: Date?,
        participants: [String],
        paragraphs: [TranscriptParagraph],
        baseDirectory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> URL {
        let content = formatTranscript(
            title: title,
            startedAt: startedAt,
            endedAt: endedAt,
            participants: participants,
            paragraphs: paragraphs,
            timeZone: timeZone
        )
        guard !content.isEmpty else { throw POSIXError(.EINVAL) }

        let shareRoot = try ensureShareRoot(in: baseDirectory)
        let bundleName = UUID().uuidString.lowercased()
        let bundleDir = shareRoot.appendingPathComponent(bundleName, isDirectory: true)
        guard mkdir(bundleDir.path, 0o700) == 0 else { throw DurableFile.error() }

        let fileURL = bundleDir.appendingPathComponent(
            filename(title: title, startedAt: startedAt, timeZone: timeZone),
            isDirectory: false
        )
        do {
            try DurableFile.writeEphemeral(fileURL, bytes: Data(content.utf8))
        } catch {
            try? DurableFile.removeDirectory(at: bundleDir)
            throw error
        }

        _ = pruneTemporaryFiles(in: shareRoot, keeping: bundleName, now: now, maxAge: maxFileAgeSec)
        return fileURL
    }

    public static func pruneTemporaryFiles(
        baseDirectory: URL = FileManager.default.temporaryDirectory,
        keeping protectedName: String? = nil,
        now: Date = Date(),
        maxAge: TimeInterval = maxFileAgeSec
    ) {
        let shareRoot = canonicalBaseDirectory(baseDirectory)
            .appendingPathComponent(temporaryFolderName, isDirectory: true)
        _ = pruneTemporaryFiles(in: shareRoot, keeping: protectedName, now: now, maxAge: maxAge)
    }

    @discardableResult
    public static func pruneAndScheduleRemaining(
        baseDirectory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        maxAge: TimeInterval = maxFileAgeSec
    ) -> [Task<Void, Never>] {
        let shareRoot = canonicalBaseDirectory(baseDirectory)
            .appendingPathComponent(temporaryFolderName, isDirectory: true)
        let surviving = pruneTemporaryFiles(in: shareRoot, keeping: nil, now: now, maxAge: maxAge)
        return surviving.map { item in
            let remaining = min(maxAge, max(0, item.remainingSec))
            let target = item.url
            let isDir = item.isDir
            return Task.detached(priority: .background) {
                if remaining > 0 {
                    do {
                        try await Task.sleep(for: .seconds(remaining))
                    } catch {
                        return
                    }
                }
                if isDir {
                    try? DurableFile.removeDirectory(at: target)
                } else {
                    _ = unlink(target.path)
                }
            }
        }
    }

    public static func removeTemporaryEntry(for fileURL: URL) {
        let bundleDir = fileURL.deletingLastPathComponent()
        let shareRoot = bundleDir.deletingLastPathComponent()
        guard shareRoot.lastPathComponent == temporaryFolderName else { return }
        let canonicalBundle = canonicalBaseDirectory(shareRoot.deletingLastPathComponent())
            .appendingPathComponent(temporaryFolderName, isDirectory: true)
            .appendingPathComponent(bundleDir.lastPathComponent, isDirectory: true)
        try? DurableFile.removeDirectory(at: canonicalBundle)
    }

    @discardableResult
    public static func scheduleTemporaryRemoval(
        for fileURL: URL,
        after delay: Duration = .seconds(maxFileAgeSec)
    ) -> Task<Void, Never> {
        Task.detached(priority: .background) {
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            removeTemporaryEntry(for: fileURL)
        }
    }

    // MARK: - Helpers

    private static func canonicalBaseDirectory(_ url: URL) -> URL {
        if let resolved = url.path.withCString({ realpath($0, nil) }) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        }
        return url
    }

    private static func ensureShareRoot(in baseDirectory: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: baseDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let resolvedBase = canonicalBaseDirectory(baseDirectory)
        let shareRoot = resolvedBase.appendingPathComponent(temporaryFolderName, isDirectory: true)
        var info = stat()
        if lstat(shareRoot.path, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFLNK { throw POSIXError(.ELOOP) }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
            if info.st_mode & 0o777 != 0o700 {
                _ = chmod(shareRoot.path, 0o700)
            }
            return shareRoot
        }
        let err = DurableFile.error()
        guard err.code == .ENOENT else { throw err }
        if mkdir(shareRoot.path, 0o700) != 0 {
            let mkdirErr = DurableFile.error()
            guard mkdirErr.code == .EEXIST else { throw mkdirErr }
            var retryInfo = stat()
            guard lstat(shareRoot.path, &retryInfo) == 0 else { throw DurableFile.error() }
            if retryInfo.st_mode & S_IFMT == S_IFLNK { throw POSIXError(.ELOOP) }
            guard retryInfo.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        }
        return shareRoot
    }

    private static func pruneTemporaryFiles(
        in shareRoot: URL,
        keeping protectedName: String?,
        now: Date,
        maxAge: TimeInterval
    ) -> [(url: URL, remainingSec: TimeInterval, isDir: Bool)] {
        var rootInfo = stat()
        guard lstat(shareRoot.path, &rootInfo) == 0,
              rootInfo.st_mode & S_IFMT == S_IFDIR else { return [] }

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: shareRoot,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return [] }

        var candidates: [(url: URL, name: String, modifiedAt: Date, isDir: Bool)] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name == protectedName { continue }
            var info = stat()
            guard lstat(entry.path, &info) == 0 else { continue }
            let isDir = (info.st_mode & S_IFMT) == S_IFDIR
            let entryURL = shareRoot.appendingPathComponent(name, isDirectory: isDir)
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            candidates.append((entryURL, name, modified, isDir))
        }

        candidates.sort { $0.modifiedAt > $1.modifiedAt }
        let allowedOthers = max(0, maxRetainedFiles - (protectedName == nil ? 0 : 1))
        var kept: [(url: URL, remainingSec: TimeInterval, isDir: Bool)] = []
        for item in candidates {
            let age = now.timeIntervalSince(item.modifiedAt)
            let expired = age > maxAge
            if expired || kept.count >= allowedOthers {
                if item.isDir {
                    try? DurableFile.removeDirectory(at: item.url)
                } else {
                    _ = unlink(item.url.path)
                }
            } else {
                kept.append((item.url, maxAge - max(0, age), item.isDir))
            }
        }
        return kept
    }

    private static func sanitizeFilenameComponent(_ raw: String) -> String {
        let forbidden: Set<Character> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, maxTitleUTF8Bytes))
        var lastWasSpace = true
        for ch in raw {
            let isControl = ch.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            if isControl || ch.isNewline || ch.isWhitespace || forbidden.contains(ch) {
                if !lastWasSpace {
                    cleaned.append(" ")
                    lastWasSpace = true
                }
            } else {
                cleaned.append(ch)
                lastWasSpace = false
            }
        }
        var trimmed = cleaned.trimmingCharacters(in: .whitespaces)
        while let first = trimmed.first, first == "." || first.isWhitespace {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return "Transcript" }

        if trimmed.utf8.count <= maxTitleUTF8Bytes {
            return trimmed
        }
        var truncated = ""
        var byteCount = 0
        for ch in trimmed {
            let chBytes = ch.utf8.count
            if byteCount + chBytes > maxTitleUTF8Bytes { break }
            truncated.append(ch)
            byteCount += chBytes
        }
        let result = truncated.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? "Transcript" : result
    }

    private static func deduplicatedParticipants(_ participants: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in participants {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let key = name.lowercased()
            if seen.insert(key).inserted {
                result.append(name)
            }
        }
        return result
    }

    private static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int((seconds / 60).rounded()))
        guard totalMinutes > 0 else { return "" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    private static func formatDatePrefix(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    private static func formatDateTime(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0
        )
    }
}
