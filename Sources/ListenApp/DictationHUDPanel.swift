import AppKit
import ListenCore
import SwiftUI

@MainActor
private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class DictationHUDState: ObservableObject {
    @Published var state: DictationController.State = .idle
    @Published var level = 0.0
    @Published var waveformLevels: [Double] = Array(repeating: 0, count: 5)
    @Published var privacyMode = false
}

@MainActor
final class DictationHUDController {
    private let model = DictationHUDState()
    private var smoothedLevel = 0.0
    private var recentLevels = [0.0, 0.0, 0.0]
    private var panel: NonActivatingHUDPanel?
    private var dismissTask: Task<Void, Never>?
    private let size = NSSize(width: 400, height: 70)

    deinit {
        dismissTask?.cancel()
        if let panel { Task { @MainActor in panel.orderOut(nil) } }
    }

    func update(state: DictationController.State, level: Double, privacyMode: Bool,
                onErrorDismissed: (@MainActor (String) -> Void)? = nil) {
        guard state != .idle else {
            hide()
            return
        }
        let sample = level.isNaN ? 0 : min(max(level, 0), 1)
        if state == .listening {
            let alpha = sample > smoothedLevel ? 0.55 : 0.25
            smoothedLevel = smoothedLevel * (1 - alpha) + sample * alpha
            if smoothedLevel < 0.015 { smoothedLevel = 0 }
            recentLevels = [smoothedLevel, recentLevels[0], recentLevels[1]]
            model.level = smoothedLevel
            model.waveformLevels = [
                recentLevels[2] * 0.50,
                recentLevels[1] * 0.82,
                recentLevels[0],
                recentLevels[1] * 0.82,
                recentLevels[2] * 0.50,
            ]
        } else {
            smoothedLevel = 0
            recentLevels = [0, 0, 0]
            model.level = 0
            model.waveformLevels = Array(repeating: 0, count: 5)
        }
        if model.privacyMode != privacyMode { model.privacyMode = privacyMode }
        guard model.state != state else { return }

        dismissTask?.cancel()
        dismissTask = nil
        model.state = state
        show()
        if case .error(let message) = state {
            dismissTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(3_500)) } catch { return }
                guard let self, model.state == state else { return }
                hide()
                onErrorDismissed?(message)
            }
        }
    }

    func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
        smoothedLevel = 0
        recentLevels = [0, 0, 0]
        model.state = .idle
        model.level = 0
        model.waveformLevels = Array(repeating: 0, count: 5)
    }

    private func show() {
        let panel: NonActivatingHUDPanel
        if let existing = self.panel {
            panel = existing
        } else {
            panel = NonActivatingHUDPanel(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.borderless, .nonactivatingPanel],
                                          backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = true
            panel.isMovable = false
            panel.contentView = NSHostingView(rootView: DictationHUDView(model: model).frame(
                width: size.width, height: size.height, alignment: .bottom
            ))
            self.panel = panel
        }

        if !panel.isVisible,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 48))
        }
        panel.orderFrontRegardless()
    }
}

private struct DictationHUDView: View {
    @ObservedObject var model: DictationHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if model.state != .idle {
            HStack(spacing: 8) {
                switch model.state {
                case .idle:
                    EmptyView()
                case .listening:
                    waveform.accessibilityHidden(true)
                    Text("Listening")
                    if model.privacyMode {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                            .accessibilityLabel("Privacy Mode")
                    }
                case .transcribing:
                    ProgressView().controlSize(.small)
                        .accessibilityHidden(true)
                    Text("Transcribing…")
                case .error(let message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .accessibilityHidden(true)
                    Text(message)
                        .lineLimit(2)
                        .frame(maxWidth: 340, alignment: .leading)
                }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.84), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .combine)
        }
    }

    private var waveform: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(.red)
                .frame(width: 6, height: 6)
            HStack(spacing: 2.5) {
                ForEach(model.waveformLevels.indices, id: \.self) { index in
                    let sample = reduceMotion ? model.level * [0.50, 0.82, 1.0, 0.82, 0.50][index] : model.waveformLevels[index]
                    Capsule()
                        .fill(.white.opacity(0.88))
                        .frame(width: 2.5, height: sample < 0.02 ? 3 : 3 + pow(sample, 0.72) * 14)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: model.waveformLevels)
            .frame(height: 17)
        }
    }
}
