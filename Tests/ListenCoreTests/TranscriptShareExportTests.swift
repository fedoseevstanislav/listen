import Darwin
import Foundation
import Testing
@testable import ListenCore

@Suite struct TranscriptShareExportTests {
    private static let utc = TimeZone(secondsFromGMT: 0)!

    private func makeParagraph(speaker: String, text: String, startSec: Double, endSec: Double? = nil) -> TranscriptParagraph {
        let turn = TranscriptTurn(
            startSec: startSec,
            endSec: endSec ?? (startSec + 2),
            track: speaker == "Me" ? .mic : .system,
            speaker: speaker,
            speakerSource: .trackDefault,
            text: text
        )
        return TranscriptParagraph.coalescing([turn])[0]
    }

    @Test func formatsHeaderDurationParticipantsAndTimestamps() {
        let start = Date(timeIntervalSince1970: 1_766_930_400) // 2025-12-28 14:00:00 UTC
        let end = start.addingTimeInterval(4_320) // 1h 12m
        let paragraphs = [
            makeParagraph(speaker: "Me", text: "Hello everyone.", startSec: 5),
            makeParagraph(speaker: "Alice", text: "Wrapping up after an hour.", startSec: 3_725),
        ]

        let output = TranscriptShareExport.formatTranscript(
            title: "  Weekly Product Sync  ",
            startedAt: start,
            endedAt: end,
            participants: ["Me", "Alice", "alice", "  "],
            paragraphs: paragraphs,
            timeZone: Self.utc
        )

        #expect(output == """
        Weekly Product Sync
        2025-12-28 14:00 · 1h 12m · Me, Alice

        Me (00:05): Hello everyone.

        Alice (1:02:05): Wrapping up after an hour.

        """)
    }

    @Test func returnsEmptyStringWhenNoParagraphsPresent() {
        let output = TranscriptShareExport.formatTranscript(
            title: "Empty",
            startedAt: Date(timeIntervalSince1970: 0),
            endedAt: nil,
            participants: ["Me"],
            paragraphs: [],
            timeZone: Self.utc
        )
        #expect(output.isEmpty)
    }

    @Test func sanitizesFilenameForPathTraversalUnicodeAndLength() {
        let date = Date(timeIntervalSince1970: 1_766_930_400) // 2025-12-28 UTC

        let unsafe = TranscriptShareExport.filename(
            title: ".../../../Q4: Roadmap *?\"<>|\nSync",
            startedAt: date,
            timeZone: Self.utc
        )
        #expect(!unsafe.contains("/"))
        #expect(!unsafe.contains("\\"))
        #expect(!unsafe.contains(":"))
        #expect(!unsafe.contains("\n"))
        #expect(unsafe == "2025-12-28 Q4 Roadmap Sync.txt")

        let fallback = TranscriptShareExport.filename(title: "  ... / :  ", startedAt: date, timeZone: Self.utc)
        #expect(fallback == "2025-12-28 Transcript.txt")

        let longCyrillic = String(repeating: "Переговоры ", count: 25)
        let bounded = TranscriptShareExport.filename(title: longCyrillic, startedAt: date, timeZone: Self.utc)
        #expect(bounded.hasPrefix("2025-12-28 "))
        #expect(bounded.hasSuffix(".txt"))
        #expect(bounded.utf8.count <= 150)
    }

    @Test func writesEphemeralFileWithRestrictivePermissionsAndPrunesOldEntries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("listen-share-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_766_930_400)
        let paragraph = makeParagraph(speaker: "Me", text: "Test line.", startSec: 12)

        // Write 7 exports of the same meeting — none should collide and only maxRetainedFiles (5) should survive.
        var lastURL: URL?
        for _ in 0..<7 {
            lastURL = try TranscriptShareExport.writeTemporaryFile(
                title: "Repeat Meeting",
                startedAt: now,
                endedAt: now.addingTimeInterval(600),
                participants: ["Me"],
                paragraphs: [paragraph],
                baseDirectory: root,
                now: now,
                timeZone: Self.utc
            )
        }

        let fileURL = try #require(lastURL)
        #expect(fileURL.lastPathComponent == "2025-12-28 Repeat Meeting.txt")
        let written = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(written.contains("Me (00:12): Test line."))

        var fileStat = stat()
        #expect(lstat(fileURL.path, &fileStat) == 0)
        #expect(fileStat.st_mode & 0o777 == 0o600)

        let shareRoot = root.appendingPathComponent(TranscriptShareExport.temporaryFolderName, isDirectory: true)
        var dirStat = stat()
        #expect(lstat(shareRoot.path, &dirStat) == 0)
        #expect(dirStat.st_mode & 0o777 == 0o700)

        let retained = try FileManager.default.contentsOfDirectory(atPath: shareRoot.path)
        #expect(retained.count == TranscriptShareExport.maxRetainedFiles)

        // Pruning after TTL removes all expired entries.
        TranscriptShareExport.pruneTemporaryFiles(
            baseDirectory: root,
            now: Date().addingTimeInterval(TranscriptShareExport.maxFileAgeSec + 60)
        )
        let afterTTL = try FileManager.default.contentsOfDirectory(atPath: shareRoot.path)
        #expect(afterTTL.isEmpty)
    }

    @Test func refusesSymlinkedShareDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("listen-share-symlink-\(UUID().uuidString)", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let symlinkRoot = root.appendingPathComponent(TranscriptShareExport.temporaryFolderName, isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: target)

        let paragraph = makeParagraph(speaker: "Me", text: "Private line.", startSec: 0)
        #expect(throws: POSIXError.self) {
            _ = try TranscriptShareExport.writeTemporaryFile(
                title: "Secret",
                startedAt: Date(),
                endedAt: nil,
                participants: ["Me"],
                paragraphs: [paragraph],
                baseDirectory: root
            )
        }
    }

    @Test func scheduledRemovalDeletesSingleExportAutomaticallyWithoutTouchingOthers() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("listen-share-ttl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paragraph = makeParagraph(speaker: "Me", text: "Auto-clean line.", startSec: 0)
        let firstURL = try TranscriptShareExport.writeTemporaryFile(
            title: "First Share",
            startedAt: Date(),
            endedAt: nil,
            participants: ["Me"],
            paragraphs: [paragraph],
            baseDirectory: root
        )
        let secondURL = try TranscriptShareExport.writeTemporaryFile(
            title: "Second Share",
            startedAt: Date(),
            endedAt: nil,
            participants: ["Me"],
            paragraphs: [paragraph],
            baseDirectory: root
        )

        let cleanup = TranscriptShareExport.scheduleTemporaryRemoval(for: firstURL, after: .milliseconds(40))
        await cleanup.value

        #expect(!FileManager.default.fileExists(atPath: firstURL.deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))

        // Arbitrary paths outside ListenShare are never deleted.
        let unrelated = root.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        TranscriptShareExport.removeTemporaryEntry(for: unrelated)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func relaunchPruneSchedulesRemainingTTLForUnexpiredExports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("listen-share-relaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paragraph = makeParagraph(speaker: "Me", text: "Survives relaunch briefly.", startSec: 0)
        let fileURL = try TranscriptShareExport.writeTemporaryFile(
            title: "Relaunch Share",
            startedAt: Date(),
            endedAt: nil,
            participants: ["Me"],
            paragraphs: [paragraph],
            baseDirectory: root
        )

        let scheduled = TranscriptShareExport.pruneAndScheduleRemaining(
            baseDirectory: root,
            now: Date(),
            maxAge: 0.08
        )
        #expect(scheduled.count == 1)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        for task in scheduled {
            await task.value
        }
        #expect(!FileManager.default.fileExists(atPath: fileURL.deletingLastPathComponent().path))
    }
}
