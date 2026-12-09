import AppKit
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
        case .callPrompt: NSSize(width: 316, height: 62)
        case .recording: NSSize(width: 284, height: 40)
        case .recordingCountdown: NSSize(width: 308, height: 76)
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

        let panel = self.panel ?? makePanel(size: next.size)
        self.panel = panel
        mode = next
        let hostingView = NSHostingView(rootView: MeetingOverlayView(model: model, mode: next))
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch mode {
            case .hidden:
                EmptyView()
            case .callPrompt:
                callPrompt
            case .recording:
                recordingRow.background { surface(Capsule()) }
            case .recordingCountdown:
                VStack(spacing: 0) {
                    recordingRow
                    Rectangle()
                        .fill(Color.primary.opacity(0.15))
                        .frame(height: 0.5)
                        .padding(.horizontal, 12)
                        .accessibilityHidden(true)
                    countdownRow
                }
                .background { surface(RoundedRectangle(cornerRadius: 16)) }
            }
        }
        .frame(width: mode.size.width, height: mode.size.height)
        .allowsWindowActivationEvents()
    }

    private var callPrompt: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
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
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .disabled(!model.canStartRecording)
            iconButton("xmark", title: "Dismiss") {
                Task { await model.dismissPrompt() }
            }
            .disabled(model.changingRecording)
        }
        .padding(.horizontal, 12)
        .frame(height: mode.size.height)
        .background { surface(RoundedRectangle(cornerRadius: 14)) }
    }

    private var recordingRow: some View {
        HStack(spacing: 5) {
            Button(action: model.openActiveRecordingInWorkspace) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isPaused ? Color.orange : Color.red)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    waveform
                        .accessibilityHidden(true)
                    Text(elapsedTimestamp(model.recordingElapsedSec))
                        .font(.callout.weight(.medium).monospacedDigit())
                        .fixedSize()
                    if model.isPaused {
                        Text("Paused")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.12), in: Capsule())
                            .fixedSize()
                    }
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Listen notes")
            Spacer(minLength: 2)
            Rectangle()
                .fill(Color.primary.opacity(0.15))
                .frame(width: 0.5, height: 16)
                .accessibilityHidden(true)
            iconButton("doc.text", title: "Open Listen notes", action: model.openActiveRecordingInWorkspace)
            iconButton(model.isPaused ? "play.fill" : "pause.fill",
                       title: model.isPaused ? "Resume recording" : "Pause recording") {
                Task { await model.toggleRecordingPause() }
            }
            .disabled(!model.canToggleRecordingPause)
            iconButton("stop.fill", title: "Stop recording", destructive: true) {
                Task {
                    guard model.isRecording else { return }
                    await model.toggleRecording()
                }
            }
            .disabled(model.changingRecording)
            iconButton("xmark", title: "Hide recording widget for this meeting",
                       action: model.hideRecordingWidgetForCurrentMeeting)
        }
        .padding(.horizontal, 12)
        .frame(height: MeetingOverlayMode.recording.size.height)
    }

    private var waveform: some View {
        let bars = model.recordingWaveformLevels
        let samples = Array(bars.count >= 7 ? bars[1...5] : bars.prefix(5))
        return HStack(spacing: 2) {
            ForEach(0..<5) { index in
                let sample = !model.isPaused && !reduceMotion && index < samples.count ? samples[index] : 0
                let active = sample >= 0.02
                Capsule()
                    .fill(Color.primary.opacity(active ? 0.75 : 0.35))
                    .frame(width: 2, height: active ? 2 + 12 * sample : 2)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: samples)
        .frame(height: 14)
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
            Button("Stop", role: .destructive, action: model.stopNowAfterCallEnd)
                .foregroundStyle(.red)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(model.changingRecording || model.callEndCountdown == nil)
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
    }

    private func iconButton(_ symbol: String, title: String, destructive: Bool = false,
                            action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(destructive ? Color.red : Color.secondary)
                .frame(width: 22, height: 22)
                .background(destructive ? Color.red.opacity(0.13) : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .help(title)
    }

    private func surface<S: InsettableShape>(_ shape: S) -> some View {
        shape.fill(.ultraThinMaterial)
            .gesture(WindowDragGesture())
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }
}
