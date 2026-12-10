import AppKit
import ListenCore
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
                .frame(minWidth: 620, minHeight: 488)
                .onAppear { appDelegate.model = model }
        }
        .defaultSize(width: 1_040, height: 680)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Meeting") {
                Button(model.isRecording ? "Stop Recording" : "Start Recording") {
                    Task { await model.toggleRecording() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!model.canToggleRecording)

                Button(model.isPaused ? "Resume Recording" : "Pause Recording") {
                    Task { await model.toggleRecordingPause() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!model.canToggleRecordingPause)

                Button("Toggle Privacy Mode", action: model.togglePrivacyMode)
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(!model.canTogglePrivacyMode)

                Divider()
                Button("Enhance Notes") {
                    guard let document = model.currentDocument else { return }
                    Task { await model.enhance(document) }
                }
                .keyboardShortcut("e")
                .disabled(!(model.currentDocument.map { model.canEnhance($0) } ?? false))
            }
            CommandGroup(after: .pasteboard) {
                Button("Copy Notes") {
                    if let document = model.currentDocument { model.copyNotes(in: document) }
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(model.currentDocument.map { $0.notes.isEmpty || $0.copiedNotes } ?? true)

                Button("Copy Transcript") {
                    if let document = model.currentDocument { model.copyTranscript(in: document) }
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(model.currentDocument.map { $0.paragraphs.isEmpty || $0.copiedTranscript } ?? true)
            }
            CommandGroup(after: .toolbar) {
                Button(model.showInspector ? "Hide Inspector" : "Show Inspector", action: model.toggleInspector)
                .keyboardShortcut("\\")
                .disabled(model.currentDocument == nil)

                Button("Show Chat", action: model.showChatInspector)
                .keyboardShortcut("j")
                .disabled(model.currentDocument == nil)
            }
        }

        MenuBarExtra {
            ListenMenu(model: model)
        } label: {
            menuLabel
                .help("Open Listen recording and dictation controls")
        }

        Settings {
            SettingsView(model: model)
        }
    }

    private var menuLabel: some View {
        let activelyRecording = model.recordingMeetingID != nil && !model.isPaused
        let elapsed = elapsedTimestamp(model.recordingElapsedSec)
        let privateRecording = model.recordingPrivacyMode
        let pausedStatus = privateRecording ? "Listen private recording paused" : "Listen recording paused"
        let accessibilityLabel = activelyRecording
            ? (privateRecording ? "Listen is recording privately, \(elapsed)" : "Listen is recording, \(elapsed)")
            : model.dictationStatus ?? (model.isPaused ? pausedStatus : "Listen")
        let icon = activelyRecording || (model.isPaused && privateRecording && model.dictationStatus == nil)
            ? recordingMenuIcon(elapsed: activelyRecording ? elapsed : nil, isPrivate: privateRecording)
            : Image(systemName: menuIcon)
        return icon
            .accessibilityLabel(accessibilityLabel)
    }

    private func recordingMenuIcon(elapsed: String?, isPrivate: Bool) -> Image {
        // Use a single image so the native status item displays both the symbol and the timer.
        let symbol = elapsed == nil ? "pause.circle.fill" : "record.circle.fill"
        let renderer = ImageRenderer(content: HStack(spacing: 4) {
            Image(systemName: symbol)
            if isPrivate { Image(systemName: "lock.fill").font(.system(size: 9, weight: .medium)) }
            if let elapsed { Text(elapsed).monospacedDigit() }
        }
        .font(.system(size: 13))
        .foregroundStyle(.black))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return Image(systemName: isPrivate ? "lock.fill" : symbol) }
        image.isTemplate = true
        return Image(nsImage: image)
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
        guard model.needsQuitPreparation else { return .terminateNow }

        let request = UUID()
        quitRequest = request
        Task { @MainActor [weak self] in
            do {
                try await model.prepareToQuit()
                let timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    self?.finishQuit(request: request, error: "Listen is still saving your notes. Try quitting again.")
                }
                defer { timeout.cancel() }
                try await model.flushDirtyNotes()
                self?.finishQuit(request: request)
            } catch {
                self?.finishQuit(request: request, error: "Listen could not save your notes before quitting.")
            }
        }
        return .terminateLater
    }

    private func finishQuit(request: UUID, error: String? = nil) {
        guard quitRequest == request else { return }
        quitRequest = nil
        if let error { model?.cancelQuitting(message: error) }
        NSApp.reply(toApplicationShouldTerminate: error == nil)
    }
}

private struct ListenMenu: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var settings = model.settings
        if let title = model.promptTitle {
            Text(title)
        } else if let event = model.nextEvent {
            Text("\(event.title) · \(event.startsAt.formatted(date: .omitted, time: .shortened))")
        }
        if model.settings.dictationHotkeyEnabled {
            let status = model.dictationHotkeyWarning ?? model.dictationStatus ?? model.dictationError
                ?? (model.dictationReady ? "Ready" : "Unavailable")
            let title = "Dictation: \(model.settings.dictationShortcut.displayName) — \(status)"
            if model.dictationHotkeyWarning != nil || model.dictationError != nil {
                Label(title, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else {
                Text(title).foregroundStyle(.secondary)
            }
        }
        Button(model.dictationState == .listening ? "Stop Dictation" : "Start Dictation") {
            model.toggleDictationFromMenu()
        }
        .disabled(!model.canToggleDictationFromMenu)
        .help(dictationHelp)
        if !model.dictionarySuggestions.isEmpty {
            let count = model.dictionarySuggestions.count
            Button("Dictionary: \(count) suggested edit\(count == 1 ? "" : "s")") {
                model.settingsDraft.selectedTab = .dictionary
                NSApp.activate()
                openSettings()
            }
        }
        if model.isRecording {
            Button("Open Current Meeting") {
                if model.openWorkspaceAction == nil {
                    model.openWorkspaceAction = { [openWindow] in openWindow(id: "workspace") }
                }
                model.openActiveRecordingInWorkspace()
            }
            if model.recordingMeetingID != nil {
                Button(model.isPaused ? "Resume Recording" : "Pause Recording") {
                    Task { await model.toggleRecordingPause() }
                }
                .disabled(!model.canToggleRecordingPause)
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
                    await model.start()
                    if model.error != nil { openWorkspace() }
                }
            }
            .disabled(!model.canStartRecording)
            .help(model.startRecordingHelp)
        }
        Toggle("Privacy Mode", isOn: $model.privacyMode)
            .disabled(!model.canTogglePrivacyMode)
            .help(model.privacyModeHelp)
        Toggle("Floating Recording Widget", isOn: $settings.showFloatingRecordingWidget)
            .help("Show or hide the floating recording widget on screen")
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

func elapsedTimestamp(_ seconds: TimeInterval, tenths: Bool = false) -> String {
    let scale = tenths ? 10 : 1
    let units = Int(exactly: (seconds * Double(scale)).rounded(tenths ? .toNearestOrAwayFromZero : .down)) ?? 0
    let nonnegativeUnits = max(0, units)
    let wholeSeconds = nonnegativeUnits / scale
    let time = String(format: "%02ld:%02ld", wholeSeconds / 60, wholeSeconds % 60)
    return tenths ? "\(time).\(nonnegativeUnits % scale)" : time
}
