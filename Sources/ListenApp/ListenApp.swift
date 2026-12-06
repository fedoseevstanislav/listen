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
                .onAppear { appDelegate.model = model }
        }
        .defaultSize(width: 1_040, height: 680)
        .defaultLaunchBehavior(.presented)

        MenuBarExtra {
            ListenMenu(model: model)
        } label: {
            Image(systemName: menuIcon)
                .accessibilityLabel(model.dictationStatus ?? (model.isPaused ? "Listen recording paused" : model.isRecording ? "Listen is recording" : "Listen"))
                .help("Open Listen recording and dictation controls")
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

@MainActor
private final class ListenAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var quitRequest: UUID?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Recording and dictation controls remain available after closing the workspace.
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard quitRequest == nil else { return .terminateLater }
        guard let model else { return .terminateNow }
        model.beginQuitting()
        guard model.hasDirtyNotes else { return .terminateNow }

        let request = UUID()
        quitRequest = request
        Task {
            do {
                try await model.flushDirtyNotes()
                finishQuit(sender, request: request)
            } catch {
                finishQuit(sender, request: request, error: "Listen could not save your notes before quitting.")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.finishQuit(sender, request: request, error: "Listen is still saving your notes. Try quitting again.")
        }
        return .terminateLater
    }

    private func finishQuit(_ sender: NSApplication, request: UUID, error: String? = nil) {
        guard quitRequest == request else { return }
        quitRequest = nil
        if let error { model?.cancelQuitting(message: error) }
        sender.reply(toApplicationShouldTerminate: error == nil)
    }
}

private struct ListenMenu: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let title = model.promptTitle {
            Text(title)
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
        Button(model.dictationState == .listening ? "Stop Dictation" : "Start Dictation") {
            model.toggleDictationFromMenu()
        }
        .disabled(!model.canToggleDictationFromMenu)
        .help(dictationHelp)
        if model.isRecording {
            if model.recordingMeetingID != nil {
                Button(model.isPaused ? "Resume Recording" : "Pause Recording") {
                    Task {
                        if model.isPaused { await model.resumeRecording() }
                        else { await model.pauseRecording() }
                    }
                }
                .disabled(model.changingRecording)
                .help(model.changingRecording ? "Wait for the recording change to finish"
                      : model.isPaused ? "Resume recording in this meeting" : "Pause capture without ending the meeting")
            }
            Button("Stop Recording") {
                Task {
                    await model.stop()
                    if model.error != nil { openWorkspace() }
                }
            }
            .disabled(model.changingRecording)
            .help(model.stopRecordingHelp)
        } else {
            Button("Start Recording") {
                Task {
                    await model.start(privacy: model.privacyMode)
                    if model.error != nil { openWorkspace() }
                }
            }
            .disabled(!model.canStartRecording)
            .help(model.startRecordingHelp)
        }
        Toggle("Privacy Mode", isOn: $model.privacyMode)
            .disabled(model.isRecording || model.changingRecording)
            .help(model.privacyModeHelp)
        Divider()
        Button("Open Listen", action: openWorkspace)
            .help("Open the Listen workspace")
        SettingsLink()
            .help("Open Listen Settings")
        Button("Quit") { NSApp.terminate(nil) }
            .help("Quit Listen")
    }

    private var dictationHelp: String {
        if model.dictationState == .transcribing { return "Wait for Listen to finish transcribing" }
        if !model.canToggleDictationFromMenu { return "Dictation is unavailable right now" }
        return model.dictationState == .listening ? "Stop listening and transcribe your dictation" : "Start listening for dictation"
    }

    private func openWorkspace() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "workspace")
    }
}
