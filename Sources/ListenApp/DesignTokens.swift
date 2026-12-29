import AppKit
import ListenCore
import Observation
import QuartzCore
import SwiftUI

extension AppAppearance {
    func nsAppearanceName(highContrast: Bool) -> NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: highContrast ? .accessibilityHighContrastAqua : .aqua
        case .dark: highContrast ? .accessibilityHighContrastDarkAqua : .darkAqua
        }
    }

    @MainActor
    func applyToApplication() {
        guard let app = NSApp else { return }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        app.appearance = nsAppearanceName(highContrast: highContrast).flatMap(NSAppearance.init(named:))
    }
}

@MainActor
enum ListenTokens {
    static let canvas = adaptive(0xF9F8F6, 0x151517, systemCanvasAtHighContrast: true)
    static let card = adaptive(0xFFFFFF, 0x1E1E22)
    static let well = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.038, darkOpacity: 0.055)
    static let inkPrimary = adaptive(0x1A1A1D, 0xF3F3F5)
    static let inkSecondary = adaptive(0x63636A, 0x9A9AA3)
    static let inkTertiary = adaptive(0x8E8E96, 0x82828C)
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
    static let citationEdge = adaptive(0xC97A00, 0xFBBF24, lightOpacity: 0.58, darkOpacity: 0.64)
    static let speakerHighlightFill = adaptive(0xF59E0B, 0xFBBF24, lightOpacity: 0.08, darkOpacity: 0.11)
    static let speakerHighlightEdge = adaptive(0xC97A00, 0xFBBF24, lightOpacity: 0.34, darkOpacity: 0.42)
    static let hairline = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.07, darkOpacity: 0.08)
    static let cardHairline = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.07, darkOpacity: 0.09)
    static let cardShadow = adaptive(0x000000, 0x000000, lightOpacity: 0.04, darkOpacity: 0.24)
    static let filterSelection = adaptive(0xFFFFFF, 0x2C2C32)
    static let glassHairline = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.09, darkOpacity: 0.12)
    static let overlayHoverRim = adaptive(0x000000, 0xFFFFFF, lightOpacity: 0.14, darkOpacity: 0.18)
    static let glassVeil = adaptive(0xFFFFFF, 0x1C1C20, lightOpacity: 0.32, darkOpacity: 0.36)
    static let ambientShadow = adaptive(0x000000, 0x000000, lightOpacity: 0.11, darkOpacity: 0.42)
    static let contactShadow = adaptive(0x000000, 0x000000, lightOpacity: 0.05, darkOpacity: 0.22)
    static let specularRim = LinearGradient(stops: [
        .init(color: adaptive(0xFFFFFF, 0xFFFFFF, lightOpacity: 0.78, darkOpacity: 0.26), location: 0),
        .init(color: adaptive(0xFFFFFF, 0xFFFFFF, lightOpacity: 0.18, darkOpacity: 0.06), location: 0.5),
        .init(color: adaptive(0x000000, 0x000000, lightOpacity: 0.06, darkOpacity: 0.35), location: 1),
    ], startPoint: .top, endPoint: .bottom)
    static let smokedGlass = Color(red: 24.0 / 255, green: 24.0 / 255, blue: 27.0 / 255)
    static let smokedRim = LinearGradient(stops: [
        .init(color: .white.opacity(0.22), location: 0),
        .init(color: .white.opacity(0.06), location: 0.5),
        .init(color: .black.opacity(0.35), location: 1),
    ], startPoint: .top, endPoint: .bottom)

    static let capturePillRadius: CGFloat = 22
    static let capturePillInset: CGFloat = 5
    static let captureButtonHeight = (capturePillRadius - capturePillInset) * 2
    static let cardRadius: CGFloat = 14
    static let cardInset: CGFloat = 6
    static let cardRowRadius = cardRadius - cardInset
    static let filterRadius: CGFloat = 14
    static let filterInset: CGFloat = 3
    static let overlayRadius = MeetingOverlayLayout.cornerRadius
    static let overlayInset = MeetingOverlayLayout.inset
    static let overlayActionRadius = MeetingOverlayLayout.actionRadius
    static let wellRadius: CGFloat = 10
    static let wellInset: CGFloat = 3
    static let clipRadius = wellRadius - wellInset

    static let homeMeasure: CGFloat = 680
    static let homePadding: CGFloat = 28
    static let notesMeasure: CGFloat = 660
    static let notesPadding: CGFloat = 32
    static let notesFontSize: CGFloat = 14.5
    static let notesLineSpacing: CGFloat = 5.5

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
    static let meter = Animation.spring(duration: 0.12, bounce: 0)
    static let timer = Animation.snappy(duration: 0.22)
    static let notesCrossfade = Animation.easeInOut(duration: 0.16)
    static let citationEntrance = Animation.easeOut(duration: 0.18)
    static let citationFade = Animation.easeOut(duration: 1.4)

    static func animation(_ animation: Animation, reduceMotion: Bool, opacityOnly: Bool = false) -> Animation? {
        if !reduceMotion { return animation }
        return opacityOnly ? .easeInOut(duration: 0.15) : nil
    }
}

@MainActor
struct ListenPaperSurface: ViewModifier {
    var radius = ListenTokens.cardRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape.fill(ListenTokens.card)
                    .shadow(color: ListenTokens.cardShadow, radius: 4, y: 1)
            }
            .overlay {
                shape.strokeBorder(ListenTokens.cardHairline, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }
}

struct ListenGlassSurface<SurfaceShape: InsettableShape>: ViewModifier {
    let shape: SurfaceShape
    var isPrivate = false
    var material: Material = .regular
    var smoked = false
    var showsShadow = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background {
            let surface = ZStack {
                if reduceTransparency {
                    shape.fill(smoked ? ListenTokens.smokedGlass : ListenTokens.card)
                } else {
                    shape.fill(smoked ? .thick : material)
                    shape.fill(smoked ? ListenTokens.smokedGlass.opacity(0.72) : ListenTokens.glassVeil)
                }
                shape.fill(ListenTokens.privacyFill).opacity(isPrivate ? 1 : 0)
                shape.inset(by: 0.5)
                    .strokeBorder(smoked ? ListenTokens.smokedRim : ListenTokens.specularRim, lineWidth: 1)
                shape.strokeBorder(ListenTokens.glassHairline, lineWidth: 0.5)
                shape.strokeBorder(ListenTokens.privacyRim, lineWidth: 0.5).opacity(isPrivate ? 1 : 0)
            }
            .clipShape(shape)
            .allowsHitTesting(false)

            if showsShadow {
                surface
                    .compositingGroup()
                    .shadow(color: ListenTokens.ambientShadow, radius: 18, y: 8)
                    .shadow(color: ListenTokens.contactShadow, radius: 2, y: 1)
                    .shadow(color: ListenTokens.privacyIndigo.opacity(isPrivate ? 0.14 : 0),
                            radius: isPrivate ? 14 : 0)
            } else {
                surface
            }
        }
    }
}

struct BreathingRecordingDot: View {
    let diameter: CGFloat
    var paused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        BreathingDotLayerView(diameter: diameter, paused: paused, reduceMotion: reduceMotion)
            .frame(width: diameter, height: diameter)
    }
}

/// Animates opacity directly on a Core Animation layer so recording never ticks SwiftUI on the main thread,
/// and pauses automatically while its host window is occluded behind full-screen or overlapping call windows.
private struct BreathingDotLayerView: NSViewRepresentable {
    let diameter: CGFloat
    let paused: Bool
    let reduceMotion: Bool

    func makeNSView(context: Context) -> OcclusionAwareDotView {
        let view = OcclusionAwareDotView(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        view.configure(diameter: diameter, paused: paused, reduceMotion: reduceMotion)
        return view
    }

    func updateNSView(_ nsView: OcclusionAwareDotView, context: Context) {
        nsView.configure(diameter: diameter, paused: paused, reduceMotion: reduceMotion)
    }

    final class OcclusionAwareDotView: NSView {
        private static let animationKey = "listen.breathingOpacity"
        private var dotDiameter: CGFloat = 7
        private var isPaused = false
        private var reduceMotion = false
        nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            wantsLayer = true
        }

        deinit {
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            if let window {
                occlusionObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncDotLayer() }
                }
            }
            syncDotLayer()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            syncDotLayer()
        }

        func configure(diameter: CGFloat, paused: Bool, reduceMotion: Bool) {
            dotDiameter = diameter
            isPaused = paused
            self.reduceMotion = reduceMotion
            syncDotLayer()
        }

        private func syncDotLayer() {
            guard let layer else { return }
            var resolvedCGColor = NSColor.labelColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let color = isPaused ? NSColor.secondaryLabelColor : NSColor(ListenTokens.recordDot)
                resolvedCGColor = color.cgColor
            }
            layer.backgroundColor = resolvedCGColor
            layer.cornerRadius = dotDiameter / 2
            let windowVisible = window?.occlusionState.contains(.visible) ?? true
            let shouldPulse = windowVisible && !isPaused && !reduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled
            if shouldPulse {
                if layer.animation(forKey: Self.animationKey) == nil {
                    let pulse = CABasicAnimation(keyPath: "opacity")
                    pulse.fromValue = 1.0
                    pulse.toValue = 0.55
                    pulse.duration = 1.4
                    pulse.autoreverses = true
                    pulse.repeatCount = .infinity
                    pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    pulse.isRemovedOnCompletion = false
                    layer.add(pulse, forKey: Self.animationKey)
                }
            } else {
                layer.removeAnimation(forKey: Self.animationKey)
                layer.opacity = 1.0
            }
        }
    }
}

struct RecordingWaveform: View {
    let model: AppModel
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let count = compact ? 5 : 7
        let offset = compact ? 1 : 0
        let color = model.recordingPrivacyMode ? ListenTokens.privacyIndigo : ListenTokens.recordCoral
        let levels = model.recordingWaveformLevels
        let samples: [Double] = (0..<count).map { index in
            let distance = abs(index - count / 2)
            let envelope = 1 - Double(distance) * 0.18
            return model.isPaused ? 0
                : reduceMotion ? model.recordingWaveLevel * envelope : levels[index + offset]
        }
        let barWidth: CGFloat = compact ? 2 : 2.5
        let spacing: CGFloat = compact ? 2 : 2.5
        let totalWidth = CGFloat(count) * barWidth + CGFloat(max(0, count - 1)) * spacing
        return WaveformLayerView(
            samples: samples,
            color: color,
            barWidth: barWidth,
            spacing: spacing,
            animate: !reduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        .frame(width: totalWidth, height: 15)
        .accessibilityHidden(true)
    }
}

/// Renders waveform bars directly on CALayers so bar-height interpolation runs on the compositor
/// instead of triggering 60–120 Hz SwiftUI layout passes on the main thread.
private struct WaveformLayerView: NSViewRepresentable {
    let samples: [Double]
    let color: Color
    let barWidth: CGFloat
    let spacing: CGFloat
    let animate: Bool

    final class ContainerView: NSView {
        var barLayers: [CALayer] = []
        private var lastSamples: [Double] = []
        private var lastColor: Color = ListenTokens.recordCoral
        private var lastBarWidth: CGFloat = 2.5
        private var lastSpacing: CGFloat = 2.5

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            guard !lastSamples.isEmpty else { return }
            applyBars(samples: lastSamples, color: lastColor, barWidth: lastBarWidth,
                      spacing: lastSpacing, animate: false)
        }

        func applyBars(samples: [Double], color: Color, barWidth: CGFloat, spacing: CGFloat, animate: Bool) {
            lastSamples = samples
            lastColor = color
            lastBarWidth = barWidth
            lastSpacing = spacing
            guard let root = layer else { return }
            if barLayers.count != samples.count {
                barLayers.forEach { $0.removeFromSuperlayer() }
                barLayers = (0..<samples.count).map { _ in
                    let barLayer = CALayer()
                    barLayer.cornerRadius = barWidth / 2
                    root.addSublayer(barLayer)
                    return barLayer
                }
            }
            var activeCGColor = NSColor.labelColor.cgColor
            var idleCGColor = NSColor.labelColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let resolved = NSColor(color)
                activeCGColor = resolved.withAlphaComponent(0.88).cgColor
                idleCGColor = resolved.withAlphaComponent(0.28).cgColor
            }
            let containerHeight: CGFloat = 15
            CATransaction.begin()
            if animate {
                CATransaction.setAnimationDuration(0.14)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            } else {
                CATransaction.setDisableActions(true)
            }
            for (index, sample) in samples.enumerated() {
                let barLayer = barLayers[index]
                let height = max(3, min(15, 3 + 12 * CGFloat(sample)))
                let x = CGFloat(index) * (barWidth + spacing) + barWidth / 2
                barLayer.position = CGPoint(x: x, y: containerHeight / 2)
                barLayer.bounds = CGRect(x: 0, y: 0, width: barWidth, height: height)
                barLayer.cornerRadius = barWidth / 2
                barLayer.backgroundColor = sample >= 0.02 ? activeCGColor : idleCGColor
            }
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> ContainerView {
        let view = ContainerView(frame: NSRect(x: 0, y: 0, width: 18, height: 15))
        view.wantsLayer = true
        view.applyBars(samples: samples, color: color, barWidth: barWidth, spacing: spacing, animate: false)
        return view
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        nsView.applyBars(samples: samples, color: color, barWidth: barWidth, spacing: spacing, animate: animate)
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
    var showingPeopleSheet = false
    var peopleProfileID: String?
    var hoveredMeetingID: MeetingID?
    var hoveredUpcomingID: String?
    var upcomingExpanded = true
    var privacyBounceToken = 0
}

enum TranscriptScrollCommand: Equatable {
    case bottom(animated: Bool)
    case paragraph(TranscriptParagraph.ID, animated: Bool)
}

struct TranscriptScrollRequest: Equatable {
    let token: UUID
    let command: TranscriptScrollCommand
}

@MainActor @Observable
final class MeetingUIState {
    var activeParticipantChip: String?
    var hoveredParticipantChip: String?
    var participantAssigning = false
    let participantPickerState = SpeakerPickerState()
    var highlightedParagraphID: TranscriptParagraph.ID?
    var citationPulseID: UUID?
    var transcriptSpeakerID: String?
    var transcriptSpeakerMode: TranscriptSpeakerMode = .highlight
    var focusedSpeakerParagraphID: TranscriptParagraph.ID?
    var speakerScrollRequest: UUID?
    var transcriptScrollRequest: TranscriptScrollRequest?
    var screenshotsExpanded = false
    var previousMeetingExpanded = false
    var showingPeopleFromAudio = false
    var chatFocusRequest = 0

    func requestTranscriptScroll(_ command: TranscriptScrollCommand) {
        transcriptScrollRequest = TranscriptScrollRequest(token: UUID(), command: command)
    }
}
