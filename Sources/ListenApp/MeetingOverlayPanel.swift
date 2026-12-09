import AppKit
import Observation
import SwiftUI

enum MeetingOverlayMode: Equatable {
    case hidden, callPrompt, recording, recordingCountdown

    @MainActor
    init(model: AppModel) {
        if model.isQuitting {
            self = .hidden
        } else if model.isRecording, model.settings.showFloatingRecordingWidget,
                  !model.recordingWidgetHiddenForCurrentMeeting {
            self = model.callEndCountdown == nil ? .recording : .recordingCountdown
        } else if !model.isRecording, model.prompt != nil, model.settings.showFloatingCallPrompt {
            self = .callPrompt
        } else {
            self = .hidden
        }
    }

    var size: NSSize {
        switch self {
        case .hidden: .zero
        case .callPrompt: NSSize(width: 304, height: 58)
        case .recording: NSSize(width: 144, height: 32)
        case .recordingCountdown: NSSize(width: 288, height: 68)
        }
    }
}

@MainActor @Observable
final class MeetingOverlayHoverState {
    var isHovered = false
}

@MainActor
private final class MeetingOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MeetingOverlayController: NSObject, NSWindowDelegate {
    let hoverState = MeetingOverlayHoverState()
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

        let panel = self.panel ?? makePanel(size: next.size)
        self.panel = panel
        hoverState.isHovered = false
        mode = next
        let hostingView = NSHostingView(rootView: MeetingOverlayView(model: model, mode: next, hover: hoverState))
        hostingView.sizingOptions = []
        panel.contentView = hostingView

        let anchorScreen = draggedAnchor.flatMap { anchor in
            screen(at: NSPoint(x: anchor.x - 1, y: anchor.y - 1))
        }
        let currentScreen = panel.isVisible ? panel.screen : nil
        if let screen = currentScreen ?? anchorScreen ?? activeScreen {
            let visibleFrame = screen.visibleFrame
            let anchor = draggedAnchor ?? NSPoint(x: visibleFrame.maxX - 16, y: visibleFrame.maxY - 16)
            position(panel, size: next.size, anchor: anchor, in: visibleFrame)
        } else {
            panel.setContentSize(next.size)
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        hoverState.isHovered = false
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
        positioning = true
        defer { positioning = false }
        if panel.frame != frame { panel.setFrame(frame, display: true) }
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
    let hover: MeetingOverlayHoverState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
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
        .frame(width: mode.size.width, height: mode.size.height)
        .allowsWindowActivationEvents()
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
            Button("Record") {
                Task { await model.startMeeting(from: model.prompt?.event) }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Color.primary)
            .disabled(!model.canStartRecording)
            IconButton(symbol: "xmark", title: "Dismiss") {
                Task { await model.dismissPrompt() }
            }
            .disabled(model.changingRecording)
        }
        .padding(.horizontal, 12)
        .frame(height: mode.size.height)
        .background { surface(RoundedRectangle(cornerRadius: 14)) }
    }

    private var recordingCapsule: some View {
        let isHovered = hover.isHovered
        return ZStack {
            recordingStatusButton
                .opacity(isHovered ? 0 : 1)
                .allowsHitTesting(!isHovered)
                .accessibilityHidden(isHovered)
            recordingControls
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .accessibilityHidden(!isHovered)
        }
        .frame(width: mode.size.width, height: mode.size.height)
        .background { surface(Capsule()) }
        .contentShape(Capsule())
        .opacity(isHovered ? 1 : 0.86)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isHovered)
        .onHover { hover.isHovered = $0 }
    }

    private var recordingStatusButton: some View {
        let elapsed = elapsedTimestamp(model.recordingElapsedSec)
        return Button(action: model.openActiveRecordingInWorkspace) {
            HStack(spacing: 6) {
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
                .accessibilityHidden(true)
                Text(elapsed)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open Listen notes")
        .accessibilityValue(Text(model.isPaused ? "Paused, \(elapsed)" : elapsed))
        .help("Open Listen notes")
    }

    private var recordingControls: some View {
        HStack(spacing: 8) {
            IconButton(symbol: "doc.text", title: "Open Listen notes", action: model.openActiveRecordingInWorkspace)
            IconButton(symbol: model.isPaused ? "play.fill" : "pause.fill",
                       title: model.isPaused ? "Resume recording" : "Pause recording") {
                Task { await model.toggleRecordingPause() }
            }
            .disabled(!model.canToggleRecordingPause)
            IconButton(symbol: "stop.fill", title: "Stop recording") {
                Task {
                    guard model.isRecording else { return }
                    await model.toggleRecording()
                }
            }
            .disabled(model.changingRecording)
            IconButton(symbol: "xmark", title: "Hide recording widget for this meeting",
                       action: model.hideRecordingWidgetForCurrentMeeting)
        }
    }

    private var waveform: some View {
        let bars = model.recordingWaveformLevels
        let samples = Array(bars.count >= 7 ? bars[1...5] : bars.prefix(5))
        return HStack(spacing: 2) {
            ForEach(0..<5) { index in
                let sample = !reduceMotion && index < samples.count ? samples[index] : 0
                let active = sample >= 0.02
                Capsule()
                    .fill(active ? Color(nsColor: .systemGreen).opacity(0.72) : Color.secondary.opacity(0.32))
                    .frame(width: 2, height: active ? 2 + 12 * sample : 2)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: samples)
        .frame(height: 14)
    }

    private var recordingCountdown: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                recordingStatusButton
                Spacer(minLength: 0)
                recordingControls
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 0.5)
                    .padding(.horizontal, 12)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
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
        .frame(height: 36)
    }

    private struct IconButton: View {
        @Environment(\.isEnabled) private var isEnabled
        let symbol: String
        let title: String
        let action: @MainActor () -> Void

        var body: some View {
            Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isEnabled ? Color.primary.opacity(0.78) : Color.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title))
            .help(title)
        }
    }

    private func surface<S: InsettableShape>(_ shape: S) -> some View {
        shape.fill(.ultraThinMaterial)
            .gesture(WindowDragGesture())
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }
}
