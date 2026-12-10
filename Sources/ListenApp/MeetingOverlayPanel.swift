import AppKit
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
        case .callPrompt: NSSize(width: 304, height: 58)
        case .recording: NSSize(width: privacyMode ? 112 : 92, height: 30)
        case .recordingCountdown: NSSize(width: 268, height: 64)
        }
    }
}

@MainActor
private final class MeetingOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MeetingOverlayController: NSObject, NSWindowDelegate {
    private var panel: MeetingOverlayWindow?
    private var mode: MeetingOverlayMode = .hidden
    private var draggedAnchor: NSPoint?
    private var positionedOrigin: NSPoint?
    private var positioning = false

    func sync(with model: AppModel) {
        let next = MeetingOverlayMode(model: model)
        guard next != mode else { return }
        guard next != .hidden else {
            hide()
            return
        }

        let privacyMode = model.recordingPrivacyMode
        let size = next.size(privacyMode: privacyMode)
        let panel = self.panel ?? makePanel(size: size)
        self.panel = panel
        mode = next
        let hostingView = NSHostingView(rootView: MeetingOverlayView(model: model, mode: next, privacyMode: privacyMode))
        hostingView.sizingOptions = []
        panel.contentView = hostingView

        position(panel, size: size)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        mode = .hidden
        panel?.delegate = nil
        panel?.close()
        panel?.contentView = nil
        panel = nil
        positionedOrigin = nil
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel, panel.isVisible, !positioning, panel.frame.origin != positionedOrigin,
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

    private func position(_ panel: MeetingOverlayWindow, size: NSSize) {
        let anchorScreen = draggedAnchor.flatMap { anchor in
            screen(at: NSPoint(x: anchor.x - 1, y: anchor.y - 1))
        }
        let currentScreen = panel.isVisible ? panel.screen : nil
        guard let screen = currentScreen ?? anchorScreen ?? activeScreen else {
            setFrame(NSRect(origin: panel.frame.origin, size: size), on: panel)
            return
        }
        let bounds = screen.visibleFrame
        let anchor = draggedAnchor ?? NSPoint(x: bounds.maxX - 16, y: bounds.maxY - 16)
        position(panel, size: size, anchor: anchor, in: bounds)
    }

    private func position(_ panel: MeetingOverlayWindow, size: NSSize, anchor: NSPoint, in bounds: NSRect) {
        let maxX = max(bounds.minX, bounds.maxX - size.width)
        let maxY = max(bounds.minY, bounds.maxY - size.height)
        var frame = NSRect(x: min(max(anchor.x - size.width, bounds.minX), maxX),
                           y: min(max(anchor.y - size.height, bounds.minY), maxY),
                           width: size.width, height: size.height)
        let dictationFrame = DictationHUDController.frame(in: bounds)
        if frame.intersects(dictationFrame) {
            frame.origin.y = min(maxY, dictationFrame.maxY + 8)
        }
        setFrame(frame, on: panel)
    }

    private func setFrame(_ frame: NSRect, on panel: MeetingOverlayWindow) {
        guard panel.frame != frame else {
            positionedOrigin = frame.origin
            return
        }
        positioning = true
        defer { positioning = false }
        panel.setFrame(frame, display: true)
        positionedOrigin = panel.frame.origin
    }

    private func makePanel(size: NSSize) -> MeetingOverlayWindow {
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
        panel.delegate = self
        return panel
    }
}

@MainActor
struct MeetingOverlayView: View {
    @ObservedObject var model: AppModel
    let mode: MeetingOverlayMode
    let privacyMode: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    var body: some View {
        if #available(macOS 15, *) {
            overlayContent.allowsWindowActivationEvents()
        } else {
            overlayContent
        }
    }

    private var overlayContent: some View {
        Group {
            switch mode {
            case .hidden:
                EmptyView()
            case .callPrompt:
                callPrompt
            case .recording:
                recordingCapsule
            case .recordingCountdown:
                recordingCountdown
            }
        }
        .frame(width: mode.size(privacyMode: privacyMode).width, height: mode.size(privacyMode: privacyMode).height)
    }

    private var callPrompt: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.promptTitle ?? "Call detected")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(model.prompt?.event != nil ? "Calendar meeting" : "Start transcribing this call")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Task { await model.startMeeting(from: model.prompt?.event) }
            } label: {
                if model.privacyMode {
                    Label("Record", systemImage: "lock.fill")
                        .accessibilityLabel("Record Private Meeting")
                } else {
                    Text("Record")
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Color.primary)
            .disabled(!model.canStartRecording)
            Button {
                Task { await model.dismissPrompt() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .help("Dismiss")
            .disabled(model.changingRecording)
        }
        .padding(.horizontal, 12)
        .frame(height: mode.size(privacyMode: privacyMode).height)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14)
            if #available(macOS 15, *) {
                surface(shape).gesture(WindowDragGesture())
            } else {
                surface(shape)
            }
        }
    }

    private var recordingCapsule: some View {
        recordingStatus
            .background { surface(Capsule()) }
            .opacity(0.86)
    }

    private var recordingStatus: some View {
        let elapsed = elapsedTimestamp(model.recordingElapsedSec)
        return HStack(spacing: 6) {
            Group {
                if model.isPaused {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary.opacity(0.75))
                } else {
                    waveform
                }
            }
            .frame(width: 18)
            if privacyMode {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(ListenTokens.privacyIndigo)
            }
            Text(elapsed)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
        .frame(height: MeetingOverlayMode.recording.size(privacyMode: privacyMode).height)
        .overlay {
            DragOrClickSurface(onClick: model.openActiveRecordingInWorkspace)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(privacyMode ? "Open private meeting notes" : "Open Listen notes")
        .accessibilityValue(Text(model.isPaused ? "Paused, \(elapsed)" : elapsed))
        .accessibilityAction { model.openActiveRecordingInWorkspace() }
        .help("Drag to move · Click to open Listen notes")
    }

    private var waveform: some View {
        let bars = model.recordingWaveformLevels
        let samples = Array(bars.count >= 7 ? bars[1...5] : bars.prefix(5))
        return HStack(spacing: 2) {
            ForEach(0..<5) { index in
                let sample = !reduceMotion && index < samples.count ? samples[index] : 0
                let active = sample >= 0.02
                Capsule()
                    .fill(Color.secondary.opacity(active ? 0.65 : 0.32))
                    .frame(width: 2, height: active ? 2 + 12 * sample : 2)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: samples)
        .frame(height: 14)
    }

    private var recordingCountdown: some View {
        VStack(spacing: 0) {
            recordingStatus
            countdownRow
        }
        .background { surface(RoundedRectangle(cornerRadius: 14)) }
    }

    private var countdownRow: some View {
        HStack(spacing: 6) {
            if let countdown = model.callEndCountdown {
                Text("\(countdown.appName) ended · \(countdown.secondsRemaining)s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("Keep", action: model.keepRecordingAfterCallEnd)
            Button("Stop", action: model.stopNowAfterCallEnd)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(Color.primary)
        .controlSize(.small)
        .disabled(model.changingRecording || model.callEndCountdown == nil)
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    private func surface<S: InsettableShape>(_ shape: S) -> some View {
        shape.fill(.ultraThinMaterial)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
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
