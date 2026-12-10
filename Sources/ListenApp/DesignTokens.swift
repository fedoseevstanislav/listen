import AppKit
import ListenCore
import Observation
import SwiftUI

@MainActor
enum ListenTokens {
    static let canvas = adaptive(0xF9F8F6, 0x151517, systemCanvasAtHighContrast: true)
    static let card = adaptive(0xFFFFFF, 0x1E1E22)
    static let well = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.038, darkOpacity: 0.055)
    static let inkPrimary = adaptive(0x1A1A1D, 0xF3F3F5)
    static let inkSecondary = adaptive(0x63636A, 0x9A9AA3)
    static let inkTertiary = adaptive(0x8E8E96, 0x6E6E77)
    static let recordCoral = adaptive(0xE0352B, 0xFF453A)
    static let recordDot = adaptive(0xFF3B30, 0xFF453A)
    static let recordCoralSoft = adaptive(0xFF3B30, 0xFF453A, lightOpacity: 0.10, darkOpacity: 0.16)
    static let privacyIndigo = adaptive(0x46568A, 0x93A8EE)
    static let privacyFill = adaptive(0x46568A, 0x8399E6, lightOpacity: 0.11, darkOpacity: 0.16)
    static let privacyRim = adaptive(0x46568A, 0x93A8EE, lightOpacity: 0.34, darkOpacity: 0.38)
    static let aiIris = adaptive(0x6D54CE, 0xA88BFA)
    static let aiWash = adaptive(0x6D54CE, 0xA88BFA, lightOpacity: 0.10, darkOpacity: 0.15)
    static let statusSuccess = adaptive(0x248A3D, 0x30D158)
    static let statusWarn = adaptive(0xC97A00, 0xFF9F0A)
    static let citationPulse = adaptive(0xF59E0B, 0xFBBF24, lightOpacity: 0.15, darkOpacity: 0.18)
    static let hairline = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.07, darkOpacity: 0.08)
    static let glassHairline = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.09, darkOpacity: 0.12)
    static let glassVeil = adaptive(0xFFFFFF, 0x1C1C20, lightOpacity: 0.32, darkOpacity: 0.36)
    static let ambientShadow = adaptive(0x000000, 0x000000, lightOpacity: 0.11, darkOpacity: 0.42)
    static let contactShadow = adaptive(0x000000, 0x000000, lightOpacity: 0.05, darkOpacity: 0.22)
    static let specularRim = LinearGradient(stops: [
        .init(color: adaptive(0xFFFFFF, 0xFFFFFF, lightOpacity: 0.78, darkOpacity: 0.26), location: 0),
        .init(color: adaptive(0xFFFFFF, 0xFFFFFF, lightOpacity: 0.18, darkOpacity: 0.06), location: 0.5),
        .init(color: adaptive(0x000000, 0x000000, lightOpacity: 0.06, darkOpacity: 0.35), location: 1),
    ], startPoint: .top, endPoint: .bottom)

    static let capturePillRadius: CGFloat = 22
    static let capturePillInset: CGFloat = 5
    static let captureButtonHeight = (capturePillRadius - capturePillInset) * 2
    static let cardRadius: CGFloat = 14
    static let cardInset: CGFloat = 6
    static let cardRowRadius = cardRadius - cardInset
    static let filterRadius: CGFloat = 14
    static let filterInset: CGFloat = 3
    static let overlayRadius: CGFloat = 18
    static let overlayInset: CGFloat = 6
    static let overlayActionRadius = overlayRadius - overlayInset
    static let wellRadius: CGFloat = 10
    static let wellInset: CGFloat = 3
    static let clipRadius = wellRadius - wellInset

    static let homeMeasure: CGFloat = 680
    static let homePadding: CGFloat = 28
    static let notesMeasure: CGFloat = 660
    static let notesPadding: CGFloat = 32

    private static func adaptive(_ light: UInt32, _ dark: UInt32,
                                 lightOpacity: CGFloat = 1, darkOpacity: CGFloat = 1,
                                 systemCanvasAtHighContrast: Bool = false) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua, .darkAqua,
            ])
            if systemCanvasAtHighContrast,
               match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua {
                return .windowBackgroundColor
            }
            let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: isDark ? darkOpacity : lightOpacity)
        }))
    }
}

@MainActor
enum ListenMotion {
    static let hero = Animation.spring(duration: 0.40, bounce: 0.12)
    static let glide = Animation.spring(response: 0.28, dampingFraction: 0.86)
    static let micro = Animation.easeOut(duration: 0.15)
    static let popover = Animation.spring(duration: 0.34, bounce: 0.06)
    static let press = Animation.spring(duration: 0.14, bounce: 0)
    static let release = Animation.spring(duration: 0.28, bounce: 0.20)

    static func animation(_ animation: Animation, reduceMotion: Bool, opacityOnly: Bool = false) -> Animation? {
        if !reduceMotion { return animation }
        return opacityOnly ? .easeInOut(duration: 0.15) : nil
    }
}

struct ListenGlassSurface<SurfaceShape: InsettableShape>: ViewModifier {
    let shape: SurfaceShape
    var isPrivate = false
    var material: Material = .regular
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background {
            ZStack {
                if reduceTransparency {
                    shape.fill(ListenTokens.card)
                } else {
                    shape.fill(material)
                    shape.fill(ListenTokens.glassVeil)
                }
                if isPrivate { shape.fill(ListenTokens.privacyFill) }
                shape.inset(by: 0.5).strokeBorder(ListenTokens.specularRim, lineWidth: 1)
                shape.strokeBorder(isPrivate ? ListenTokens.privacyRim : ListenTokens.glassHairline, lineWidth: 0.5)
            }
            .compositingGroup()
            .shadow(color: ListenTokens.ambientShadow, radius: 18, y: 8)
            .shadow(color: ListenTokens.contactShadow, radius: 2, y: 1)
            .allowsHitTesting(false)
        }
    }
}

struct TactileButtonStyle: ButtonStyle {
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed
        return configuration.label
            .scaleEffect(isPressed && !reduceMotion ? (compact ? 0.97 : 0.985) : 1)
            .opacity(isEnabled ? 1 : 0.55)
            .animation(ListenMotion.animation(isPressed ? ListenMotion.press : ListenMotion.release,
                                              reduceMotion: reduceMotion), value: isPressed)
    }
}

@MainActor @Observable
final class WorkspaceUIState {
    var searchExpanded = false
    var hoveredMeetingID: MeetingID?
    var hoveredUpcomingID: String?
    var upcomingExpanded = true
    var privacyBounceToken = 0
}

@MainActor @Observable
final class MeetingUIState {
    var activeParticipantChip: String?
    var highlightedParagraphID: TranscriptParagraph.ID?
    var screenshotsExpanded = true
    var previousMeetingExpanded = false
    var chatFocusRequest = 0
}
