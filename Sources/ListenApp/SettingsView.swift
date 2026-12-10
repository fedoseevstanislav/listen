import AppKit
import Carbon.HIToolbox
import ListenCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        @Bindable var settings = model.settings
        @Bindable var draft = model.settingsDraft
        TabView(selection: $draft.selectedTab) {
            Form {
                Toggle("Default to Privacy Mode", isOn: $settings.defaultPrivacy)
                    .help("Turn on Privacy Mode automatically when Listen launches")
                Section("Recording") {
                    Toggle("Multiple people share this Mac’s microphone", isOn: $settings.sharedMicrophoneRoom)
                    Text("Off (recommended): your microphone is always labeled Me. Turn on only when two or more people share the same Mac microphone in one room.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show floating call prompt", isOn: $settings.showFloatingCallPrompt)
                    Text("Offer to record from a small card while you work in other apps.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show floating recording widget", isOn: $settings.showFloatingRecordingWidget)
                    Text("Show a small pill while recording. Click it to open the current notes, or toggle it from the menu bar.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Auto-start when a conference call is detected", isOn: $settings.autoStartOnCall)
                    Text("Start recording eligible calls using the current Privacy Mode setting.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Auto-stop when conference call ends", isOn: $settings.autoStopOnCallEnd)
                    Text("Detects when Zoom, Google Meet, Teams, FaceTime, Webex, or Slack calls end and stops recording after a short countdown.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Meetings Folder") {
                    Text(model.meetingsFolder.path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    HStack {
                        Button("Choose Folder…", action: chooseExport)
                            .disabled(model.isRecording || model.changingRecording)
                            .help(model.isRecording || model.changingRecording
                                  ? "Finish the current recording to change the Meetings Folder"
                                  : "Choose where Listen saves standard meetings")
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([model.meetingsFolder])
                        }
                        .help("Show the Meetings Folder in Finder")
                    }
                    if let error = model.exportError {
                        Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                    Text("Standard meetings save here; private meetings and meeting audio stay in Listen's internal storage.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Audio Retention") {
                    Picker("Keep Meeting Audio", selection: $settings.retention) {
                        ForEach(AudioTTL.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .onChange(of: settings.retention) { Task { await model.applyRetention() } }
                    .help("Choose how long to keep the microphone and system audio from meetings")
                    Text("Notes and transcripts stay saved when audio expires. Playback and speaker re-identification require saved audio.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .tabItem { Label("General", systemImage: "gearshape") }
            .tag(SettingsTab.general)

            Form {
                Section("Speech Engine") {
                    Picker("Speech to Text", selection: $settings.speechEngine) {
                        ForEach(SpeechEngine.allCases) { Text($0.displayName).tag($0) }
                    }
                    .help("Choose the transcription engine for standard meetings")
                    if settings.speechEngine == .assemblyAI || settings.dictationSpeechEngine == .assemblyAI {
                        Picker("AssemblyAI Languages", selection: $settings.speechLanguagePreset) {
                            ForEach(TranscriptionLanguagePreset.allCases) { Text($0.displayName).tag($0) }
                        }
                        if settings.speechLanguagePreset == .custom {
                            TextField("Language Codes", text: $settings.speechLanguageCodesCustom,
                                      prompt: Text("en, ru"))
                                .help("Enter comma-separated language codes. An empty list uses Auto.")
                        }
                        credentialField("AssemblyAI API Key", saveTitle: "Save AssemblyAI Key",
                                        value: $draft.assemblyKey, account: "assemblyai",
                                        saved: settings.hasSavedAssemblyAIKey)
                    }
                }
                Section("Notes & Chat") {
                    Picker("Engine", selection: $settings.notesEngine) {
                        ForEach(NotesEngine.allCases) { Text($0.displayName).tag($0) }
                    }
                    .help("Choose the AI engine for notes and transcript chat")
                    Toggle("Auto-enhance notes when recording stops", isOn: $settings.autoEnhanceNotes)
                        .help("Automatically enhance notes after stopping a recording when an AI engine is available")
                    if settings.notesEngine == .compatible {
                        TextField("API Endpoint URL", text: $settings.compatibleEndpoint)
                            .help("Enter the HTTPS chat completions endpoint for your provider")
                        TextField("Model", text: $settings.compatibleModel)
                            .help("Enter the model identifier from your provider")
                        credentialField("Custom AI API Key", saveTitle: "Save API Key",
                                        value: $draft.openAIKey, account: "openai-compatible",
                                        saved: settings.hasOpenAIKey)
                    }
                    if settings.notesEngine == .codex || settings.notesEngine == .compatible {
                        Toggle("Use Local AI in Privacy Mode", isOn: $settings.privacyModeUsesLocalLLM)
                            .help("Use the local AI engine for private notes and chat")
                    }
                }
                if settings.notesEngine == .codex {
                    Section("Codex CLI") {
                        TextField("Codex Executable", text: $settings.codexPath, prompt: Text("Automatically discover"))
                            .help("Enter the Codex executable path or leave blank to find it automatically")
                        TextField("Model", text: $settings.codexModel, prompt: Text("Default"))
                            .help("Enter a Codex model identifier or leave blank to use its default")
                        Picker("Reasoning Effort", selection: $settings.codexReasoningEffort) {
                            Text("Default").tag("")
                            Text("Low").tag("low")
                            Text("Medium").tag("medium")
                            Text("High").tag("high")
                            Text("Extra High").tag("xhigh")
                        }
                        .help("Set how much reasoning Codex uses for notes and chat")
                    }
                }
                if settings.notesEngine == .localLLM || settings.privacyModeUsesLocalLLM {
                    localLLMSettings
                }
                ChatRecipeSettings(model: model, draft: draft)
                if let message = draft.credentialMessage { Text(message).foregroundStyle(.secondary) }
            }
            .onDisappear { draft.credentialMessage = nil }
            .tabItem { Label("Engines", systemImage: "cpu") }
            .tag(SettingsTab.engines)

            Form {
                Section {
                    Picker("Speech Engine", selection: $settings.dictationSpeechEngine) {
                        Text(SpeechEngine.parakeet.displayName).tag(SpeechEngine.parakeet)
                        Text("AssemblyAI (Cloud)").tag(SpeechEngine.assemblyAI)
                    }
                    .help("Parakeet runs on-device for fast dictation. This setting is independent of your meeting engine.")
                    if model.privacyMode {
                        Text("Privacy Mode always uses on-device Parakeet for dictation.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if settings.dictationSpeechEngine == .assemblyAI && !settings.hasAssemblyAIKey {
                        Text("Cloud dictation requires an AssemblyAI API key. Add it in Engines.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("1. Enable Dictation") {
                    Toggle("Enable Global Shortcut", isOn: $settings.dictationHotkeyEnabled)
                        .onChange(of: settings.dictationHotkeyEnabled) { model.configureDictationHotkey() }
                        .help("Use the dictation shortcut while other apps are focused")
                }
                Section("2. Choose a Shortcut and Behavior") {
                    ShortcutRecorderRow(model: model)
                    Picker("Behavior", selection: $settings.dictationMode) {
                        ForEach(DictationMode.allCases) { Text($0.displayName).tag($0) }
                    }
                    .help("Choose whether the shortcut starts and stops dictation or listens while held")
                    if settings.dictationMode == .smart {
                        Text("Quick tap toggles hands-free dictation; holding records while held. Press Esc to cancel.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let error = model.hotkeyError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
                .disabled(!settings.dictationHotkeyEnabled)
                Section("Cleanup & Learning") {
                    Toggle("Remove Filler Words", isOn: $settings.dictationCleanFillers)
                        .help("Instantly remove hesitation fillers like uh, um, ээ, and repeated words with zero delay")
                    Toggle("AI Polish (Punctuation & Context)", isOn: $settings.dictationLLMPolish)
                        .help("Use your configured AI engine to refine punctuation, fillers, and dictionary terms in context (~0.5–2s extra; falls back cleanly on timeout)")
                    Toggle("Learn from Dictation Edits", isOn: $settings.dictationLearnFromEdits)
                        .help("Briefly watch the text Listen inserted to suggest dictionary entries when you correct a word; paused in Privacy Mode")
                }
                Section("3. Allow Accessibility Access") {
                    LabeledContent("Accessibility") {
                        Text(model.dictationAccessibility ? "Allowed" : "Permission needed")
                    }
                    Text("Required to paste dictated text into other apps and for single-modifier shortcuts (like Right ⌥) to trigger while other apps are focused.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !model.dictationAccessibility {
                        Text("Updated Listen? If Listen is already enabled in Accessibility, select it, click minus (–) to remove the old entry, then click plus (+) to add Listen back.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Open Accessibility Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .help("Open the macOS settings for Accessibility permission")
                        if !model.dictationAccessibility {
                            Button("Recheck Permission", action: model.refreshDictationAccessibility)
                                .buttonStyle(.borderless)
                                .help("Check whether macOS has granted Accessibility access")
                        }
                    }
                }
            }
            .tabItem { Label("Dictation", systemImage: "mic") }
            .tag(SettingsTab.dictation)
            .onAppear { model.refreshDictationAccessibility() }

            calendarsSettings
                .tabItem { Label("Calendars", systemImage: "calendar") }
                .tag(SettingsTab.calendars)

            peopleSettings
                .tabItem { Label("People", systemImage: "person.wave.2") }
                .tag(SettingsTab.people)

            DictionarySettings(model: model, draft: draft)
                .tabItem { Label("Dictionary", systemImage: "book.closed") }
                .tag(SettingsTab.dictionary)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .tint(.accentColor)
        .padding(12)
        .frame(minWidth: 520, idealWidth: 540, minHeight: 540, idealHeight: 580, maxHeight: 680)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshDictationAccessibility()
        }
        .task { await model.startup() }
    }

    private var calendarsSettings: some View {
        @Bindable var settings = model.settings
        @Bindable var draft = model.settingsDraft
        let calendar = model.calendar
        let label = draft.googleLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientID = settings.googleClientID.trimmingCharacters(in: .whitespacesAndNewlines)

        return Form {
            Section("Apple Calendar (Recommended)") {
                Text("Reads any Google, iCloud, or Exchange calendars already connected in macOS System Settings → Internet Accounts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Read Apple Calendar", isOn: Binding(get: { settings.appleCalendar }, set: { value in
                    Task { await calendar.setAppleEnabled(value) }
                }))
                .help("Read upcoming events from the calendars connected to macOS")
                Button("Open Internet Accounts…", action: openInternetAccounts)
                    .controlSize(.small)
                    .help("Manage accounts used by Apple Calendar in macOS")
            }
            Section {
                DisclosureGroup("Advanced: Direct Google Calendar (OAuth)", isExpanded: $draft.showAdvancedGoogleOAuth) {
                    TextField("Account Label", text: $draft.googleLabel, prompt: Text("Work"))
                        .help("Name this Google Calendar connection in Listen")
                    TextField("Google Desktop OAuth Client ID", text: $settings.googleClientID)
                        .onChange(of: settings.googleClientID) { calendar.resetGoogleClient() }
                        .disabled(!settings.googleAccounts.isEmpty || calendar.busy)
                        .help(settings.googleAccounts.isEmpty ? "Enter your Google Desktop OAuth Client ID"
                              : "Disconnect existing Google accounts to change the Client ID")
                    if !settings.googleAccounts.isEmpty {
                        Text("Disconnect existing Google accounts to change the Client ID.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    SecureField("Client Secret", text: $draft.googleSecret,
                                prompt: Text(settings.hasGoogleClientSecret ? "Enter a replacement" : "If required"))
                        .disabled(calendar.busy)
                        .help("Enter the client secret if your Google OAuth client requires one")
                    HStack {
                        if settings.hasGoogleClientSecret {
                            Text("Saved in Keychain").font(.caption).foregroundStyle(.secondary)
                        }
                        Button(settings.hasGoogleClientSecret ? "Replace Secret" : "Save Secret") {
                            _ = updateGoogleSecret(draft.googleSecret.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        .disabled(calendar.busy || draft.googleSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Store the Google OAuth client secret in Keychain")
                        if settings.hasGoogleClientSecret {
                            Button("Clear Secret", role: .destructive) { _ = updateGoogleSecret("") }
                                .disabled(calendar.busy)
                                .help("Remove the saved Google OAuth client secret from Keychain")
                        }
                    }
                    .controlSize(.small)
                    Button("Connect Google Calendar…") {
                        let secret = draft.googleSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !secret.isEmpty, !updateGoogleSecret(secret) { return }
                        Task {
                            await calendar.connect(label: label)
                            if calendar.error == nil, draft.googleLabel.trimmingCharacters(in: .whitespacesAndNewlines) == label {
                                draft.googleLabel = ""
                            }
                        }
                    }
                    .disabled(label.isEmpty || clientID.isEmpty || calendar.busy)
                    .help(calendar.busy ? "Wait for the current Google sign-in to finish"
                          : "Sign in to Google and connect a calendar to Listen")
                    if label.isEmpty || clientID.isEmpty {
                        Text("Enter an Account Label and a Google Cloud Desktop OAuth Client ID to enable sign-in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    DisclosureGroup("How to create a Google Desktop OAuth Client ID") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("1. Open Google Cloud Console → APIs & Services and enable **Google Calendar API**.")
                            Text("2. Choose Credentials → Create Credentials → OAuth client ID → **Desktop app**. In Google Auth platform, use Clients → Create Client.")
                            Text("3. Copy the Client ID and any required Client Secret above. Add an Account Label (for example, Work), then click **Connect Google Calendar…**.")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .help("Show the steps for creating a Google Desktop OAuth client")
                    ForEach(settings.googleAccounts) { account in
                        HStack {
                            Text(account.label)
                            Spacer()
                            Button("Disconnect") { Task { await calendar.disconnect(account) } }
                                .disabled(calendar.busy)
                                .help("Disconnect this Google account from Listen")
                        }
                    }
                    if !settings.googleAccounts.isEmpty {
                        Button("Refresh Google Calendars") { Task { await calendar.refresh() } }
                            .disabled(calendar.refreshing)
                            .help("Fetch upcoming events from connected Google accounts")
                    }
                }
                .help("Configure a direct Google Calendar connection")
            }
            if calendar.busy || calendar.refreshing { ProgressView().controlSize(.small) }
            if let message = calendar.error { Text(message).foregroundStyle(.secondary) }
        }
    }

    private func openInternetAccounts() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        if let fallback = URL(string: "x-apple.systempreferences:") { NSWorkspace.shared.open(fallback) }
    }

    private func updateGoogleSecret(_ value: String) -> Bool {
        do {
            try model.settings.saveSecret(value, account: "google-client-secret")
            model.settingsDraft.googleSecret = ""
            model.calendar.resetGoogleClient()
            model.calendar.error = nil
            return true
        } catch {
            model.calendar.error = "Keychain could not update the Google Client Secret."
            return false
        }
    }

    private var peopleSettings: some View {
        @Bindable var settings = model.settings
        @Bindable var draft = model.settingsDraft

        return Form {
            Section {
                Text("Add 2–3 voice samples per person (across mics or meetings) for best speaker recognition. You can also assign speakers directly in any transcript.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button { editPersonName() } label: {
                        Label("Add Person…", systemImage: "plus").labelStyle(.titleAndIcon)
                    }
                    .help("Create a People profile for another speaker")
                    if !model.people.contains(where: \.isSelf) {
                        Button("Create \"Me\" Profile") {
                            Task { await model.addPersonProfile(named: "Me", isSelf: true) }
                        }
                        .help("Create a profile for your own voice")
                    }
                }
                .disabled(model.enrollingProfileID != nil)
                if let message = model.settingsDraft.voiceprintMessage {
                    Text(message).foregroundStyle(.secondary)
                }
            }
            LabeledContent("Speaker Match Strictness") {
                HStack {
                    Text("Looser").font(.caption)
                    Slider(value: $settings.voiceprintMatchThreshold, in: VoiceprintStore.thresholdRange, step: 0.01) {
                        Text("Speaker Match Strictness")
                    }
                    .labelsHidden()
                    .help("Require a closer voice match before assigning a speaker name")
                    Text("Stricter").font(.caption)
                    Text(settings.voiceprintMatchThreshold.formatted(.number.precision(.fractionLength(2))))
                        .monospacedDigit()
                }
            }
            ForEach(model.people) { person in
                personSection(person)
            }
        }
        .alert(draft.editingPerson == nil ? "Add Person" : "Rename Profile", isPresented: $draft.showingPersonName) {
            TextField("Name", text: $draft.personName)
                .help("Enter the speaker’s display name")
            Button(draft.editingPerson == nil ? "Add" : "Save") {
                let name = draft.personName
                let person = draft.editingPerson
                Task {
                    if let person { await model.renamePersonProfile(person, to: name) }
                    else { await model.addPersonProfile(named: name) }
                }
            }
            .disabled(draft.personName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Save the name of this profile")
            Button("Cancel", role: .cancel) {}
                .help("Close without saving")
        }
        .alert("Delete Profile?", isPresented: Binding(
            get: { draft.pendingDeleteProfile != nil },
            set: { if !$0 { draft.pendingDeleteProfile = nil } }
        ), presenting: draft.pendingDeleteProfile) { profile in
            Button("Cancel", role: .cancel) {}
                .help("Keep this profile and its voice samples")
            Button("Delete Profile", role: .destructive) {
                Task { await model.deleteProfile(profile) }
            }
            .help("Permanently delete this profile and its voice samples")
        } message: { profile in
            Text("Delete “\(profile.displayName)” and all its saved voice samples?")
        }
    }

    private func personSection(_ person: SpeakerProfile) -> some View {
        let active = model.enrollingProfileID == person.id
        let countdown = model.enrollmentCountdown
        let recordTitle = active ? (countdown > 0 ? "Recording \(countdown)s…" : "Adding Sample…") : "Record 5s Sample"
        let sampleLabel = person.sampleCount == 1 ? "sample" : "samples"

        return Section {
            HStack {
                Button(recordTitle) {
                    Task { await model.recordVoiceSample(for: person) }
                }
                .help(active ? "Listen is adding a voice sample" : "Record five seconds of speech from the microphone")
                Button("Import Audio…") { chooseVoiceSample(for: person) }
                    .help("Choose an audio file to use as a voice sample")
                Menu {
                    Button("Rename…") { editPersonName(person) }
                        .help("Edit this speaker’s display name")
                    Button("Delete Profile", role: .destructive) {
                        model.settingsDraft.pendingDeleteProfile = person
                    }
                    .help("Review deletion of this profile and its samples")
                } label: {
                    Label("More profile actions", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .controlSize(.small)
                .fixedSize()
                .help("More profile actions")
            }
            ForEach(model.voiceSamples[person.id] ?? []) { sample in
                HStack {
                    Text(sample.createdAt, format: .dateTime.month().day().hour().minute())
                    Text(sample.durationSec.formatted(.number.precision(.fractionLength(1))) + " s")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Delete Sample", role: .destructive) {
                        Task { await model.deleteSample(sample) }
                    }
                    .help("Remove this voice sample from the profile")
                }
            }
        } header: {
            Text("\(person.displayName) (\(person.sampleCount) \(sampleLabel))")
        }
        .disabled(model.enrollingProfileID != nil)
    }

    private func editPersonName(_ person: SpeakerProfile? = nil) {
        model.settingsDraft.editingPerson = person
        model.settingsDraft.personName = person?.displayName ?? ""
        model.settingsDraft.showingPersonName = true
    }

    private func chooseVoiceSample(for person: SpeakerProfile) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav, .mpeg4Audio, .mp3, .aiff]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.importVoiceSample(for: person, from: url) }
        }
    }

    private var localLLMSettings: some View {
        @Bindable var settings = model.settings
        let validEndpoint = URL(string: settings.localLLMEndpoint).map(LoopbackEndpointValidator.isLoopback) ?? false
        return Section("Local AI (This Mac Only)") {
            Text("Runs locally on 127.0.0.1 — cloud servers stay blocked.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                TextField("Model", text: $settings.localLLMModel)
                    .help("Enter the name of the installed local model to use")
                if !model.availableLocalModels.isEmpty {
                    Menu("Installed Models") {
                        ForEach(model.availableLocalModels, id: \.self) { name in
                            Button {
                                settings.localLLMModel = name
                            } label: {
                                if name == settings.localLLMModel { Label(name, systemImage: "checkmark") }
                                else { Text(name) }
                            }
                            .help("Use \(name) for local notes and chat")
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Choose a model installed on this Mac")
                }
                Button("Refresh") { Task { await model.refreshLocalModels() } }
                    .controlSize(.small)
                    .disabled(model.loadingLocalModels)
                    .help(model.loadingLocalModels ? "Listen is checking for installed models" : "Find models at the local endpoint")
            }
            TextField("API Endpoint URL", text: $settings.localLLMEndpoint)
                .help("Enter the local endpoint using 127.0.0.1 or [::1]")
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

    private func chooseExport() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.meetingsFolder
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.changeExport(url.path) }
        }
    }

    private func credentialField(_ title: String, saveTitle: String, value: Binding<String>,
                                 account: String, saved: Bool) -> some View {
        let draft = model.settingsDraft
        return Group {
            SecureField(title, text: Binding(get: { value.wrappedValue }, set: {
                value.wrappedValue = $0
                draft.credentialMessage = nil
            }))
            .help("Enter the credential for this provider")
            HStack {
                Button(saveTitle) {
                    do {
                        try model.settings.saveSecret(value.wrappedValue, account: account)
                        value.wrappedValue = ""
                        draft.credentialMessage = nil
                    } catch {
                        draft.credentialMessage = "Keychain could not save the credential."
                    }
                }
                .disabled(value.wrappedValue.isEmpty)
                .help("Save this credential in Keychain")
                if saved {
                    Label("Saved in Keychain", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Button("Clear", role: .destructive) {
                        do {
                            try model.settings.clearSecret(account: account)
                            value.wrappedValue = ""
                            draft.credentialMessage = "Credential cleared from Keychain."
                        } catch {
                            draft.credentialMessage = "Keychain could not clear the credential."
                        }
                    }
                    .accessibilityLabel("Clear \(title)")
                    .help("Remove the saved credential from Keychain")
                }
            }
            .controlSize(.small)
        }
    }
}

private struct ShortcutRecorderRow: View {
    let model: AppModel
    @Environment(\.appearsActive) private var appearsActive
    @StateObject private var recorder = ShortcutRecorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Shortcut") {
                HStack(spacing: 8) {
                    Text(model.settings.dictationShortcut.displayName)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .overlay(Capsule().strokeBorder(.tertiary))
                    Button(recorder.isRecording ? "Press shortcut…" : "Record Shortcut") {
                        recorder.start(for: model)
                    }
                    .disabled(recorder.isRecording)
                    .help(recorder.isRecording ? "Press the keys you want to use" : "Record a new global dictation shortcut")
                    if recorder.isRecording {
                        Button("Cancel") { recorder.stop() }
                            .help("Keep the current shortcut")
                    }
                    Menu("Presets") {
                        ForEach([DictationShortcut.rightOption, .optionSpace, .controlSpace, .optionD],
                                id: \.self) { shortcut in
                            Button(shortcut.displayName) {
                                model.settings.dictationShortcut = shortcut
                                model.configureDictationHotkey()
                            }
                            .help("Use \(shortcut.displayName) for dictation")
                        }
                    }
                    .disabled(recorder.isRecording)
                    .help("Choose a preset dictation shortcut")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if recorder.showsHint {
                Text("Use a modifier key (like Right ⌥), a function key, or a modifier + key combo.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear { recorder.stop() }
        .onChange(of: appearsActive && model.settings.dictationHotkeyEnabled) { _, active in
            if !active { recorder.stop() }
        }
    }
}

@MainActor
private final class ShortcutRecorder: ObservableObject {
    private static let shortcutModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command, .function]
    private var monitor: Any?
    private var model: AppModel?
    private var pendingModifier: DictationShortcut?
    @Published private(set) var isRecording = false
    @Published private(set) var showsHint = false

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        model?.setShortcutRecording(false)
    }

    func start(for model: AppModel) {
        guard !isRecording else { return }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let keyCode = event.keyCode
            let rawFlags = event.modifierFlags.rawValue
            let isKeyDown = event.type == .keyDown
            let consumed = MainActor.assumeIsolated {
                guard let self, self.isRecording else { return false }
                self.receive(keyCode: keyCode, rawFlags: rawFlags, isKeyDown: isKeyDown)
                return isKeyDown
            }
            return consumed ? nil : event
        }
        guard let monitor else { return }
        self.monitor = monitor
        self.model = model
        isRecording = true
        model.setShortcutRecording(true)
    }

    func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        isRecording = false
        pendingModifier = nil
        showsHint = false
        let model = self.model
        self.model = nil
        model?.setShortcutRecording(false)
    }

    private func receive(keyCode: UInt16, rawFlags: UInt, isKeyDown: Bool) {
        let flags = NSEvent.ModifierFlags(rawValue: rawFlags)
        let shortcut: DictationShortcut
        if isKeyDown {
            pendingModifier = nil
            if keyCode == UInt16(kVK_Escape), flags.intersection(Self.shortcutModifiers).isEmpty {
                stop()
                return
            }
            var modifiers: UInt32 = 0
            if flags.contains(.control) { modifiers |= UInt32(controlKey) }
            if flags.contains(.option) { modifiers |= UInt32(optionKey) }
            if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
            if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
            shortcut = DictationShortcut(keyCode: UInt32(keyCode), modifiers: modifiers)
            guard shortcut.isValid else {
                showsHint = true
                return
            }
        } else if let pendingModifier, pendingModifier.keyCode == UInt32(keyCode),
                  flags.intersection(Self.shortcutModifiers).isEmpty,
                  GlobalHotkeyManager.modifierOnlyEventEdge(
                      shortcut: pendingModifier, eventKeyCode: keyCode, rawFlags: rawFlags, currentlyPressed: true
                  ) == false {
            shortcut = pendingModifier
        } else {
            let candidate = DictationShortcut(keyCode: UInt32(keyCode), modifiers: 0)
            let pressedAlone = GlobalHotkeyManager.modifierOnlyEventEdge(
                shortcut: candidate, eventKeyCode: keyCode, rawFlags: rawFlags, currentlyPressed: false
            ) == true
            pendingModifier = pressedAlone ? candidate : nil
            return
        }
        model?.settings.dictationShortcut = shortcut
        stop()
    }
}

private struct DictionarySettings: View {
    let model: AppModel
    @Bindable var draft: SettingsDraft

    var body: some View {
        Form {
            if !model.dictionarySuggestions.isEmpty {
                Section("Suggested from Edits") {
                    ForEach(model.dictionarySuggestions) { suggestion in
                        HStack {
                            Text("\(suggestion.spoken) → \(suggestion.written)")
                            if suggestion.count > 1 {
                                Text(suggestion.count.formatted())
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                                    .accessibilityLabel("\(suggestion.count) observed edits")
                            }
                            Spacer()
                            Button("Replace") { model.approveSuggestionAsReplacement(suggestion) }
                                .help("Always substitute the written form and add it to vocabulary")
                            Button("Word Only") { model.approveSuggestionAsWord(suggestion) }
                                .help("Add the written form to vocabulary")
                            Button("Dismiss") { model.dismissSuggestion(suggestion) }
                                .help("Remove this suggestion")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                    }
                }
            }
            Section("Vocabulary Terms") {
                Text("Boosts spelling of names and acronyms in transcription and AI notes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("New term (up to 50 characters)", text: $draft.vocabularyTerm)
                        .onSubmit(addTerm)
                    Button("Add", action: addTerm)
                        .disabled(!canAddTerm)
                }
                ForEach(model.dictionary.terms.indices, id: \.self) { index in
                    let term = model.dictionary.terms[index]
                    removableRow(term, removalLabel: "Remove term \(term)") {
                        var updated = model.dictionary
                        guard updated.terms.indices.contains(index), updated.terms[index] == term else { return }
                        updated.terms.remove(at: index)
                        _ = model.saveDictionary(updated)
                    }
                }
            }
            Section("Text Replacements") {
                Text("Automatically replaces misheard phrases in transcripts and dictation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("Spoken", text: $draft.replacementSpoken)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Written", text: $draft.replacementWritten)
                        .onSubmit(addReplacement)
                    Button("Add", action: addReplacement)
                        .disabled(!canAddReplacement)
                }
                ForEach(model.dictionary.replacements) { rule in
                    removableRow("\(rule.spoken) → \(rule.written)", removalLabel: "Remove replacement for \(rule.spoken)") {
                        var updated = model.dictionary
                        updated.replacements.removeAll { $0.id == rule.id }
                        _ = model.saveDictionary(updated)
                    }
                }
            }
            if let message = draft.dictionaryMessage {
                Text(message).foregroundStyle(.secondary)
            }
        }
        .disabled(!model.storageReady)
    }

    private var canAddTerm: Bool {
        let term = draft.vocabularyTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        return !term.isEmpty && term.count <= 50 && !model.dictionary.terms.contains {
            $0.caseInsensitiveCompare(term) == .orderedSame
        }
    }

    private func addTerm() {
        guard canAddTerm else { return }
        var updated = model.dictionary
        updated.terms.append(draft.vocabularyTerm.trimmingCharacters(in: .whitespacesAndNewlines))
        if model.saveDictionary(updated) { draft.vocabularyTerm = "" }
    }

    private var canAddReplacement: Bool {
        let spoken = draft.replacementSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
        return !spoken.isEmpty && !draft.replacementWritten.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.dictionary.replacements.contains { $0.spoken.caseInsensitiveCompare(spoken) == .orderedSame }
    }

    private func addReplacement() {
        guard canAddReplacement else { return }
        var updated = model.dictionary
        updated.replacements.append(ReplacementRule(
            spoken: draft.replacementSpoken.trimmingCharacters(in: .whitespacesAndNewlines),
            written: draft.replacementWritten.trimmingCharacters(in: .whitespacesAndNewlines)))
        if model.saveDictionary(updated) {
            draft.replacementSpoken = ""
            draft.replacementWritten = ""
        }
    }
}


private struct ChatRecipeSettings: View {
    let model: AppModel
    @Bindable var draft: SettingsDraft

    var body: some View {
        Section("Chat Recipes") {
            HStack {
                TextField("/shortcut", text: $draft.recipeSlash)
                TextField("Title", text: $draft.recipeTitle)
            }
            HStack {
                TextField("Prompt", text: $draft.recipePrompt, axis: .vertical)
                    .lineLimit(1...3)
                Button("Add Recipe", action: addRecipe)
                    .disabled(newRecipe == nil)
            }
            ForEach(model.chatRecipes.filter { !$0.isBuiltIn }) { recipe in
                removableRow("\(recipe.slash) · \(recipe.title)", removalLabel: "Remove recipe \(recipe.slash)") {
                    _ = model.saveChatRecipes(model.chatRecipes.filter { $0.id != recipe.id })
                }
            }
        }
        .disabled(!model.storageReady)
        if let message = draft.recipeMessage {
            Text(message).foregroundStyle(.secondary)
        }
    }

    private var newRecipe: ChatRecipe? {
        let slug = draft.recipeSlash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let slash = slug.hasPrefix("/") ? slug : "/" + slug
        let title = draft.recipeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.recipePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard slash.range(of: #"^/[a-z0-9]+(?:-[a-z0-9]+)*$"#, options: .regularExpression) != nil,
              !title.isEmpty, !prompt.isEmpty, !model.chatRecipes.contains(where: { $0.slash == slash }) else { return nil }
        return ChatRecipe(id: slash, slash: slash, title: title, prompt: prompt)
    }

    private func addRecipe() {
        guard let recipe = newRecipe, model.saveChatRecipes(model.chatRecipes + [recipe]) else { return }
        draft.recipeSlash = ""
        draft.recipeTitle = ""
        draft.recipePrompt = ""
    }
}

private func removableRow(_ title: String, removalLabel: String, remove: @escaping () -> Void) -> some View {
    HStack {
        Text(title)
        Spacer()
        Button(action: remove) {
            Label(removalLabel, systemImage: "minus.circle").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(removalLabel)
    }
}
