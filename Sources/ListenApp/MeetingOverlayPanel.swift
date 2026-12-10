import AppKit
import Observation
import QuartzCore
import SwiftUI

enum MeetingOverlayMode: Equatable {
    case hidden, callPrompt, recording, recordingCountdown

    @MainActor
    init(model: AppModel) {
        if model.isQuitting {
            self = .hidden
        } else if model.isRecording, model.settings.callEndCountdownSurface == .floating {
            self = model.callEndCountdown == nil ? .recording : .recordingCountdown
        } else if !model.isRecording, model.prompt != nil, model.settings.callPromptSurface == .floating {
            self = .callPrompt
        } else {
            self = .hidden
        }
    }

    func size(privacyMode: Bool) -> NSSize {
        switch self {
        case .hidden: .zero
        case .callPrompt: NSSize(width: 312, height: 62)
        case .recording: NSSize(width: privacyMode ? 112 : 96, height: 30)
        case .recordingCountdown: NSSize(width: 276, height: 68)
        }
    }

    var showsRecording: Bool { self == .recording || self == .recordingCountdown }
}

@MainActor @Observable
private final class MeetingOverlayPresentation {
    var mode: MeetingOverlayMode = .hidden
    var dismissHovered = false
    var recordingHovered = false
}

@MainActor
private final class MeetingOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MeetingOverlayController: NSObject, NSWindowDelegate {
    private var panel: MeetingOverlayWindow?
    private let presentation = MeetingOverlayPresentation()
    private var draggedAnchor: NSPoint?
    private var positionedOrigin: NSPoint?
    // A frame animation can emit move notifications before it reaches the target.
    private var frameUpdate: UUID?

    func sync(with model: AppModel) {
        let next = MeetingOverlayMode(model: model)
        let previous = presentation.mode
        guard next != previous else { return }
        guard next != .hidden else {
            hide()
            return
        }

        let size = next.size(privacyMode: model.recordingPrivacyMode)
        let panel = self.panel ?? makePanel(size: size, model: model)
        self.panel = panel
        presentation.mode = next
        presentation.dismissHovered = false
        if !previous.showsRecording { presentation.recordingHovered = false }

        position(panel, size: size, animate: previous.showsRecording && next.showsRecording)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        presentation.mode = .hidden
        frameUpdate = nil
        panel?.delegate = nil
        panel?.close()
        panel?.contentView = nil
        panel = nil
        positionedOrigin = nil
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel, panel.isVisible, frameUpdate == nil, panel.frame.origin != positionedOrigin,
              let screen = panel.screen ?? activeScreen else { return }
        let frame = panel.frame
        position(panel, size: frame.size, anchor: NSPoint(x: frame.maxX, y: frame.maxY),
                 in: screen.visibleFrame)
        draggedAnchor = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
    }

    private var activeScreen: NSScreen? {
        screen(at: NSEvent.mouseLocation) ?? NSScreen.main
    }

    private func screen(at point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
    }

    private func position(_ panel: MeetingOverlayWindow, size: NSSize, animate: Bool) {
        let anchorScreen = draggedAnchor.flatMap { anchor in
            screen(at: NSPoint(x: anchor.x - 1, y: anchor.y - 1))
        }
        let currentScreen = panel.isVisible ? panel.screen : nil
        guard let screen = currentScreen ?? anchorScreen ?? activeScreen else {
            let origin = panel.isVisible ? NSPoint(x: panel.frame.maxX - size.width, y: panel.frame.maxY - size.height)
                : panel.frame.origin
            setFrame(NSRect(origin: origin, size: size), on: panel, animate: animate)
            return
        }
        let bounds = screen.visibleFrame
        let anchor = draggedAnchor ?? NSPoint(x: bounds.maxX - 16, y: bounds.maxY - 16)
        position(panel, size: size, anchor: anchor, in: bounds, animate: animate)
    }

    private func position(_ panel: MeetingOverlayWindow, size: NSSize, anchor: NSPoint, in bounds: NSRect,
                          animate: Bool = false) {
        let maxX = max(bounds.minX, bounds.maxX - size.width)
        let maxY = max(bounds.minY, bounds.maxY - size.height)
        var frame = NSRect(x: min(max(anchor.x - size.width, bounds.minX), maxX),
                           y: min(max(anchor.y - size.height, bounds.minY), maxY),
                           width: size.width, height: size.height)
        let dictationFrame = DictationHUDController.frame(in: bounds)
        if frame.intersects(dictationFrame) {
            frame.origin.y = min(maxY, dictationFrame.maxY + 8)
        }
        setFrame(frame, on: panel, animate: animate)
    }

    private func setFrame(_ frame: NSRect, on panel: MeetingOverlayWindow, animate: Bool) {
        let isInterrupting = frameUpdate != nil
        guard panel.frame != frame || isInterrupting else {
            positionedOrigin = frame.origin
            return
        }
        let update = UUID()
        frameUpdate = update
        let shouldAnimate = animate && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate || isInterrupting {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = shouldAnimate ? 0.26 : 0
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self, weak panel] in
                Task { @MainActor in
                    guard let self, let panel, self.frameUpdate == update else { return }
                    self.positionedOrigin = panel.frame.origin
                    self.frameUpdate = nil
                }
            }
        } else {
            panel.setFrame(frame, display: true)
            positionedOrigin = panel.frame.origin
            frameUpdate = nil
        }
    }

    private func makePanel(size: NSSize, model: AppModel) -> MeetingOverlayWindow {
        let panel = MeetingOverlayWindow(contentRect: NSRect(origin: .zero, size: size),
                                         styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: MeetingOverlayView(model: model, presentation: presentation))
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        panel.delegate = self
        return panel
    }
}

@MainActor
private struct MeetingOverlayView: View {
    let model: AppModel
    let presentation: MeetingOverlayPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch presentation.mode {
            case .hidden:
                EmptyView()
            case .callPrompt:
                callPrompt
            case .recording, .recordingCountdown:
                recordingOverlay
            }
        }
        .allowsWindowActivationEvents()
    }

    private var callPrompt: some View {
        let shape = RoundedRectangle(cornerRadius: ListenTokens.overlayRadius, style: .continuous)
        let isPrivate = model.privacyMode
        return HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ListenTokens.recordCoral)
                .frame(width: 32, height: 32)
                .background(ListenTokens.recordCoralSoft,
                            in: RoundedRectangle(cornerRadius: ListenTokens.overlayActionRadius, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.promptTitle ?? "Call detected")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ListenTokens.inkPrimary)
                    .lineLimit(1)
                Text(model.prompt?.event != nil ? "Calendar meeting" : "Start transcribing this call")
                    .font(.caption)
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Task { await model.startMeeting(from: model.prompt?.event) }
            } label: {
                Group {
                    if isPrivate {
                        Label("Record", systemImage: "lock.fill")
                    } else {
                        Text("Record")
                    }
                }
                .modifier(OverlayActionLabel(ink: isPrivate ? ListenTokens.privacyIndigo : .white,
                                             fill: isPrivate ? ListenTokens.privacyFill : ListenTokens.recordCoral))
            }
            .accessibilityLabel(isPrivate ? "Record Private Meeting" : "Record")
            .disabled(!model.canStartRecording)
            Button {
                Task { await model.dismissPrompt() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .frame(width: 24, height: 24)
                    .background(ListenTokens.well.opacity(presentation.dismissHovered ? 1 : 0), in: Circle())
                    .contentShape(Circle())
            }
            .onHover { presentation.dismissHovered = $0 }
            .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                              opacityOnly: true), value: presentation.dismissHovered)
            .accessibilityLabel("Dismiss")
            .help("Dismiss")
            .disabled(model.changingRecording)
        }
        .buttonStyle(TactileButtonStyle(compact: true))
        .padding(ListenTokens.overlayInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(.clear)
                .contentShape(shape)
                .gesture(WindowDragGesture())
                .accessibilityHidden(true)
        }
        .modifier(ListenGlassSurface(shape: shape, isPrivate: isPrivate, material: .ultraThin))
        .animation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion), value: isPrivate)
    }

    private var recordingOverlay: some View {
        let showsCountdown = presentation.mode == .recordingCountdown
        let isPrivate = model.recordingPrivacyMode
        let pill = MeetingOverlayMode.recording.size(privacyMode: isPrivate)

        return ZStack(alignment: .topTrailing) {
            if showsCountdown {
                countdownRow
                    .padding(.top, pill.height)
                    .transition(.opacity)
            }
            recordingStatus
                .frame(width: pill.width, height: pill.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .clipped()
        .background {
            if showsCountdown {
                Color.clear.modifier(ListenGlassSurface(
                    shape: RoundedRectangle(cornerRadius: ListenTokens.overlayRadius, style: .continuous),
                    isPrivate: isPrivate, material: .ultraThin
                ))
            } else {
                let shape = Capsule(style: .continuous)
                Color.clear
                    .modifier(ListenGlassSurface(shape: shape, isPrivate: isPrivate, material: .ultraThin))
                    .overlay {
                        shape.strokeBorder(.white.opacity(presentation.recordingHovered ? 0.18 : 0), lineWidth: 1)
                    }
            }
        }
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                          opacityOnly: true), value: showsCountdown)
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                          opacityOnly: true), value: presentation.recordingHovered)
    }

    private var recordingStatus: some View {
        let elapsed = elapsedTimestamp(model.recordingElapsedSec)
        let isPrivate = model.recordingPrivacyMode
        return HStack(spacing: 6) {
            Group {
                if model.isPaused {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(ListenTokens.inkSecondary)
                        .accessibilityHidden(true)
                } else {
                    RecordingWaveform(model: model, compact: true)
                }
            }
            .frame(width: 18)
            if isPrivate {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(ListenTokens.privacyIndigo)
            }
            Text(elapsed)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(ListenTokens.inkPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(ListenMotion.animation(ListenMotion.timer, reduceMotion: reduceMotion), value: elapsed)
        }
        .scaleEffect(presentation.recordingHovered && presentation.mode == .recording && !reduceMotion ? 1.02 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            DragOrClickSurface(onClick: model.openActiveRecordingInWorkspace)
                .accessibilityHidden(true)
        }
        .onHover { presentation.recordingHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(isPrivate ? "Open private meeting notes" : "Open Listen notes")
        .accessibilityValue(Text(model.isPaused ? "Paused, \(elapsed)" : elapsed))
        .accessibilityAction { model.openActiveRecordingInWorkspace() }
        .help("Drag to move · Click to open Listen notes")
    }

    private var countdownRow: some View {
        HStack(spacing: 6) {
            if let countdown = model.callEndCountdown {
                Text("\(countdown.appName) ended · \(countdown.secondsRemaining)s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: model.keepRecordingAfterCallEnd) {
                Text("Keep")
                    .modifier(OverlayActionLabel(ink: ListenTokens.inkPrimary, fill: ListenTokens.well))
            }
            Button(action: model.stopNowAfterCallEnd) {
                Text("Stop")
                    .modifier(OverlayActionLabel(ink: .white, fill: ListenTokens.recordCoral))
            }
        }
        .buttonStyle(TactileButtonStyle(compact: true))
        .disabled(model.changingRecording || model.callEndCountdown == nil)
        .padding(.horizontal, ListenTokens.overlayInset)
        .frame(height: 32)
        .padding(.bottom, ListenTokens.overlayInset)
    }
}

private struct OverlayActionLabel: ViewModifier {
    let ink: Color
    let fill: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ListenTokens.overlayActionRadius, style: .continuous)
        return content
            .font(.caption.weight(.semibold))
            .foregroundStyle(ink)
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(fill, in: shape)
            .contentShape(shape)
    }
}

private struct DragOrClickSurface: NSViewRepresentable {
    let onClick: @MainActor () -> Void

    func makeNSView(context: Context) -> DragOrClickView {
        DragOrClickView(frame: .zero)
    }

    func updateNSView(_ view: DragOrClickView, context: Context) {
        view.onClick = onClick
    }
}

private final class DragOrClickView: NSView {
    var onClick: @MainActor () -> Void = {}

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = NSEvent.mouseLocation
        var acceptedEvent: NSEvent.EventType?
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
                           mode: .eventTracking) { trackedEvent, stop in
            guard let trackedEvent else {
                stop.pointee = true
                return
            }
            let location = window.convertPoint(toScreen: trackedEvent.locationInWindow)
            let moved = hypot(location.x - start.x, location.y - start.y) >= 4
            if trackedEvent.type == .leftMouseUp {
                if !moved { acceptedEvent = .leftMouseUp }
                stop.pointee = true
            } else if moved {
                acceptedEvent = .leftMouseDragged
                stop.pointee = true
            }
        }

        if acceptedEvent == .leftMouseDragged {
            window.performDrag(with: event)
        } else if acceptedEvent == .leftMouseUp {
            onClick()
        }
    }
}
