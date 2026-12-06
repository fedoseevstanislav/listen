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
    @Published var privacyMode = false
}

@MainActor
final class DictationHUDController {
    private let model = DictationHUDState()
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
        if model.level != level { model.level = level }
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
        model.state = .idle
        model.level = 0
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
                    TimelineView(.animation(minimumInterval: 1.0 / 15, paused: reduceMotion)) { context in
                        waveform(at: reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate)
                    }
                    .accessibilityHidden(true)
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

    private func waveform(at time: TimeInterval) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(.red)
                .frame(width: 6, height: 6)
                .opacity(0.8 + 0.2 * cos(time * 5))
            HStack(spacing: 2) {
                ForEach(0..<5) { index in
                    let phase = 0.5 + 0.5 * sin(time * 9 + Double(index) * 1.4)
                    Capsule()
                        .fill(.white.opacity(0.85))
                        .frame(width: 2.5, height: 3 + phase * 2 + model.level * (5 + phase * 7))
                }
            }
            .frame(height: 17)
        }
    }
}
