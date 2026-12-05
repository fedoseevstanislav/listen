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
                captureBar
                if let warning = model.error ?? model.exportError {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.circle")
                        Text(warning)
                        Spacer()
                        if model.error != nil {
                            Button("Dismiss", systemImage: "xmark") { model.error = nil }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                        }
                    }
                    .font(.callout)
                    .padding(12)
                    .background(.quaternary)
                }
                if let prompt = model.prompt, !model.isRecording {
                    promptBar(prompt)
                }
                Divider()
                if let document = model.currentDocument {
                    HSplitView {
                        editor(document).frame(minWidth: 300)
                        if model.showTranscript { transcript(document).frame(minWidth: 230, idealWidth: 300) }
                    }
                    if model.showChat {
                        Divider()
                        TranscriptChat(model: model, document: document)
                    }
                } else {
                    ContentUnavailableView("No Meeting Selected", systemImage: "note.text",
                                           description: Text("Start a recording or choose a recent meeting."))
                }
            }
            .background(.background)
        }
        .navigationTitle("Listen")
        .frame(minWidth: 770, minHeight: 470)
        .task(id: model.selectedID) { await model.select(model.selectedID) }
    }

    private var captureBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle().fill(model.isRecording ? Color.red : Color.secondary).frame(width: 6, height: 6)
                Text(status).font(.caption.weight(.medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.quaternary, in: Capsule())
            Spacer()
            Picker("Capture Mode", selection: $model.captureMode) {
                Text("Online Solo").tag(CaptureMode.onlineSolo)
                Text("Online Shared Mic").tag(CaptureMode.onlineSharedMic)
                Text("Offline Room").tag(CaptureMode.offlineRoom)
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.isRecording || model.changingRecording)
            Toggle(isOn: $model.privacyMode) {
                Label("Privacy Mode", systemImage: model.privacyMode ? "lock.fill" : "lock.open")
            }
            .toggleStyle(.button)
            .disabled(model.isRecording || model.changingRecording)
            Button(model.isRecording ? "Stop" : "Start") {
                Task {
                    if model.isRecording { await model.stop() }
                    else { await model.start(privacy: model.privacyMode) }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.changingRecording)
        }
        .padding(12)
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
        .padding(12)
        .background(.quaternary)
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
                .disabled(document.enhancing || model.aiBlocked(for: document) || model.settings.notesEngine == .local)
                if model.aiBlocked(for: document) {
                    Label("Cloud AI blocked", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                }
                if document.enhancing { ProgressView().controlSize(.small) }
                Spacer()
                Toggle(isOn: $model.showTranscript) {
                    Label("Live Transcript", systemImage: "text.alignleft")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help("Live Transcript")
                Toggle(isOn: $model.showChat) {
                    Label("Chat with Transcript", systemImage: "bubble.left")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help("Chat with Transcript")
            }
            if model.showsScreenshotControls(for: document) || !document.screenshotURLs.isEmpty {
                screenshots(document)
            }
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
        .padding(24)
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
        .background(.quaternary.opacity(0.25))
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
