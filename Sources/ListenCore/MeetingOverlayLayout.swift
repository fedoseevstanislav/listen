import CoreGraphics
import Foundation

public enum MeetingOverlayDisplayMode: Equatable, Sendable {
    case hidden
    case callPrompt
    case recording
    case recordingCountdown

    public var showsRecording: Bool {
        self == .recording || self == .recordingCountdown
    }
}

public enum MeetingOverlayLayout {
    public static let cornerRadius: CGFloat = 14
    public static let inset: CGFloat = 5
    public static let actionRadius: CGFloat = cornerRadius - inset
    public static let statusRowHeight: CGFloat = 22
    public static let actionRowHeight: CGFloat = 24
    public static let rowSpacing: CGFloat = 4
    public static let screenMargin: CGFloat = 16
    public static let hoverEnterDelayMs: Int = 90
    public static let hoverExitDelayMs: Int = 260

    public static func size(for mode: MeetingOverlayDisplayMode, privacyMode: Bool, expanded: Bool) -> CGSize {
        switch mode {
        case .hidden:
            return .zero
        case .callPrompt:
            return CGSize(width: 296, height: 54)
        case .recording:
            if expanded {
                return CGSize(width: privacyMode ? 162 : 148, height: 60)
            }
            return CGSize(width: privacyMode ? 108 : 92, height: 28)
        case .recordingCountdown:
            return CGSize(width: privacyMode ? 230 : 216, height: 60)
        }
    }

    public static func allowsHoverExpansion(mode: MeetingOverlayDisplayMode, dragging: Bool) -> Bool {
        mode == .recording && !dragging
    }

    public static func defaultAnchor(in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.maxX - screenMargin, y: bounds.maxY - screenMargin)
    }

    public static func frame(size: CGSize, anchor: CGPoint, in bounds: CGRect,
                             avoiding avoidedRect: CGRect? = nil) -> CGRect {
        let maxX = max(bounds.minX, bounds.maxX - size.width)
        let maxY = max(bounds.minY, bounds.maxY - size.height)
        var frame = CGRect(x: min(max(anchor.x - size.width, bounds.minX), maxX),
                           y: min(max(anchor.y - size.height, bounds.minY), maxY),
                           width: size.width,
                           height: size.height)
        if let avoidedRect, frame.intersects(avoidedRect) {
            frame.origin.y = min(maxY, avoidedRect.maxY + 8)
        }
        return frame
    }
}
