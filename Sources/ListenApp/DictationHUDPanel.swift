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
    @Published var currentLevel = 0.0
    @Published var waveformLevels: [Double] = Array(repeating: 0, count: 9)
    @Published var privacyMode = false
}

@MainActor
final class DictationHUDController {
    private let model = DictationHUDState()
    private var waveMeter = VoiceWaveMeter(barCount: 9)
    private var panel: NonActivatingHUDPanel?
    private var dismissTask: Task<Void, Never>?
    private static let size = NSSize(width: 400, height: 70)

    static func frame(in visibleFrame: NSRect) -> NSRect {
        NSRect(x: visibleFrame.midX - size.width / 2, y: visibleFrame.minY + 48,
               width: size.width, height: size.height)
    }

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
        if state == .listening {
            model.waveformLevels = waveMeter.push(meterLevel: level)
            model.currentLevel = waveMeter.currentLevel
        } else {
            resetWaveform()
        }
        setPrivacyMode(privacyMode)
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

    func setPrivacyMode(_ enabled: Bool) {
        if model.privacyMode != enabled { model.privacyMode = enabled }
    }

    func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
        model.state = .idle
        resetWaveform()
    }

    private func resetWaveform() {
        waveMeter.reset()
        model.currentLevel = 0
        model.waveformLevels = waveMeter.bars
    }

    private func show() {
        let panel: NonActivatingHUDPanel
        if let existing = self.panel {
            panel = existing
        } else {
            let size = Self.size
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
            panel.setFrameOrigin(Self.frame(in: screen.visibleFrame).origin)
        }
        panel.orderFrontRegardless()
    }
}

private struct DictationHUDView: View {
    @ObservedObject var model: DictationHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let edgeTaper = [0.65, 0.88, 1.0, 1.0, 1.0, 1.0, 1.0, 0.88, 0.65]
    private static let staticWeights = [0.35, 0.55, 0.78, 0.92, 1.0, 0.92, 0.78, 0.55, 0.35]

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
                    let rawSample = reduceMotion ? model.currentLevel * Self.staticWeights[index]
                        : model.waveformLevels[index] * Self.edgeTaper[index]
                    let active = rawSample >= 0.02
                    Capsule()
                        .fill(.white.opacity(active ? 0.92 : 0.40))
                        .frame(width: 2.5, height: active ? 3 + 14 * rawSample : 3)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.085), value: model.waveformLevels)
            .frame(height: 17)
        }
    }
}
