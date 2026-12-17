import Foundation
import Testing
@testable import ListenCore

@Suite
struct ScreenShareCaptureTests {
    private enum CaptureError: Error { case duplicateEncoded }

    private actor Detector: ScreenShareDetector {
        private var share: ActiveScreenShare?

        init(share: ActiveScreenShare?) { self.share = share }

        func detectActiveShare() -> ActiveScreenShare? { share }
        func endShare() { share = nil }
    }

    private actor ShareChanges {
        private(set) var values: [Bool] = []

        func record(_ active: Bool) { values.append(active) }
    }

    private actor Capturer: ScreenFrameCapturer {
        let hashes: [UInt64]
        private(set) var shares: [ActiveScreenShare] = []
        let png: Data

        init(hashes: [UInt64]) throws {
            self.hashes = hashes
            png = try #require(Data(base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aWZsAAAAASUVORK5CYII="))
        }

        func captureFrame(for share: ActiveScreenShare) async throws -> ScreenshotFrame {
            let frame = try await captureUnencodedFrame(for: share)
            return ScreenshotFrame(png: try frame.encodePNG(), differenceHash: frame.differenceHash,
                                   appBundle: frame.appBundle)
        }

        func captureUnencodedFrame(for share: ActiveScreenShare) async throws -> UnencodedScreenFrame {
            let hash = try #require(hashes.indices.contains(shares.count) ? hashes[shares.count] : nil)
            shares.append(share)
            return UnencodedScreenFrame(differenceHash: hash, appBundle: share.appBundle) { [png] in
                if hash == 0b1111 { throw CaptureError.duplicateEncoded }
                return png
            }
        }
    }

    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    @Test
    func noShareDoesNotCallCapturerOrCreateScreenshotDirectory() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .onlineSolo,
                                                   sttEngine: "local", at: epoch)
        let capturer = try Capturer(hashes: [])
        let monitor = ScreenShareMonitor(meetingID: meeting.meetingID, store: store,
                                         detector: Detector(share: nil), capturer: capturer)

        let saved = try await monitor.sample(at: epoch)
        #expect(!saved)
        #expect(await capturer.shares.isEmpty)
        await monitor.stop()
        let directory = paths.meetingDirectory(id: meeting.meetingID, privacyMode: false)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("screenshots").path))
        try await store.finalizeMeeting(meeting.meetingID)
        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(!markdown.contains("## Screenshots"))
    }

    @Test
    func recordsOnlyDistinctFramesAndRendersThemAtFinalization() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = MeetingStore(paths: paths)
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .onlineSolo,
                                                   sttEngine: "local", privacyMode: true, at: epoch)
        let id = meeting.meetingID
        let share = ActiveScreenShare(appBundle: "us.zoom.xos", windowID: 42, title: "Zoom Sharing")
        let capturer = try Capturer(hashes: [0, 0b1111, 0b11111])
        let detector = Detector(share: share)
        let changes = ShareChanges()
        let monitor = ScreenShareMonitor(meetingID: id, store: store, detector: detector, capturer: capturer)

        let first = try await monitor.sample(at: epoch) { active in
            await changes.record(active)
        }
        let early = try await monitor.sample(at: epoch.addingTimeInterval(4))
        let near = try await monitor.sample(at: epoch.addingTimeInterval(5))
        let secondEarly = try await monitor.sample(at: epoch.addingTimeInterval(9))
        let distinct = try await monitor.sample(at: epoch.addingTimeInterval(10))
        #expect(first)
        #expect(!early)
        #expect(!near)
        #expect(!secondEarly)
        #expect(distinct)
        #expect(await capturer.shares == [share, share, share])
        await detector.endShare()
        let shareEnded = try await monitor.sample(at: epoch.addingTimeInterval(15)) { active in
            await changes.record(active)
        }
        #expect(!shareEnded)
        #expect(await changes.values == [true, false])
        await monitor.stop()
        let afterStop = try await monitor.sample(at: epoch.addingTimeInterval(20))
        #expect(!afterStop)

        let completion = try await store.finalizeMeeting(id)
        #expect(completion.revision == 1)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
        let directory = paths.meetingDirectory(id: id, privacyMode: true)
        let screenshotFolder = directory.appendingPathComponent("screenshots")
        let names = ["shot_0001.png", "shot_0002.png"]
        #expect(try FileManager.default.contentsOfDirectory(atPath: screenshotFolder.path).sorted() == names)
        for name in names {
            #expect(try Data(contentsOf: screenshotFolder.appendingPathComponent(name)) == capturer.png)
        }
        let journal = try Data(contentsOf: directory.appendingPathComponent("live.jsonl"))
        let events = try journal.split(separator: 10).map { try MeetingStore.decoder().decode(LiveEvent.self, from: Data($0)) }
        let screenshots = events.compactMap { event -> LiveEvent.Screenshot? in
            guard case .screenshot(let shot) = event.payload else { return nil }
            return shot
        }
        #expect(screenshots.map(\.path) == names.map { "screenshots/\($0)" })
        #expect(screenshots.map(\.dhash) == ["0000000000000000", "000000000000001f"])
        #expect(screenshots.map(\.capturedAt) == [epoch, epoch.addingTimeInterval(10)])
        #expect(screenshots.map(\.appBundle) == [share.appBundle, share.appBundle])

        let markdown = try String(contentsOf: directory.appendingPathComponent("meeting.md"), encoding: .utf8)
        #expect(markdown.contains("## Screenshots\n\n![Screenshot](screenshots/shot_0001.png)"))
        #expect(markdown.contains("![Screenshot](screenshots/shot_0002.png)\n\n## Transcript"))
        let details = try #require(try await store.details(for: id, privacyMode: true))
        #expect(details.screenshotURLs.map(\.lastPathComponent) == names)
    }

    @Test
    func manualOverrideOnlyEnablesCaptureWhileItIsSet() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let store = MeetingStore(paths: try fixture.make())
        let meeting = try await store.startMeeting(title: "Meeting", captureMode: .onlineSolo,
                                                   sttEngine: "local", at: epoch)
        let capturer = try Capturer(hashes: [0])
        let monitor = ScreenShareMonitor(meetingID: meeting.meetingID, store: store,
                                         detector: Detector(share: nil), capturer: capturer, interval: 2)
        await monitor.setManualShareOverride(true)
        let saved = try await monitor.sample(at: epoch)
        #expect(saved)
        await monitor.setManualShareOverride(false)
        let disabled = try await monitor.sample(at: epoch.addingTimeInterval(2))
        #expect(!disabled)
        #expect(await capturer.shares == [ActiveScreenShare(appBundle: "manual")])
    }

    @Test
    func perceptualHashUsesAllEightRows() {
        let descending = Array(repeating: Array((UInt8(0)...8).reversed()), count: 8).flatMap { $0 }
        let ascending = Array(repeating: Array(UInt8(0)...8), count: 8).flatMap { $0 }
        #expect(ScreenshotFrame.differenceHash(luminance: descending) == UInt64.max)
        #expect(ScreenshotFrame.differenceHash(luminance: ascending) == 0)
    }

    @Test
    func classifiesShareStatusAndPresentationTitles() {
        let positive = [
            ("us.zoom.xos", "Zoom Meeting — You are screen sharing"),
            ("com.google.Chrome", "Presenting — meet.google.com"),
            ("com.apple.Safari", "Meet - weekly sync - Presenting"),
            ("company.thebrowser.Browser", "You are presenting"),
            ("com.brave.Browser", "Meet - screen share"),
            ("org.mozilla.firefox", "Meet - sharing your screen"),
            ("com.microsoft.teams2", "Microsoft Teams — Sharing your screen"),
            ("com.microsoft.teams", "Screen share - Microsoft Teams"),
            ("com.tinyspeck.slackmacgap", "Sharing your screen"),
            ("ru.yandex.desktop.telemost", "Yandex Telemost — Screen Share"),
            ("com.apple.iWork.Keynote", "Presenter Display"),
            ("com.microsoft.Powerpoint", "PowerPoint Slide Show - [Deck]"),
        ]
        let negative = [
            ("us.zoom.xos", "Zoom Meeting"),
            ("com.google.Chrome", "How to get started with screen sharing"),
            ("com.google.Chrome", "Weekly sync — meet.google.com"),
            ("com.microsoft.teams2", "Microsoft Teams — Chat"),
            ("com.tinyspeck.slackmacgap", "General"),
            ("ru.yandex.desktop.telemost", "Yandex Telemost"),
            ("com.apple.iWork.Keynote", "Quarterly slide show.key"),
            ("com.microsoft.Powerpoint", "Deck.pptx - PowerPoint"),
            ("org.listen.app", "Presenting"),
        ]
        for (bundle, title) in positive {
            #expect(WindowListScreenShareDetector.isSharingWindow(appBundle: bundle, title: title), "\(title)")
        }
        for (bundle, title) in negative {
            #expect(!WindowListScreenShareDetector.isSharingWindow(appBundle: bundle, title: title), "\(title)")
        }
    }
}
