import AppKit
import ListenCore
import SwiftUI

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        @Bindable var settings = model.settings
        @Bindable var draft = model.settingsDraft
        TabView {
            Form {
                Toggle("Default to Privacy Mode", isOn: $settings.defaultPrivacy)
                    .onChange(of: settings.defaultPrivacy) { _, value in
                        if !model.isRecording { model.privacyMode = value }
                    }
            }
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                TextField("Export Folder", text: $draft.exportDraft)
                    .onChange(of: draft.exportDraft) { _, value in model.validateExport(value) }
                    .onSubmit(applyExport)
                HStack {
                    Button("Choose Folder…", action: chooseExport)
                    Button("Apply", action: applyExport)
                        .disabled(model.exportError != nil || model.isRecording || model.changingRecording)
                }
                if let error = model.exportError {
                    Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
                Text("Private meetings and raw audio stay in Listen’s local storage.")
                    .foregroundStyle(.secondary)
            }
            .tabItem { Label("Export & Privacy", systemImage: "lock.shield") }

            Form {
                Picker("Speech to Text", selection: $settings.speechEngine) {
                    ForEach(SpeechEngine.allCases) { Text($0.rawValue).tag($0) }
                }
                if settings.speechEngine == .assemblyAI {
                    SecureField("AssemblyAI API Key", text: $draft.assemblyKey)
                    Button("Save AssemblyAI Key") { saveSecret(draft.assemblyKey, account: "assemblyai"); draft.assemblyKey = "" }
                        .disabled(draft.assemblyKey.isEmpty)
                }
                Picker("Notes & Chat", selection: $settings.notesEngine) {
                    ForEach(NotesEngine.allCases) { Text($0.rawValue).tag($0) }
                }
                if settings.notesEngine == .codex {
                    TextField("Codex Executable", text: $settings.codexPath, prompt: Text("Automatically discover"))
                }
                if settings.notesEngine == .compatible {
                    TextField("Chat Completions URL", text: $settings.compatibleEndpoint)
                    TextField("Model", text: $settings.compatibleModel)
                    SecureField("API Key", text: $draft.openAIKey)
                    Button("Save API Key") { saveSecret(draft.openAIKey, account: "openai-compatible"); draft.openAIKey = "" }
                        .disabled(draft.openAIKey.isEmpty)
                }
                if let message = draft.credentialMessage { Text(message).foregroundStyle(.secondary) }
            }
            .tabItem { Label("Engines & Codex", systemImage: "cpu") }

            Form {
                Toggle("Enable Global Hotkey", isOn: $settings.dictationHotkeyEnabled)
                    .onChange(of: settings.dictationHotkeyEnabled) { model.configureDictationHotkey() }
                Picker("Shortcut", selection: $settings.dictationShortcut) {
                    Text("Option + Space").tag(DictationShortcut.optionSpace)
                    Text("Control + Space").tag(DictationShortcut.controlSpace)
                    Text("Option + D").tag(DictationShortcut.optionD)
                }
                .disabled(!settings.dictationHotkeyEnabled)
                .onChange(of: settings.dictationShortcut) { model.configureDictationHotkey() }
                Picker("Hotkey Behavior", selection: $settings.dictationMode) {
                    ForEach(DictationMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .disabled(!settings.dictationHotkeyEnabled)
                if let error = model.hotkeyError { Text(error).foregroundStyle(.secondary) }

                LabeledContent("Accessibility") {
                    Text(model.dictationAccessibility ? "Allowed" : "Permission needed to paste")
                }
                if !model.dictationAccessibility {
                    Text("Allow Listen in System Settings → Privacy & Security → Accessibility.")
                        .foregroundStyle(.secondary)
                    Button("Check Permission", action: model.refreshDictationAccessibility)
                }
            }
            .tabItem { Label("Dictation", systemImage: "mic") }
            .onAppear { model.refreshDictationAccessibility() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                model.refreshDictationAccessibility()
            }

            Form {
                Toggle("Read Apple Calendar", isOn: Binding(get: { settings.appleCalendar }, set: { value in
                    Task { await model.calendar.setAppleEnabled(value) }
                }))
                TextField("Google Desktop OAuth Client ID", text: $settings.googleClientID)
                    .onChange(of: settings.googleClientID) { model.calendar.resetGoogleClient() }
                    .disabled(!settings.googleAccounts.isEmpty || model.calendar.busy)
                if settings.googleAccounts.isEmpty {
                    SecureField("Google OAuth Client Secret", text: $draft.googleSecret)
                        .disabled(model.calendar.busy)
                }
                TextField("Account Label", text: $draft.googleLabel, prompt: Text("Work, personal, or another name"))
                Button("Connect Google Calendar…") {
                    let label = draft.googleLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !draft.googleSecret.isEmpty {
                        guard saveSecret(draft.googleSecret, account: "google-client-secret") else { return }
                        draft.googleSecret = ""
                        model.calendar.resetGoogleClient()
                    }
                    Task { await model.calendar.connect(label: label); draft.googleLabel = "" }
                }
                .disabled(settings.googleClientID.isEmpty || draft.googleLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || model.calendar.busy)
                ForEach(settings.googleAccounts) { account in
                    HStack {
                        Text(account.label)
                        Spacer()
                        Button("Disconnect") { Task { await model.calendar.disconnect(account) } }
                            .disabled(model.calendar.busy)
                    }
                }
                if !settings.googleAccounts.isEmpty {
                    Button("Refresh Google Calendars") { Task { await model.calendar.refresh() } }
                        .disabled(model.calendar.refreshing)
                }
                if model.calendar.busy || model.calendar.refreshing { ProgressView().controlSize(.small) }
                if let message = model.calendar.error { Text(message).foregroundStyle(.secondary) }
            }
            .tabItem { Label("Calendars", systemImage: "calendar") }

            Form {
                LabeledContent("Voiceprint Match Threshold") {
                    HStack {
                        Slider(value: $settings.voiceprintMatchThreshold, in: VoiceprintStore.thresholdRange, step: 0.01)
                            .accessibilityLabel("Voiceprint Match Threshold")
                        Text(settings.voiceprintMatchThreshold.formatted(.number.precision(.fractionLength(2))))
                            .monospacedDigit()
                    }
                }
                if model.people.isEmpty {
                    Text("Assign a speaker in a transcript to add a person.").foregroundStyle(.secondary)
                }
                ForEach(model.people) { person in
                    Section {
                        ForEach(model.voiceSamples[person.id] ?? []) { sample in
                            HStack {
                                Text(sample.createdAt, format: .dateTime.month().day().hour().minute())
                                Text(sample.durationSec.formatted(.number.precision(.fractionLength(1))) + " s")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Delete Sample", role: .destructive) {
                                    Task { await model.deleteSample(sample) }
                                }
                            }
                        }
                        Button("Delete Profile", role: .destructive) {
                            Task { await model.deleteProfile(person) }
                        }
                    } header: {
                        Text("\(person.displayName) (\(person.sampleCount))")
                    }
                }
                if let message = draft.voiceprintMessage { Text(message).foregroundStyle(.secondary) }
            }
            .tabItem { Label("People & Voiceprints", systemImage: "person.wave.2") }

            Form {
                Picker("Keep Raw Audio", selection: $settings.retention) {
                    ForEach(AudioTTL.allCases) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: settings.retention) { Task { await model.applyRetention() } }
                Text("Notes and transcripts are kept when audio expires.").foregroundStyle(.secondary)
            }
            .tabItem { Label("Retention", systemImage: "clock") }
        }
        .formStyle(.grouped)
        .padding(12)
        .frame(width: 660, height: 470)
        .task {
            await model.startup()
            model.settingsDraft.exportDraft = settings.exportFolder
        }
    }

    private func applyExport() {
        let draft = model.settingsDraft.exportDraft
        Task { await model.changeExport(draft) }
    }

    private func chooseExport() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            model.settingsDraft.exportDraft = url.path
            model.validateExport(model.settingsDraft.exportDraft)
        }
    }

    @discardableResult
    private func saveSecret(_ value: String, account: String) -> Bool {
        do {
            try model.settings.saveSecret(value, account: account)
            model.settingsDraft.credentialMessage = "Credential saved in Keychain."
            return true
        } catch {
            model.settingsDraft.credentialMessage = "Keychain could not save the credential."
            return false
        }
    }
}
