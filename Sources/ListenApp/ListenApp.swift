import AppKit
import SwiftUI

@main
@MainActor
struct ListenApp: App {
    private let model = AppModel()

    var body: some Scene {
        WindowGroup("Listen", id: "workspace") {
            WorkspaceView(model: model)
                .task { await model.startup() }
        }
        .defaultSize(width: 1_040, height: 680)

        MenuBarExtra {
            ListenMenu(model: model)
                .task { await model.startup() }
        } label: {
            Image(systemName: model.isRecording ? "record.circle.fill" : "waveform.circle")
                .accessibilityLabel(model.isRecording ? "Listen is recording" : "Listen")
        }

        Settings {
            SettingsView(model: model)
        }
    }
}

private struct ListenMenu: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let prompt = model.prompt {
            Text(prompt.title)
        } else if let event = model.nextEvent {
            Text("\(event.title) · \(event.startsAt.formatted(date: .omitted, time: .shortened))")
        }
        if model.isRecording {
            Button("Stop Recording") { Task { await model.stop() } }
                .disabled(model.changingRecording)
        } else {
            Button("Start Standard") { Task { await model.start(privacy: false) } }
                .disabled(model.changingRecording)
            Button("Start Privacy") { Task { await model.start(privacy: true) } }
                .disabled(model.changingRecording)
            if model.prompt != nil {
                Button("Dismiss") { Task { await model.dismissPrompt() } }
            }
        }
        Divider()
        Button("Open Listen") {
            openWindow(id: "workspace")
            NSApp.activate(ignoringOtherApps: true)
        }
        SettingsLink()
        if let error = model.error { Text(error) }
    }
}
