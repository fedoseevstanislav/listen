import CoreGraphics
import Foundation

/// Pure wrapping flow geometry for meeting participant chips and bounded editor header layout.
///
/// Keeping minimum-size (`proposedWidth <= 0`) probes bounded to a single row prevents AppKit/SwiftUI
/// split views (such as `.inspector`) from inflating their minimum height past the window height
/// when the user resizes the workspace window.
public enum ParticipantFlowGeometry {
    public struct Placement: Equatable, Sendable {
        public let origin: CGPoint
        public let size: CGSize

        public init(origin: CGPoint, size: CGSize) {
            self.origin = origin
            self.size = size
        }
    }

    public struct Arrangement: Equatable, Sendable {
        public let size: CGSize
        public let placements: [Placement]

        public init(size: CGSize, placements: [Placement]) {
            self.size = size
            self.placements = placements
        }
    }

    public static let defaultSpacing: CGFloat = 5

    public static func sizeThatFits(
        itemSizes: [CGSize],
        proposedWidth: CGFloat?,
        spacing: CGFloat = defaultSpacing
    ) -> CGSize {
        guard !itemSizes.isEmpty else { return .zero }
        let widthLimit = proposedWidth ?? .infinity
        let measured = arrange(itemSizes: itemSizes, maxWidth: widthLimit, spacing: spacing).size
        if let proposedWidth, proposedWidth.isFinite, proposedWidth > 0 {
            return CGSize(width: min(measured.width, proposedWidth), height: measured.height)
        }
        return measured
    }

    public static func arrange(
        itemSizes: [CGSize],
        maxWidth: CGFloat,
        spacing: CGFloat = defaultSpacing
    ) -> Arrangement {
        guard !itemSizes.isEmpty else {
            return Arrangement(size: .zero, placements: [])
        }
        let sanitizedItems = itemSizes.map { size in
            CGSize(
                width: size.width.isFinite ? max(0, size.width) : 0,
                height: size.height.isFinite ? max(0, size.height) : 0
            )
        }
        if maxWidth.isNaN || maxWidth <= 0 {
            let singleRowHeight = sanitizedItems.map(\.height).max() ?? 0
            let placements = sanitizedItems.map { item in
                Placement(origin: .zero, size: CGSize(width: 0, height: item.height))
            }
            return Arrangement(size: CGSize(width: 0, height: singleRowHeight), placements: placements)
        }

        let effectiveSpacing = spacing.isFinite ? max(0, spacing) : 0
        let width = maxWidth
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var contentWidth: CGFloat = 0
        var placements: [Placement] = []
        placements.reserveCapacity(sanitizedItems.count)

        for ideal in sanitizedItems {
            let clampedSize = CGSize(width: min(ideal.width, width), height: ideal.height)
            if x > 0, x + effectiveSpacing + clampedSize.width > width {
                x = 0
                y += rowHeight + effectiveSpacing
                rowHeight = 0
            }
            if x > 0 { x += effectiveSpacing }
            placements.append(Placement(origin: CGPoint(x: x, y: y), size: clampedSize))
            x += clampedSize.width
            rowHeight = max(rowHeight, clampedSize.height)
            contentWidth = max(contentWidth, x)
        }
        return Arrangement(size: CGSize(width: contentWidth, height: y + rowHeight), placements: placements)
    }

    /// Maximum height reserved for scrollable editor metadata/extras above the Notes section so
    /// Notes always remains visible and the left pane never overflows the window vertically.
    public static func maxEditorHeaderChromeHeight(
        viewportHeight: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> CGFloat {
        let safeViewport = viewportHeight.isFinite ? max(0, viewportHeight) : 0
        let safeBottom = bottomSafeAreaInset.isFinite ? max(0, bottomSafeAreaInset) : 0
        let usable = max(0, safeViewport - safeBottom)
        guard usable > 0 else { return 0 }
        let preferredCap = max(60, min(usable * 0.48, usable - 270))
        return floor(min(usable, preferredCap))
    }
}
