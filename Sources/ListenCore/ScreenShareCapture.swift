import AppKit
import CoreGraphics
import Dispatch
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit

public struct ActiveScreenShare: Equatable, Sendable {
    public let appBundle: String
    public let windowID: CGWindowID?
    public let title: String?

    public init(appBundle: String, windowID: CGWindowID? = nil, title: String? = nil) {
        self.appBundle = appBundle
        self.windowID = windowID
        self.title = title
    }
}

public protocol ScreenShareDetector: Sendable {
    func detectActiveShare() async -> ActiveScreenShare?
}

public struct WindowListScreenShareDetector: ScreenShareDetector {
    private static let queue = DispatchQueue(label: "Listen share detection", qos: .utility)
    private static let browsers: Set<String> = [
        "com.google.chrome", "com.apple.safari", "company.thebrowser.browser",
        "com.brave.browser", "org.mozilla.firefox", "com.microsoft.edgemac",
        "ru.yandex.desktop.yandex-browser", "company.thebrowser.dia",
    ]
    private static let meetingApps: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.tinyspeck.slackmacgap",
        "ru.yandex.desktop.telemost",
    ]

    public init() {}

    private struct Window: Sendable {
        let owner: pid_t
        let id: CGWindowID
        let title: String
    }

    public func detectActiveShare() async -> ActiveScreenShare? {
        let windows: [Window] = await withCheckedContinuation { continuation in
            Self.queue.async {
                let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]] ?? []
                continuation.resume(returning: info.compactMap { entry in
                    guard let owner = entry[kCGWindowOwnerPID as String] as? pid_t,
                          let id = entry[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID,
                          let title = entry[kCGWindowName as String] as? String, !title.isEmpty else { return nil }
                    return Window(owner: owner, id: id, title: title)
                })
            }
        }
        return await MainActor.run {
            var bundleCache: [pid_t: String?] = [:]
            for window in windows {
                let bundle: String?
                if let cached = bundleCache[window.owner] {
                    bundle = cached
                } else {
                    let resolved = NSRunningApplication(processIdentifier: window.owner)?.bundleIdentifier
                    bundleCache[window.owner] = resolved
                    bundle = resolved
                }
                guard let bundle,
                      Self.isSharingWindow(appBundle: bundle, title: window.title) else { continue }
                return ActiveScreenShare(appBundle: bundle, windowID: window.id, title: window.title)
            }
            return nil
        }
    }

    private static let presentationPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:powerpoint\s+)?(?:slide\s?show|presenter (?:view|display))(?:$|\s*[-–—:]\s*|\s*\[)"#
    )
    private static let presentationSuffixRegex = try! NSRegularExpression(
        pattern: #"\s[-–—:]\s(?:slide\s?show|presenter (?:view|display))$"#
    )
    private static let shareCueRegex = try! NSRegularExpression(
        pattern: #"\b(?:presenting|sharing|screen share|shared screen|share screen)\b"#
    )
    private static let meetPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:google meet|meet)(?:$|\s*[-–—:]\s*)"#
    )

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    static func isSharingWindow(appBundle: String, title: String) -> Bool {
        let appBundle = appBundle.lowercased()
        let isPresentationApp = appBundle == "com.apple.iwork.keynote" || appBundle == "com.microsoft.powerpoint"
        guard isPresentationApp || meetingApps.contains(appBundle) || browsers.contains(appBundle) else {
            return false
        }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isPresentationApp {
            // An editor title may contain “slide show” as part of the document name.
            return matches(presentationPrefixRegex, in: title) || matches(presentationSuffixRegex, in: title)
        }

        guard matches(shareCueRegex, in: title) else { return false }
        if meetingApps.contains(appBundle) { return true }

        // A Meet tab or a generic “screen sharing” article alone is not evidence of an active share.
        return title.contains("meet.google.com")
            || matches(meetPrefixRegex, in: title)
            || title.hasPrefix("you are presenting") || title.hasPrefix("you’re presenting")
    }
}

public struct ScreenCaptureKitFrameCapturer: ScreenFrameCapturer {
    public enum CaptureError: Error, Equatable, Sendable {
        case permissionRequired, unavailable, imageEncoding
    }

    public init() {}

    public func captureFrame(for share: ActiveScreenShare) async throws -> ScreenshotFrame {
        let frame = try await captureUnencodedFrame(for: share)
        return ScreenshotFrame(png: try frame.encodePNG(), differenceHash: frame.differenceHash,
                               appBundle: frame.appBundle)
    }

    public func captureUnencodedFrame(for share: ActiveScreenShare) async throws -> UnencodedScreenFrame {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureError.permissionRequired }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let filter: SCContentFilter
        if let id = share.windowID {
            guard let window = content.windows.first(where: {
                $0.windowID == id && $0.owningApplication?.bundleIdentifier == share.appBundle
            }) else { throw CaptureError.unavailable }
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                throw CaptureError.unavailable
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let configuration = SCStreamConfiguration()
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0 else { throw CaptureError.unavailable }
        let scale = min(CGFloat(filter.pointPixelScale), 1_920 / size.width, 1_920 / size.height)
        configuration.width = max(1, Int((size.width * scale).rounded()))
        configuration.height = max(1, Int((size.height * scale).rounded()))
        configuration.scalesToFit = true
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        let hash = try Self.differenceHash(image)
        return UnencodedScreenFrame(differenceHash: hash, appBundle: share.appBundle) {
            try Self.encodePNG(image)
        }
    }

    private static func differenceHash(_ image: CGImage) throws -> UInt64 {
        var luminance = [UInt8](repeating: 0, count: 72)
        try luminance.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 9, height: 8, bitsPerComponent: 8,
                                          bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw CaptureError.imageEncoding
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
        }
        return ScreenshotFrame.differenceHash(luminance: luminance)
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png as CFMutableData, "public.png" as CFString,
                                                                  1, nil) else {
            throw CaptureError.imageEncoding
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.imageEncoding }
        return png as Data
    }
}

public struct UnencodedScreenFrame: Sendable {
    public let differenceHash: UInt64
    public let appBundle: String
    public let encodePNG: @Sendable () throws -> Data

    public init(differenceHash: UInt64, appBundle: String, encodePNG: @escaping @Sendable () throws -> Data) {
        self.differenceHash = differenceHash
        self.appBundle = appBundle
        self.encodePNG = encodePNG
    }
}

public protocol ScreenFrameCapturer: Sendable {
    func captureFrame(for share: ActiveScreenShare) async throws -> ScreenshotFrame
    func captureUnencodedFrame(for share: ActiveScreenShare) async throws -> UnencodedScreenFrame
}

extension ScreenFrameCapturer {
    public func captureUnencodedFrame(for share: ActiveScreenShare) async throws -> UnencodedScreenFrame {
        let frame = try await captureFrame(for: share)
        return UnencodedScreenFrame(differenceHash: frame.differenceHash, appBundle: frame.appBundle) { frame.png }
    }
}

public actor ScreenShareMonitor {
    public static let defaultInterval: TimeInterval = 5
    public static let defaultThreshold = 4

    private let meetingID: MeetingID
    private let store: MeetingStore
    private let detector: any ScreenShareDetector
    private let capturer: any ScreenFrameCapturer
    private let interval: TimeInterval
    private let threshold: Int
    private var manualShareOverride = false
    private var shareDetected = false
    private var stopped = false
    private var sampling = false
    private var lastSampleAt: Date?
    private var worker: Task<Void, Never>?

    public init(meetingID: MeetingID, store: MeetingStore,
                detector: any ScreenShareDetector = WindowListScreenShareDetector(),
                capturer: any ScreenFrameCapturer = ScreenCaptureKitFrameCapturer(),
                interval: TimeInterval = ScreenShareMonitor.defaultInterval,
                threshold: Int = ScreenShareMonitor.defaultThreshold) {
        self.meetingID = meetingID
        self.store = store
        self.detector = detector
        self.capturer = capturer
        self.interval = interval.isFinite && interval > 0 ? interval : ScreenShareMonitor.defaultInterval
        self.threshold = min(64, max(0, threshold))
    }

    deinit { worker?.cancel() }

    public func setManualShareOverride(_ enabled: Bool) {
        manualShareOverride = enabled
    }

    public func start(onSaved: @escaping @Sendable () async -> Void,
                      onError: @escaping @Sendable (any Error) async -> Void,
                      onShareChanged: @escaping @Sendable (Bool) async -> Void = { _ in }) {
        guard worker == nil, !stopped else { return }
        let interval = self.interval
        worker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval), tolerance: .seconds(1)) } catch { break }
                guard let self else { break }
                do {
                    if try await self.sample(at: Date(), onShareChanged: onShareChanged) { await onSaved() }
                } catch {
                    if !Task.isCancelled { await onError(error) }
                }
            }
        }
    }

    public func stop() async {
        stopped = true
        worker?.cancel()
        await worker?.value
        worker = nil
    }

    @discardableResult
    func sample(at date: Date, onShareChanged: @Sendable (Bool) async -> Void = { _ in }) async throws -> Bool {
        guard !stopped, !sampling, !Task.isCancelled else { return false }
        if let lastSampleAt, date.timeIntervalSince(lastSampleAt) < interval { return false }
        sampling = true
        defer { sampling = false }
        lastSampleAt = date
        guard await store.isRecording(meetingID), !stopped, !Task.isCancelled else { return false }
        let detected = await detector.detectActiveShare()
        guard !stopped, !Task.isCancelled else { return false }
        if shareDetected != (detected != nil) {
            shareDetected = detected != nil
            await onShareChanged(shareDetected)
        }
        guard !stopped, !Task.isCancelled,
              let share = detected ?? (manualShareOverride ? ActiveScreenShare(appBundle: "manual") : nil)
        else { return false }

        let frame = try await capturer.captureUnencodedFrame(for: share)
        guard !stopped, !Task.isCancelled, detected != nil || manualShareOverride else { return false }
        return try await store.appendScreenshot(to: meetingID, screenShareActive: true, at: date,
                                                threshold: threshold, interval: interval, unencoded: {
            try Task.checkCancellation()
            return frame
        })
    }
}
