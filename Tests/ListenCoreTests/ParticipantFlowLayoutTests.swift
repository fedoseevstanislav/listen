import CoreGraphics
import Testing
@testable import ListenCore

@Suite("ParticipantFlowGeometry")
struct ParticipantFlowLayoutTests {
    @Test("empty subviews return zero size and no placements")
    func empty() {
        #expect(ParticipantFlowGeometry.sizeThatFits(itemSizes: [], proposedWidth: 0) == .zero)
        #expect(ParticipantFlowGeometry.sizeThatFits(itemSizes: [], proposedWidth: 320) == .zero)
        #expect(ParticipantFlowGeometry.arrange(itemSizes: [], maxWidth: 320)
                == ParticipantFlowGeometry.Arrangement(size: .zero, placements: []))
    }

    @Test("zero, negative, and NaN width probes agree between sizeThatFits and arrange without vertical stacking")
    func zeroNegativeAndNaNWidthStaySingleRow() {
        let chips = [
            CGSize(width: 124, height: 24),
            CGSize(width: 95, height: 24),
            CGSize(width: 46, height: 24),
            CGSize(width: 108, height: 24),
            CGSize(width: 108, height: 24),
            CGSize(width: 108, height: 24),
            CGSize(width: 108, height: 24),
            CGSize(width: 108, height: 24),
        ]

        for probeWidth in [CGFloat(0), CGFloat(-10), CGFloat.nan] {
            let fitted = ParticipantFlowGeometry.sizeThatFits(itemSizes: chips, proposedWidth: probeWidth)
            let arranged = ParticipantFlowGeometry.arrange(itemSizes: chips, maxWidth: probeWidth)
            #expect(fitted == CGSize(width: 0, height: 24))
            #expect(arranged.size == fitted)
            #expect(arranged.placements.count == chips.count)
            #expect(arranged.placements.allSatisfy { $0.origin == .zero && $0.size == CGSize(width: 0, height: 24) })
        }
    }

    @Test("finite width wraps items left-to-right including exact-fit boundary")
    func wrapsCleanlyAtFiniteWidthAndExactBoundary() {
        let exactFit = [
            CGSize(width: 100, height: 24),
            CGSize(width: 95, height: 24),
        ]
        // 100 + 5 + 95 == 200 fits on a single row
        let exactArrangement = ParticipantFlowGeometry.arrange(itemSizes: exactFit, maxWidth: 200, spacing: 5)
        #expect(exactArrangement.size == CGSize(width: 200, height: 24))
        #expect(exactArrangement.placements == [
            .init(origin: CGPoint(x: 0, y: 0), size: CGSize(width: 100, height: 24)),
            .init(origin: CGPoint(x: 105, y: 0), size: CGSize(width: 95, height: 24)),
        ])

        // 100 + 5 + 96 == 201 wraps onto a second row
        let overflowByOne = [
            CGSize(width: 100, height: 24),
            CGSize(width: 96, height: 24),
        ]
        let wrapped = ParticipantFlowGeometry.arrange(itemSizes: overflowByOne, maxWidth: 200, spacing: 5)
        #expect(wrapped.size == CGSize(width: 100, height: 53))
        #expect(wrapped.placements == [
            .init(origin: CGPoint(x: 0, y: 0), size: CGSize(width: 100, height: 24)),
            .init(origin: CGPoint(x: 0, y: 29), size: CGSize(width: 96, height: 24)),
        ])
        #expect(ParticipantFlowGeometry.sizeThatFits(itemSizes: overflowByOne, proposedWidth: 200, spacing: 5)
                == CGSize(width: 100, height: 53))
    }

    @Test("mixed item heights advance subsequent rows by the tallest item in the row")
    func mixedHeightRows() {
        let items = [
            CGSize(width: 80, height: 24),
            CGSize(width: 90, height: 32),
            CGSize(width: 70, height: 20),
        ]
        let arranged = ParticipantFlowGeometry.arrange(itemSizes: items, maxWidth: 200, spacing: 5)
        // Row 1: width 175, height max(24, 32) = 32; Row 2 starts at y = 32 + 5 = 37
        #expect(arranged.size == CGSize(width: 175, height: 57))
        #expect(arranged.placements == [
            .init(origin: CGPoint(x: 0, y: 0), size: CGSize(width: 80, height: 24)),
            .init(origin: CGPoint(x: 85, y: 0), size: CGSize(width: 90, height: 32)),
            .init(origin: CGPoint(x: 0, y: 37), size: CGSize(width: 70, height: 20)),
        ])
    }

    @Test("oversized single item clamps width without inflating height and negative spacing clamps to zero")
    func oversizedItemAndNegativeSpacing() {
        let chips = [
            CGSize(width: 240, height: 24),
            CGSize(width: 80, height: 24),
        ]
        let arrangement = ParticipantFlowGeometry.arrange(itemSizes: chips, maxWidth: 160, spacing: 5)
        #expect(arrangement.size == CGSize(width: 160, height: 53))
        #expect(arrangement.placements[0] == .init(origin: .zero, size: CGSize(width: 160, height: 24)))
        #expect(arrangement.placements[1] == .init(origin: CGPoint(x: 0, y: 29), size: CGSize(width: 80, height: 24)))

        let clampedSpacing = ParticipantFlowGeometry.arrange(
            itemSizes: [CGSize(width: 50, height: 20), CGSize(width: 50, height: 20)],
            maxWidth: 200,
            spacing: -8
        )
        #expect(clampedSpacing.size == CGSize(width: 100, height: 20))
        #expect(clampedSpacing.placements[1].origin == CGPoint(x: 50, y: 0))
    }

    @Test("unspecified and infinite proposals lay out on one row")
    func unspecifiedWidthSingleRow() {
        let chips = [
            CGSize(width: 100, height: 24),
            CGSize(width: 80, height: 28),
        ]
        #expect(ParticipantFlowGeometry.sizeThatFits(itemSizes: chips, proposedWidth: nil, spacing: 5)
                == CGSize(width: 185, height: 28))
        #expect(ParticipantFlowGeometry.sizeThatFits(itemSizes: chips, proposedWidth: .infinity, spacing: 5)
                == CGSize(width: 185, height: 28))
    }

    @Test("editor header chrome height stays bounded and never exceeds usable viewport")
    func editorHeaderChromeCap() {
        // Minimum window height (488): reserves room for Notes and bottom pill
        #expect(ParticipantFlowGeometry.maxEditorHeaderChromeHeight(viewportHeight: 488, bottomSafeAreaInset: 0) == 218)
        #expect(ParticipantFlowGeometry.maxEditorHeaderChromeHeight(viewportHeight: 488, bottomSafeAreaInset: 60) == 158)
        // Standard window height (710): caps chrome at 48% of usable height
        #expect(ParticipantFlowGeometry.maxEditorHeaderChromeHeight(viewportHeight: 710, bottomSafeAreaInset: 0) == 340)
        // Zero and very small viewports never exceed usable height
        #expect(ParticipantFlowGeometry.maxEditorHeaderChromeHeight(viewportHeight: 0, bottomSafeAreaInset: 0) == 0)
        #expect(ParticipantFlowGeometry.maxEditorHeaderChromeHeight(viewportHeight: 40, bottomSafeAreaInset: 0) == 40)
        #expect(ParticipantFlowGeometry.maxEditorHeaderChromeHeight(viewportHeight: .nan, bottomSafeAreaInset: 0) == 0)
    }
}
