import Foundation
import Testing
@testable import ListenCore

@Suite
struct MeetingTitleTests {
    @Test(arguments: [false, true])
    func renamePreservesMarkdownAndLoadsLegacyManifests(privacyMode: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Original", captureMode: .offlineRoom,
                                                   sttEngine: "fixture", privacyMode: privacyMode)
        let id = started.meetingID
        let turn = speech("Review the release schedule.")
        try await store.appendTurn(turn, to: id)
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        _ = try await store.appendScreenshot(to: id, screenShareActive: true) {
            ScreenshotFrame(png: png, differenceHash: 0, appBundle: "fixture")
        }
        let finalized = try await store.finalizeMeeting(id, notes: "## Decisions\n\nKeep this note.")
        let directory = paths.meetingDirectory(id: id, privacyMode: privacyMode)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let markdownURL = directory.appendingPathComponent("meeting.md")
        let originalManifest = try Data(contentsOf: manifestURL)
        #expect(!String(decoding: originalManifest, as: UTF8.self).contains("title_source"))
        #expect(try MeetingStore.decoder().decode(MeetingManifest.self, from: originalManifest).titleSource == nil)
        // Older Markdown exports have no title in the frontmatter.
        let legacyMarkdown = try String(contentsOf: markdownURL, encoding: .utf8)
            .replacingOccurrences(of: "title: 'Original'\n", with: "")
        try Data(legacyMarkdown.utf8).write(to: markdownURL, options: .atomic)
        let oldManifest = try FileHandle(forReadingFrom: manifestURL)
        let oldMarkdown = try FileHandle(forReadingFrom: markdownURL)
        defer {
            try? oldManifest.close()
            try? oldMarkdown.close()
        }

        let renamed = try await store.renameMeeting(id: id, privacyMode: privacyMode,
                                                    title: " \u{0007}Owner's\t\n  review \u{0000} ")
        #expect(renamed.title == "Owner's review")
        #expect(renamed.titleSource == .manual)
        #expect(renamed.revision == finalized.revision + 1)
        #expect(try oldManifest.readToEnd() == originalManifest)
        #expect(try oldMarkdown.readToEnd() == Data(legacyMarkdown.utf8))
        let published = try String(contentsOf: markdownURL, encoding: .utf8)
        #expect(published.contains("\ntitle: 'Owner''s review'\n"))
        #expect(published.replacingOccurrences(of: "title: 'Owner''s review'\n", with: "") == legacyMarkdown)

        await #expect(throws: MeetingStoreError.invalidTitle) {
            try await store.renameMeeting(id: id, privacyMode: privacyMode, title: " \n\t\u{0007}")
        }
        let long = String(repeating: "あ", count: 140)
        let clamped = try await store.renameMeeting(id: id, privacyMode: privacyMode, title: long)
        #expect(clamped.title == String(long.prefix(120)))
        #expect(clamped.revision == renamed.revision + 1)
        let persisted = try MeetingStore.decoder().decode(MeetingManifest.self, from: Data(contentsOf: manifestURL))
        #expect(persisted.title == clamped.title)
        #expect(persisted.revision == clamped.revision)
        let saved = try #require(try await MeetingStore(paths: paths).details(for: id, privacyMode: privacyMode))
        #expect(saved.notes == "## Decisions\n\nKeep this note.")
        #expect(saved.turns == [turn])
        #expect(try saved.screenshotURLs.map { try Data(contentsOf: $0) } == [png])
        #expect(!FileManager.default.fileExists(atPath: paths.meetingDirectory(id: id, privacyMode: !privacyMode).path))
    }

    @Test
    func interruptedRenameRecoversOnceAndBlocksAutomaticOverwrite() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Meeting · 13:21", captureMode: .offlineRoom,
                                                   sttEngine: "fixture", titleSource: .placeholder)
        let id = started.meetingID
        let finalized = try await store.finalizeMeeting(id, notes: "Keep this note.")
        let directory = paths.meetingDirectory(id: id, privacyMode: false)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let pendingURL = directory.appendingPathComponent(".pending-title.json")
        let oldManifest = try Data(contentsOf: manifestURL)
        let userTitle = try await store.renameMeeting(id: id, privacyMode: false, title: "My release notes")
        // Simulate interruption after the Markdown replacement and before the manifest replacement.
        try Data("""
        {"title":"My release notes","source":"manual","revision":\(userTitle.revision)}
        """.utf8).write(to: pendingURL, options: .atomic)
        try oldManifest.write(to: manifestURL, options: .atomic)

        let reopened = MeetingStore(paths: paths)
        let recovered = try #require(try await reopened.listMeetings().first)
        #expect(recovered.title == userTitle.title)
        #expect(recovered.revision == finalized.revision + 1)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
        let late = try await reopened.applyAutomaticTitle("Suggested release plan", to: id, privacyMode: false)
        #expect(late.title == userTitle.title)
        #expect(late.revision == recovered.revision)
        #expect(try await reopened.details(for: id, privacyMode: false)?.notes == "Keep this note.")
    }

    @Test(arguments: [false, true])
    func activeRenamePersistsAndAutomaticTitleIsOnlyAppliedOnce(manuallyRenamed: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Meeting · 13:21", captureMode: .offlineRoom,
                                                   sttEngine: "fixture", privacyMode: true, titleSource: .placeholder)
        let id = started.meetingID
        _ = try await store.saveNotes("Draft", for: id, privacyMode: true)
        if manuallyRenamed {
            _ = try await store.renameMeeting(id: id, privacyMode: true, title: "User title")
            let markdown = paths.meetingDirectory(id: id, privacyMode: true).appendingPathComponent("meeting.md")
            #expect(try String(contentsOf: markdown, encoding: .utf8).contains("title: 'User title'"))
        }
        try await store.appendTurn(speech("Review the release schedule."), to: id)
        let finalized = try await store.finalizeMeeting(id)
        let titled = try await store.applyAutomaticTitle("Review the release schedule", to: id, privacyMode: true)
        let second = try await store.applyAutomaticTitle("Another automatic title", to: id, privacyMode: true)
        #expect(titled.title == (manuallyRenamed ? "User title" : "Review the release schedule"))
        #expect(titled.titleSource == (manuallyRenamed ? .manual : .automatic))
        #expect(titled.revision == finalized.revision + (manuallyRenamed ? 0 : 1))
        #expect(second.title == titled.title && second.revision == titled.revision)
        #expect(try await store.details(for: id, privacyMode: true)?.notes == "Draft")
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    @Test
    func unchangedRenameKeepsPlaceholderEligibleForAutomaticTitle() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let started = try await store.startMeeting(title: "Meeting · Dec 22", captureMode: .onlineSolo,
                                                   sttEngine: "fixture", privacyMode: true, titleSource: .placeholder)
        let id = started.meetingID
        try await store.finalizeMeeting(id, notes: "Notes")

        let untouched = try await store.renameMeeting(id: id, privacyMode: true, title: "  Meeting · Dec 22  ")
        #expect(untouched.titleSource == .placeholder)
        #expect(untouched.title == "Meeting · Dec 22")

        let autoTitled = try await store.applyAutomaticTitle("Quarterly Delivery Plan", to: id, privacyMode: true)
        #expect(autoTitled.title == "Quarterly Delivery Plan")
        #expect(autoTitled.titleSource == .automatic)
    }

    @Test
    func localTitleIgnoresFillerAndInterimSpeech() {
        let final = speech("Uh, um, so, okay... Well, review the release schedule. Confirm ownership next.", start: 3)
        #expect(MeetingTitleGenerator.localTitle(from: [final, speech("Interim transcript", final: false)])
                == "review the release schedule")
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Так, ну… Ага, смотри, да, обсудим сроки запуска!")])
                == "обсудим сроки запуска")
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Um. Ну... ага! 123 #")]) == nil)
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Budget um")]) == nil)
        #expect(MeetingTitleGenerator.localTitle(from: [speech("бюджет эм")]) == nil)
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Budget 123")]) == nil)
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Budget review, um")]) == "Budget review")
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Budget review 2026, um")]) == "Budget review 2026")
        #expect(MeetingTitleGenerator.localTitle(from: [speech("такая")]) == nil)
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Hello")]) == nil)
        #expect(MeetingTitleGenerator.localTitle(from: [speech("Вот, короче, бюджет на квартал.")])
                == "бюджет на квартал")
        let long = MeetingTitleGenerator.localTitle(from: [speech(String(repeating: "Planning ", count: 14))])
        #expect(long == "Planning Planning Planning Planning Planning Planning")
        #expect((long?.count ?? 0) <= 56)
    }

    @Test
    func cleanCloudTitlePreservesInternalAndTrailingQuotesWhileStrippingOuterWrappers() throws {
        #expect(try MeetingTitleGenerator.cleanCloudTitle("Identity «Alpha» and Proposal «Beta»")
                == "Identity «Alpha» and Proposal «Beta»")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("«Alpha» and «Beta» Review")
                == "«Alpha» and «Beta» Review")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("«Alpha» vs «Beta»")
                == "«Alpha» vs «Beta»")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("«Quarterly Product Planning Review»")
                == "Quarterly Product Planning Review")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("\"«Alpha» vs «Beta»\"")
                == "«Alpha» vs «Beta»")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("### **Quarterly Planning Review**")
                == "Quarterly Planning Review")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("**Alpha** versus **Beta**")
                == "**Alpha** versus **Beta**")
        #expect(try MeetingTitleGenerator.cleanCloudTitle("`API` and `SDK` Roadmap")
                == "`API` and `SDK` Roadmap")
    }

    private func speech(_ text: String, start: Double = 0, final: Bool = true) -> TranscriptTurn {
        TranscriptTurn(isFinal: final, startSec: start, endSec: start + 3, track: .mic,
                       speaker: "Speaker", speakerSource: .trackDefault, text: text)
    }
}
