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
                Section("Export Folder") {
                    TextField("Export Folder", text: $draft.exportDraft)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: draft.exportDraft) { _, value in model.validateExport(value) }
                        .onSubmit(applyExport)
                    HStack {
                        Button("Choose Folder…", action: chooseExport)
                        Button("Apply", action: applyExport)
                            .disabled(!canApplyExport)
                    }
                    if let error = model.exportError {
                        Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                    Text("Private meetings and raw audio stay in Listen’s local storage.")
                        .foregroundStyle(.secondary)
                }
                Section("Audio Retention") {
                    Picker("Keep Raw Audio", selection: $settings.retention) {
                        ForEach(AudioTTL.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .onChange(of: settings.retention) { Task { await model.applyRetention() } }
                    Text("Notes and transcripts are kept when audio expires.").foregroundStyle(.secondary)
                }
            }
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("Speech Engine") {
                    Picker("Speech to Text", selection: $settings.speechEngine) {
                        ForEach(SpeechEngine.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if settings.speechEngine == .assemblyAI {
                        SecureField("AssemblyAI API Key", text: $draft.assemblyKey)
                        Button("Save AssemblyAI Key") {
                            saveSecret(draft.assemblyKey, account: "assemblyai")
                            draft.assemblyKey = ""
                        }
                        .disabled(draft.assemblyKey.isEmpty)
                    }
                }
                Section("Notes & Chat") {
                    Picker("Engine", selection: $settings.notesEngine) {
                        ForEach(NotesEngine.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if settings.notesEngine == .compatible {
                        TextField("Chat Completions URL", text: $settings.compatibleEndpoint)
                        TextField("Model", text: $settings.compatibleModel)
                        SecureField("API Key", text: $draft.openAIKey)
                        Button("Save API Key") {
                            saveSecret(draft.openAIKey, account: "openai-compatible")
                            draft.openAIKey = ""
                        }
                        .disabled(draft.openAIKey.isEmpty)
                    }
                    if settings.notesEngine == .codex || settings.notesEngine == .compatible {
                        Toggle("Use Local LLM in Privacy Mode", isOn: $settings.privacyModeUsesLocalLLM)
                        Text("Runs on 127.0.0.1 or [::1]. Cloud providers stay blocked.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if settings.notesEngine == .codex {
                    Section("Codex CLI") {
                        TextField("Codex Executable", text: $settings.codexPath, prompt: Text("Automatically discover"))
                        TextField("Model", text: $settings.codexModel, prompt: Text("Default"))
                        Picker("Reasoning", selection: $settings.codexReasoningEffort) {
                            Text("Default").tag("")
                            ForEach(["low", "medium", "high", "xhigh"], id: \.self) { effort in
                                Text(effort).tag(effort)
                            }
                        }
                    }
                }
                if settings.notesEngine == .localLLM || settings.privacyModeUsesLocalLLM {
                    localLLMSettings
                }
                if let message = draft.credentialMessage { Text(message).foregroundStyle(.secondary) }
            }
            .tabItem { Label("Engines", systemImage: "cpu") }

            Form {
                Section("1. Enable Dictation") {
                    Toggle("Enable Global Shortcut", isOn: $settings.dictationHotkeyEnabled)
                        .onChange(of: settings.dictationHotkeyEnabled) { model.configureDictationHotkey() }
                }
                Section("2. Choose a Shortcut and Behavior") {
                    Picker("Shortcut", selection: $settings.dictationShortcut) {
                        ForEach([DictationShortcut.optionSpace, .controlSpace, .optionD], id: \.self) { shortcut in
                            Text(shortcut.displayName).tag(shortcut)
                        }
                    }
                    .onChange(of: settings.dictationShortcut) { model.configureDictationHotkey() }
                    Picker("Behavior", selection: $settings.dictationMode) {
                        ForEach(DictationMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if let error = model.hotkeyError { Text(error).foregroundStyle(.secondary) }
                }
                .disabled(!settings.dictationHotkeyEnabled)
                Section("3. Allow Accessibility Access") {
                    LabeledContent("Accessibility") {
                        Text(model.dictationAccessibility ? "Allowed" : "Permission needed to paste")
                    }
                    Text("Enable Listen in System Settings → Privacy & Security → Accessibility, then return here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Open Accessibility Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        Button("Check Again", action: model.refreshDictationAccessibility)
                            .buttonStyle(.borderless)
                    }
                }
            }
            .tabItem { Label("Dictation", systemImage: "mic") }
            .onAppear { model.refreshDictationAccessibility() }

            Form {
                Section("Apple Calendar") {
                    Toggle("Read Apple Calendar", isOn: Binding(get: { settings.appleCalendar }, set: { value in
                        Task { await model.calendar.setAppleEnabled(value) }
                    }))
                }
                Section("Google Calendar") {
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
                        Task {
                            await model.calendar.connect(label: label)
                            draft.googleLabel = ""
                        }
                    }
                    .disabled(settings.googleClientID.isEmpty || model.calendar.busy
                              || draft.googleLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
            .tabItem { Label("People", systemImage: "person.wave.2") }
        }
        .formStyle(.grouped)
        .padding(12)
        .frame(width: 580)
        .frame(minHeight: 400, idealHeight: 420, maxHeight: 480)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshDictationAccessibility()
        }
        .task {
            await model.startup()
            model.settingsDraft.exportDraft = settings.exportFolder
        }
    }

    private var localLLMSettings: some View {
        @Bindable var settings = model.settings
        let validEndpoint = URL(string: settings.localLLMEndpoint).map(LoopbackEndpointValidator.isLoopback) ?? false
        return Section("Local LLM (Loopback Only)") {
            HStack {
                TextField("Model", text: $settings.localLLMModel)
                Button("Refresh") { Task { await model.refreshLocalModels() } }
                    .controlSize(.small)
                    .disabled(model.loadingLocalModels)
            }
            if !model.availableLocalModels.isEmpty {
                Menu("Installed Models") {
                    ForEach(model.availableLocalModels, id: \.self) { name in
                        Button(name) { settings.localLLMModel = name }
                    }
                }
            }
            TextField("Endpoint", text: $settings.localLLMEndpoint)
                .onChange(of: settings.localLLMEndpoint) { _, _ in
                    model.availableLocalModels = []
                    model.localModelsStatus = nil
                }
            if !validEndpoint {
                Label("Endpoint must use 127.0.0.1 or [::1].", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if model.loadingLocalModels {
                ProgressView("Finding local models…").controlSize(.small)
            } else if let status = model.localModelsStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if model.availableLocalModels.isEmpty {
                Task { await model.refreshLocalModels() }
            }
        }
    }

    private var canApplyExport: Bool {
        let draft = model.settingsDraft.exportDraft
        return !draft.isEmpty && draft != model.settings.exportFolder && model.exportError == nil
            && !model.isRecording && !model.changingRecording
    }

    private func applyExport() {
        guard canApplyExport else { return }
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
