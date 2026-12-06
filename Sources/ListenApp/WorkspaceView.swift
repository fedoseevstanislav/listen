import AppKit
import ListenCore
import SwiftUI

struct WorkspaceView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selectedID) {
                let events = model.calendar.events.filter { !$0.isAllDay && $0.endsAt > Date() }
                if !events.isEmpty {
                    Section("Upcoming") {
                        ForEach(events.prefix(8)) { event in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(event.title).lineLimit(1)
                                Text(event.startsAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                Section("Recent Meetings") {
                    ForEach(model.meetings, id: \.meetingID) { meeting in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(meeting.title).lineLimit(1)
                                Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if meeting.privacyMode {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Privacy Mode")
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(meeting.meetingID)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if let warning = model.error {
                    alertBar(warning, dismissible: true)
                } else if let warning = model.exportError {
                    alertBar(warning, dismissible: false)
                }
                if let prompt = model.prompt, !model.isRecording {
                    promptBar(prompt)
                }
                if let document = model.currentDocument {
                    HSplitView {
                        editor(document).frame(minWidth: 300)
                        if model.showTranscript { transcript(document).frame(minWidth: 230, idealWidth: 300) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if model.showChat {
                        Divider()
                        TranscriptChat(model: model, document: document)
                    }
                } else {
                    welcome
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(.background)
            .toolbar {
                if model.currentDocument != nil {
                    ToolbarItemGroup {
                        Toggle(isOn: $model.showTranscript) {
                            Label("Transcript", systemImage: "text.alignleft")
                        }
                        .toggleStyle(.button)
                        .labelStyle(.iconOnly)
                        .help("Transcript")
                        Toggle(isOn: $model.showChat) {
                            Label("Chat", systemImage: "bubble.left")
                        }
                        .toggleStyle(.button)
                        .labelStyle(.iconOnly)
                        .help("Chat with Transcript")
                    }
                }
                ToolbarItem {
                    Toggle(isOn: $model.privacyMode) {
                        HStack(spacing: 6) {
                            Image(systemName: model.privacyMode ? "lock.fill" : "lock.open")
                                .frame(width: 16, alignment: .center)
                                .accessibilityHidden(true)
                            Text("Privacy Mode")
                        }
                        .frame(width: 112)
                    }
                    .toggleStyle(.button)
                    .disabled(model.isRecording || model.changingRecording)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            if model.isRecording { await model.stop() }
                            else { await model.start(privacy: model.privacyMode) }
                        }
                    } label: {
                        Label(model.isRecording ? "Stop" : "Start",
                              systemImage: model.isRecording ? "stop.fill" : "record.circle")
                            .labelStyle(.titleAndIcon)
                            .frame(width: 96)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(model.isRecording ? .red : .accentColor)
                    .disabled(model.changingRecording)
                    .help(status)
                }
            }
        }
        .navigationTitle("Listen")
        .frame(minWidth: 770, minHeight: 470)
        .task(id: model.selectedID) { await model.select(model.selectedID) }
    }

    private var welcome: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text("Welcome to Listen").font(.largeTitle.weight(.semibold))
                Text("Record a meeting or choose one from the sidebar.")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("Start Recording", systemImage: "record.circle") {
                    Task { await model.start(privacy: model.privacyMode) }
                }
                .buttonStyle(.borderedProminent)
                Button("Start Private Recording", systemImage: "lock.fill") {
                    Task { await model.start(privacy: true) }
                }
                .buttonStyle(.bordered)
            }
            .disabled(model.isRecording || model.changingRecording)
            setupChecklist
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private var setupChecklist: some View {
        let settings = model.settings
        let transcriptionReady = settings.speechEngine == .parakeet || model.hasAssemblyAIKey
        let transcriptionStatus = settings.speechEngine == .parakeet ? "On-device Parakeet Ultra" : "AssemblyAI configured"
        let dictationEnabled = settings.dictationHotkeyEnabled
        let calendarCount = settings.googleAccounts.count + (settings.appleCalendar ? 1 : 0)

        return VStack(alignment: .leading, spacing: 0) {
            Text(transcriptionReady ? "Ready to Record" : "Setup")
                .font(.headline)
                .padding(.bottom, 4)
            setupRow("Transcription", configured: transcriptionReady, required: true) {
                Text(transcriptionReady ? transcriptionStatus : "Add an AssemblyAI key or use on-device mode")
            } actions: {
                if !transcriptionReady {
                    SettingsLink { Text("Add Key…") }
                    Button("Use Local", action: model.useLocalParakeet)
                }
            }
            Divider()
            setupRow("Dictation", configured: dictationEnabled) {
                Text(dictationEnabled ? settings.dictationShortcut.displayName : "Optional · Global shortcut off")
            } actions: {
                if !dictationEnabled || model.hotkeyError != nil || !model.dictationAccessibility {
                    SettingsLink { Text("Set Up…") }
                }
            }
            Divider()
            setupRow("Calendars", configured: calendarCount > 0) {
                if calendarCount > 0 { Text("\(calendarCount) connected") }
                else { Text("Optional · Auto-detect meetings") }
            } actions: {
                if calendarCount == 0 {
                    SettingsLink { Text("Connect…") }
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 480)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func setupRow<Subtitle: View, Actions: View>(
        _ title: LocalizedStringKey, configured: Bool, required: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle, @ViewBuilder actions: () -> Actions
    ) -> some View {
        let icon = configured ? "checkmark.circle.fill" : (required ? "exclamationmark.circle.fill" : "circle")
        let color: Color = configured ? .green : (required ? .orange : .secondary)

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                subtitle()
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            HStack(spacing: 6, content: actions)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 8)
    }

    private func alertBar(_ warning: String, dismissible: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                Text(warning)
                Spacer()
                if dismissible {
                    if warning.localizedCaseInsensitiveContains("Settings")
                        || (warning.localizedCaseInsensitiveContains("AssemblyAI")
                            && warning.localizedCaseInsensitiveContains("key")) {
                        SettingsLink { Text("Open Settings…") }
                    }
                    Button("Dismiss", systemImage: "xmark") { model.error = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }

    private var status: String {
        if model.changingRecording {
            return model.captureState == .finalizing ? "Finishing" : "Please wait"
        }
        switch model.captureState {
        case .idle: return "Ready"
        case .armed: return "Ready to start"
        case .recordingTap, .recordingSCKit: return "Recording"
        case .reconnectingTap: return "Reconnecting audio"
        case .degradedMicOnly: return "Microphone only"
        case .finalizing: return "Finishing"
        }
    }

    private func promptBar(_ prompt: MeetingPrompt) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: prompt.event == nil ? "mic" : "calendar")
                    .foregroundStyle(.secondary)
                Text(prompt.title).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                Button("Start Standard") { Task { await model.start(privacy: false) } }
                Button("Start Privacy") { Task { await model.start(privacy: true) } }
                Button("Dismiss") { Task { await model.dismissPrompt() } }
            }
            .disabled(model.changingRecording)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }

    private func editor(_ document: MeetingDocument) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(document.manifest.title).font(.largeTitle.weight(.semibold))
                Text(document.manifest.startedAt.formatted(date: .long, time: .shortened))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button("Enhance Notes", systemImage: "sparkles") {
                    Task { await model.enhance(document) }
                }
                .controlSize(.small)
                .disabled(document.enhancing || model.aiBlocked(for: document) || model.settings.notesEngine == .local)
                if model.aiBlocked(for: document) {
                    Label("Cloud AI blocked", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                }
                if document.enhancing { ProgressView().controlSize(.small) }
            }
            if model.showsScreenshotControls(for: document) || !document.screenshotURLs.isEmpty {
                screenshots(document)
            }
            Divider()
            ZStack(alignment: .topLeading) {
                if document.notes.isEmpty {
                    Text("Write a note…")
                        .foregroundStyle(.secondary)
                        .padding(.leading, 5)
                        .padding(.top, 1)
                        .allowsHitTesting(false)
                }
                TextEditor(text: Binding(get: { document.notes }, set: { model.editNotes($0, in: document) }))
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel("Meeting notes")
                    .disabled(model.captureState == .finalizing)
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func screenshots(_ document: MeetingDocument) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("\(document.screenshotURLs.count) screenshots", systemImage: "photo.on.rectangle")
                    .font(.caption)
                Spacer()
                if model.showsScreenshotControls(for: document) {
                    Toggle("Force Screen Capture", isOn: Binding(get: { model.manualShareOverride },
                                                                 set: model.setManualShareOverride))
                        .help("Capture the main display when Listen cannot detect a shared window.")
                    if !model.screenshotAccess {
                        Button("Allow Screen Recording…", action: model.requestScreenshotAccess)
                    }
                }
            }
            if model.showsScreenshotControls(for: document), let error = model.screenshotError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            if !document.screenshotURLs.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(document.screenshotURLs, id: \.self) { url in
                            if let image = NSImage(contentsOf: url) {
                                Image(nsImage: image)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 96, height: 54)
                                    .accessibilityLabel("Screenshot")
                            }
                        }
                    }
                }
                .frame(height: 58)
            }
        }
    }

    private func transcript(_ document: MeetingDocument) -> some View {
        @Bindable var document = document
        return VStack(alignment: .leading, spacing: 12) {
            Text(document.manifest.endedAt == nil ? "Live Transcript" : "Transcript").font(.headline)
            if document.turns.isEmpty {
                Text("Transcript will appear here.").foregroundStyle(.secondary).font(.callout)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(document.turns.sorted { $0.startSec < $1.startSec }, id: \.turnID) { turn in
                            VStack(alignment: .leading, spacing: 4) {
                                speakerMenu(for: turn, in: document)
                                Text(turn.text)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
            }
        }
        .padding(18)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .alert("New Person", isPresented: Binding(
            get: { document.newPersonCluster != nil },
            set: { if !$0 { document.newPersonCluster = nil } }
        )) {
            TextField("Name", text: $document.newPersonName)
            Button("Cancel", role: .cancel) {}
            Button("Assign") {
                guard let cluster = document.newPersonCluster else { return }
                let name = document.newPersonName
                Task { await model.labelSpeaker(cluster, in: document, newName: name) }
            }
            .disabled(document.newPersonName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func speakerMenu(for turn: TranscriptTurn, in document: MeetingDocument) -> some View {
        Menu(turn.speaker) {
            Button("This is Me") {
                Task { await model.labelSpeaker(turn.speakerGroup, in: document) }
            }
            ForEach(model.people.filter { !$0.isSelf }) { person in
                Button(person.displayName) {
                    Task { await model.labelSpeaker(turn.speakerGroup, in: document, person: person) }
                }
            }
            Button("New Person…") {
                document.newPersonName = ""
                document.newPersonCluster = turn.speakerGroup
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.caption.weight(.semibold))
        .disabled(!model.canLabelSpeakers || document.editingSpeaker
                  || (document.manifest.endedAt == nil && model.changingRecording))
    }
}

private struct TranscriptChat: View {
    let model: AppModel
    @Bindable var document: MeetingDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chat with Transcript").font(.headline)
            if model.aiBlocked(for: document) || model.settings.notesEngine == .local {
                Text(model.aiBlocked(for: document) ? "Cloud AI is blocked for this meeting." : "Choose an AI engine in Settings to use chat.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                if !document.chat.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(document.chat.enumerated()), id: \.offset) { _, message in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(message.role == .user ? "You" : "Listen").font(.caption.weight(.semibold))
                                    Text(message.content).textSelection(.enabled)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                }
                HStack {
                    TextField("Ask about this meeting", text: $document.chatQuestion).onSubmit(send)
                    if document.asking { ProgressView().controlSize(.small) }
                    Button("Send", action: send).disabled(document.asking || document.chatQuestion.isEmpty)
                }
            }
        }
        .padding(16)
    }

    private func send() {
        guard !document.chatQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !document.asking else { return }
        let message = document.chatQuestion
        document.chatQuestion = ""
        Task { await model.ask(message, in: document) }
    }
}
