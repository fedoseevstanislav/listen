import CoreGraphics
import ListenCore
import Testing

@Suite("MeetingOverlayLayout")
struct MeetingOverlayLayoutTests {
    @Test("Compact dimensions across all overlay modes")
    func compactDimensions() {
        #expect(MeetingOverlayLayout.size(for: .hidden, privacyMode: false, expanded: false) == .zero)

        let resting = MeetingOverlayLayout.size(for: .recording, privacyMode: false, expanded: false)
        let restingPrivate = MeetingOverlayLayout.size(for: .recording, privacyMode: true, expanded: false)
        #expect(resting == CGSize(width: 92, height: 28))
        #expect(restingPrivate == CGSize(width: 108, height: 28))
        // Resting pill height matches 2x cornerRadius for a seamless capsule-to-card morph.
        #expect(resting.height == MeetingOverlayLayout.cornerRadius * 2)

        let expanded = MeetingOverlayLayout.size(for: .recording, privacyMode: false, expanded: true)
        let expandedPrivate = MeetingOverlayLayout.size(for: .recording, privacyMode: true, expanded: true)
        #expect(expanded == CGSize(width: 148, height: 60))
        #expect(expandedPrivate == CGSize(width: 162, height: 60))
        #expect(expanded.height == MeetingOverlayLayout.inset * 2 + MeetingOverlayLayout.statusRowHeight
            + MeetingOverlayLayout.rowSpacing + MeetingOverlayLayout.actionRowHeight)

        let countdown = MeetingOverlayLayout.size(for: .recordingCountdown, privacyMode: false, expanded: false)
        let countdownPrivate = MeetingOverlayLayout.size(for: .recordingCountdown, privacyMode: true, expanded: true)
        #expect(countdown == CGSize(width: 216, height: 60))
        #expect(countdownPrivate == CGSize(width: 230, height: 60))
        // Strictly more compact than the prior 276x68 countdown card.
        #expect(countdown.width < 276)
        #expect(countdown.height < 68)
        #expect(countdownPrivate.width < 276)
        #expect(countdownPrivate.height < 68)

        let prompt = MeetingOverlayLayout.size(for: .callPrompt, privacyMode: false, expanded: false)
        #expect(prompt == CGSize(width: 296, height: 54))
    }

    @Test("Top-right anchor stays pinned while expanding and clamps inside screen bounds")
    func topRightAnchorAndClamping() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = MeetingOverlayLayout.defaultAnchor(in: bounds)

        let restingFrame = MeetingOverlayLayout.frame(
            size: MeetingOverlayLayout.size(for: .recording, privacyMode: false, expanded: false),
            anchor: anchor,
            in: bounds
        )
        let expandedFrame = MeetingOverlayLayout.frame(
            size: MeetingOverlayLayout.size(for: .recording, privacyMode: false, expanded: true),
            anchor: anchor,
            in: bounds
        )
        let countdownFrame = MeetingOverlayLayout.frame(
            size: MeetingOverlayLayout.size(for: .recordingCountdown, privacyMode: false, expanded: false),
            anchor: anchor,
            in: bounds
        )

        #expect(restingFrame.maxX == anchor.x)
        #expect(restingFrame.maxY == anchor.y)
        #expect(expandedFrame.maxX == anchor.x)
        #expect(expandedFrame.maxY == anchor.y)
        #expect(countdownFrame.maxX == anchor.x)
        #expect(countdownFrame.maxY == anchor.y)

        // Near bottom-left edge: expanding downward clamps back into visible bounds.
        let cornerAnchor = CGPoint(x: 50, y: 40)
        let clamped = MeetingOverlayLayout.frame(
            size: MeetingOverlayLayout.size(for: .recording, privacyMode: false, expanded: true),
            anchor: cornerAnchor,
            in: bounds
        )
        #expect(clamped.minX == bounds.minX)
        #expect(clamped.minY == bounds.minY)
    }

    @Test("Avoids overlapping dictation HUD when placed near bottom edge")
    func avoidsDictationHUD() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let dictationHUD = CGRect(x: 620, y: 20, width: 200, height: 40)
        let frame = MeetingOverlayLayout.frame(
            size: MeetingOverlayLayout.size(for: .recording, privacyMode: false, expanded: true),
            anchor: CGPoint(x: 760, y: 70),
            in: bounds,
            avoiding: dictationHUD
        )
        #expect(!frame.intersects(dictationHUD))
        #expect(frame.minY == dictationHUD.maxY + 8)
    }

    @Test("Hover expansion only allowed during non-dragging recording mode")
    func hoverExpansionGate() {
        #expect(MeetingOverlayLayout.allowsHoverExpansion(mode: .recording, dragging: false))
        #expect(!MeetingOverlayLayout.allowsHoverExpansion(mode: .recording, dragging: true))
        #expect(!MeetingOverlayLayout.allowsHoverExpansion(mode: .recordingCountdown, dragging: false))
        #expect(!MeetingOverlayLayout.allowsHoverExpansion(mode: .callPrompt, dragging: false))
        #expect(!MeetingOverlayLayout.allowsHoverExpansion(mode: .hidden, dragging: false))
    }
}
