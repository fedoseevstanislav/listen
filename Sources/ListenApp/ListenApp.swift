import AppKit
import SwiftUI

@main
@MainActor
struct ListenApp: App {
    @NSApplicationDelegateAdaptor(ListenAppDelegate.self) private var appDelegate
    private let model: AppModel

    init() {
        let model = AppModel()
        self.model = model
        Task { await model.startup() }
    }

    var body: some Scene {
        Window("Listen", id: "workspace") {
            WorkspaceView(model: model)
        }
        .defaultSize(width: 1_040, height: 680)
        .defaultLaunchBehavior(.presented)

        MenuBarExtra {
            ListenMenu(model: model)
        } label: {
            Image(systemName: menuIcon)
                .accessibilityLabel(model.dictationStatus ?? (model.isPaused ? "Listen recording paused" : model.isRecording ? "Listen is recording" : "Listen"))
        }

        Settings {
            SettingsView(model: model)
        }
    }

    private var menuIcon: String {
        switch model.dictationState {
        case .listening: return "mic.circle.fill"
        case .transcribing: return "ellipsis.circle.fill"
        default:
            if model.isPaused { return "pause.circle.fill" }
            return model.isRecording ? "record.circle.fill" : "waveform.circle"
        }
    }
}

private final class ListenAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Recording and dictation controls remain available after closing the workspace.
        false
    }
}

private struct ListenMenu: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let prompt = model.prompt {
            Text(prompt.title)
        } else if let event = model.nextEvent {
            Text("\(event.title) · \(event.startsAt.formatted(date: .omitted, time: .shortened))")
        }
        if model.settings.dictationHotkeyEnabled {
            let status = model.dictationStatus ?? model.dictationError ?? model.hotkeyError ?? "Ready"
            let title = "Dictation: \(model.settings.dictationShortcut.displayName) — \(status)"
            if model.dictationError != nil || model.hotkeyError != nil {
                Label(title, systemImage: "exclamationmark.triangle")
            } else {
                Text(title).foregroundStyle(.secondary)
            }
        }
        if model.isRecording {
            if model.recordingMeetingID != nil {
                Button(model.isPaused ? "Resume Recording" : "Pause Recording") {
                    Task {
                        if model.isPaused { await model.resumeRecording() }
                        else { await model.pauseRecording() }
                    }
                }
                .disabled(model.changingRecording)
            }
            Button("Stop Recording") {
                Task {
                    await model.stop()
                    if model.error != nil { openWorkspace() }
                }
            }
            .disabled(model.changingRecording)
        } else {
            Button("Start Recording") {
                Task {
                    await model.start(privacy: model.privacyMode)
                    if model.error != nil { openWorkspace() }
                }
            }
            .disabled(model.changingRecording)
        }
        Toggle("Privacy Mode", isOn: $model.privacyMode)
            .disabled(model.isRecording || model.changingRecording)
        Divider()
        Button("Open Listen", action: openWorkspace)
        SettingsLink()
        Button("Quit") { NSApp.terminate(nil) }
    }

    private func openWorkspace() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "workspace")
    }
}
