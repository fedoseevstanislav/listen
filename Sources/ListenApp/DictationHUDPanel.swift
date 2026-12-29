import AppKit
import ListenCore
import Observation
import SwiftUI

@MainActor
private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor @Observable
private final class DictationHUDState {
    var state: DictationController.State = .idle
    var currentLevel = 0.0
    var waveformLevels: [Double] = Array(repeating: 0, count: 9)
    var privacyMode = false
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
        if model.privacyMode != enabled {
            model.privacyMode = enabled
            invalidateShadow()
        }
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
            panel.contentView = NSHostingView(rootView: DictationHUDView(model: model, onSizeChange: { [weak self] in
                self?.invalidateShadow()
            }).frame(
                width: size.width, height: size.height, alignment: .bottom
            ))
            self.panel = panel
        }

        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        panel.appearance = AppAppearance.dark.nsAppearanceName(highContrast: highContrast)
            .flatMap(NSAppearance.init(named:))

        if !panel.isVisible,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            panel.setFrameOrigin(Self.frame(in: screen.visibleFrame).origin)
        }
        panel.orderFrontRegardless()
        invalidateShadow()
    }

    private func invalidateShadow() {
        guard let panel else { return }
        panel.invalidateShadow()
        DispatchQueue.main.async { [weak panel] in
            panel?.invalidateShadow()
        }
    }
}

private struct DictationHUDView: View {
    let model: DictationHUDState
    var onSizeChange: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let ivory = Color(red: 0.99, green: 0.97, blue: 0.92)

    var body: some View {
        let shape = Capsule(style: .continuous)
        if model.state != .idle {
            HStack(spacing: 8) {
                switch model.state {
                case .idle:
                    EmptyView()
                case .listening:
                    HStack(spacing: 8) {
                        BreathingRecordingDot(diameter: 6)
                            .accessibilityHidden(true)
                        DictationHUDWaveformView(model: model, ivory: Self.ivory)
                            .accessibilityHidden(true)
                        Text("Listening")
                    }
                    .transition(.opacity)
                case .transcribing:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                            .accessibilityHidden(true)
                        Text("Transcribing…")
                    }
                    .transition(.opacity)
                case .error(let message):
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ListenTokens.statusWarn)
                            .accessibilityHidden(true)
                        Text(message)
                            .lineLimit(2)
                    }
                    .transition(.opacity)
                }
                if model.privacyMode {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ListenTokens.privacyIndigo)
                        .accessibilityLabel("Privacy Mode")
                        .transition(.opacity)
                }
            }
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(Self.ivory)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 38)
            .modifier(ListenGlassSurface(shape: shape, isPrivate: model.privacyMode, smoked: true,
                                         showsShadow: false))
            .clipShape(shape)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in onSizeChange() }
            .padding(.horizontal, 8)
            .animation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion), value: model.state)
            .animation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion), value: model.privacyMode)
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .combine)
        }
    }

}

private struct DictationHUDWaveformView: View {
    let model: DictationHUDState
    let ivory: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let edgeTaper = [0.65, 0.88, 1.0, 1.0, 1.0, 1.0, 1.0, 0.88, 0.65]
    private static let staticWeights = [0.35, 0.55, 0.78, 0.92, 1.0, 0.92, 0.78, 0.55, 0.35]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(model.waveformLevels.indices, id: \.self) { index in
                let sample = reduceMotion ? model.currentLevel * Self.staticWeights[index]
                    : model.waveformLevels[index] * Self.edgeTaper[index]
                Capsule(style: .continuous)
                    .fill(ivory.opacity(sample >= 0.02 ? 0.92 : 0.40))
                    .frame(width: 2.5, height: 3 + 14 * sample)
            }
        }
        .animation(ListenMotion.animation(ListenMotion.meter, reduceMotion: reduceMotion), value: model.waveformLevels)
        .frame(height: 17)
    }
}
