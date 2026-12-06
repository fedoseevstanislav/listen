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
                            .disabled(model.isRecording || model.changingRecording)
                        if draft.exportDraft != settings.exportFolder {
                            Button("Apply", action: applyExport)
                                .disabled(!canApplyExport)
                        }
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
                        credentialField("AssemblyAI API Key", saveTitle: "Save AssemblyAI Key",
                                        value: $draft.assemblyKey, account: "assemblyai",
                                        saved: settings.hasSavedAssemblyAIKey)
                    }
                }
                Section("Notes & Chat") {
                    Picker("Engine", selection: $settings.notesEngine) {
                        ForEach(NotesEngine.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if settings.notesEngine == .compatible {
                        TextField("Chat Completions URL", text: $settings.compatibleEndpoint)
                        TextField("Model", text: $settings.compatibleModel)
                        credentialField("OpenAI-compatible API Key", saveTitle: "Save API Key",
                                        value: $draft.openAIKey, account: "openai-compatible",
                                        saved: settings.hasOpenAIKey)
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
            .onDisappear { draft.credentialMessage = nil }
            .tabItem { Label("Engines", systemImage: "cpu") }

            Form {
                Section("1. Enable Dictation") {
                    Toggle("Enable Global Shortcut", isOn: $settings.dictationHotkeyEnabled)
                        .onChange(of: settings.dictationHotkeyEnabled) { model.configureDictationHotkey() }
                }
                Section("2. Choose a Shortcut and Behavior") {
                    ShortcutRecorderRow(model: model)
                    Picker("Behavior", selection: $settings.dictationMode) {
                        ForEach(DictationMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if let error = model.hotkeyError { Text(error).foregroundStyle(.secondary) }
                }
                .disabled(!settings.dictationHotkeyEnabled)
                Section("3. Allow Accessibility Access") {
                    LabeledContent("Accessibility") {
                        Text(model.dictationAccessibility ? "Allowed" : "Permission needed")
                    }
                    Text("Required to paste dictated text into other apps and for single-modifier shortcuts (like Right ⌥) to trigger while other apps are focused.")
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

            calendarsSettings
                .tabItem { Label("Calendars", systemImage: "calendar") }

            peopleSettings
                .tabItem { Label("People", systemImage: "person.wave.2") }
        }
        .formStyle(.grouped)
        .padding(12)
        .frame(minWidth: 520, idealWidth: 540, minHeight: 540, idealHeight: 580, maxHeight: 680)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshDictationAccessibility()
        }
        .task {
            await model.startup()
            model.settingsDraft.exportDraft = settings.exportFolder
        }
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
                Button("Open Internet Accounts…", action: openInternetAccounts)
                    .controlSize(.small)
            }
            Section("Direct Google Calendar (OAuth)") {
                TextField("Account Label", text: $draft.googleLabel, prompt: Text("Work"))
                TextField("Google Desktop OAuth Client ID", text: $settings.googleClientID)
                    .onChange(of: settings.googleClientID) { calendar.resetGoogleClient() }
                    .disabled(!settings.googleAccounts.isEmpty || calendar.busy)
                SecureField("Client Secret", text: $draft.googleSecret,
                            prompt: Text(settings.hasGoogleClientSecret ? "Enter a replacement" : "If required"))
                    .disabled(calendar.busy)
                HStack {
                    if settings.hasGoogleClientSecret {
                        Text("Saved in Keychain").font(.caption).foregroundStyle(.secondary)
                    }
                    Button(settings.hasGoogleClientSecret ? "Replace Secret" : "Save Secret") {
                        _ = updateGoogleSecret(draft.googleSecret.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .disabled(calendar.busy || draft.googleSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if settings.hasGoogleClientSecret {
                        Button("Clear Secret", role: .destructive) { _ = updateGoogleSecret("") }
                            .disabled(calendar.busy)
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
                ForEach(settings.googleAccounts) { account in
                    HStack {
                        Text(account.label)
                        Spacer()
                        Button("Disconnect") { Task { await calendar.disconnect(account) } }
                            .disabled(calendar.busy)
                    }
                }
                if !settings.googleAccounts.isEmpty {
                    Button("Refresh Google Calendars") { Task { await calendar.refresh() } }
                        .disabled(calendar.refreshing)
                }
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
                    if !model.people.contains(where: \.isSelf) {
                        Button("Add \"Me\" Profile") {
                            Task { await model.addPersonProfile(named: "Me", isSelf: true) }
                        }
                    }
                }
                .disabled(model.enrollingProfileID != nil)
                if let message = model.settingsDraft.voiceprintMessage {
                    Text(message).foregroundStyle(.secondary)
                }
            }
            LabeledContent("Voiceprint Match Threshold") {
                HStack {
                    Slider(value: $settings.voiceprintMatchThreshold, in: VoiceprintStore.thresholdRange, step: 0.01)
                        .accessibilityLabel("Voiceprint Match Threshold")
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
            Button(draft.editingPerson == nil ? "Add" : "Save") {
                let name = draft.personName
                let person = draft.editingPerson
                Task {
                    if let person { await model.renamePersonProfile(person, to: name) }
                    else { await model.addPersonProfile(named: name) }
                }
            }
            .disabled(draft.personName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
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
                Button("Import Audio…") { chooseVoiceSample(for: person) }
                Button("Rename…") { editPersonName(person) }
                Button("Delete Profile", role: .destructive) {
                    Task { await model.deleteProfile(person) }
                }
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
        return Section("Local LLM (Loopback Only)") {
            HStack {
                TextField("Model", text: $settings.localLLMModel)
                if !model.availableLocalModels.isEmpty {
                    Menu("Installed Models") {
                        ForEach(model.availableLocalModels, id: \.self) { name in
                            Button {
                                settings.localLLMModel = name
                            } label: {
                                if name == settings.localLLMModel { Label(name, systemImage: "checkmark") }
                                else { Text(name) }
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .fixedSize()
                }
                Button("Refresh") { Task { await model.refreshLocalModels() } }
                    .controlSize(.small)
                    .disabled(model.loadingLocalModels)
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
            guard url.path != model.settings.exportFolder else {
                model.settingsDraft.exportDraft = model.settings.exportFolder
                model.validateExport(model.settings.exportFolder)
                return
            }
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
                    if recorder.isRecording {
                        Button("Cancel") { recorder.stop() }
                    }
                    Menu("Presets") {
                        ForEach([DictationShortcut.rightOption, .optionSpace, .controlSpace, .optionD],
                                id: \.self) { shortcut in
                            Button(shortcut.displayName) {
                                model.settings.dictationShortcut = shortcut
                                model.configureDictationHotkey()
                            }
                        }
                    }
                    .disabled(recorder.isRecording)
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
