import AppKit
import ListenCore
import SwiftUI

struct WorkspaceView: View {
    @Bindable var model: AppModel
    @FocusState private var focusedTitle: MeetingID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel) {
        self.model = model
    }

    var body: some View {
        let chatBlocked = model.currentDocument.map { model.aiBlocked(for: $0) } ?? false
        NavigationSplitView {
            sidebar
        } detail: {
            VStack(spacing: 0) {
                if let warning = model.error {
                    alertBar(warning) { model.error = nil }
                } else if let warning = model.exportError {
                    alertBar(warning)
                }
                if let warning = model.dictationError, warning != model.error {
                    alertBar(warning, dismiss: model.dismissDictationError)
                }
                if let warning = model.hotkeyError {
                    alertBar(warning, opensListenSettings: true)
                }
                if let prompt = model.prompt, !model.isRecording {
                    promptBar(prompt)
                }
                if let document = model.currentDocument {
                    Divider()
                    HSplitView {
                        editor(document).frame(minWidth: 300)
                        if model.showTranscript { transcript(document).frame(minWidth: 230, idealWidth: 300) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    if model.showChat && !chatBlocked {
                        Divider()
                        TranscriptChat(model: model, document: document)
                            .id(document.manifest.meetingID)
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
                        .disabled(chatBlocked)
                    }
                }
                ToolbarItem {
                    Toggle(isOn: $model.privacyMode) {
                        HStack(spacing: 6) {
                            Image(systemName: model.privacyMode ? "lock.fill" : "lock.open")
                                .frame(width: 16, alignment: .center)
                                .accessibilityHidden(true)
                            Text("Privacy Mode")
                                .lineLimit(1)
                        }
                        .fixedSize()
                        .padding(.horizontal, 4)
                    }
                    .toggleStyle(.button)
                    .disabled(model.isRecording || model.changingRecording)
                }
                if model.recordingMeetingID != nil {
                    ToolbarItem(placement: .primaryAction) {
                        RecordingHUD(model: model)
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if model.recordingMeetingID != nil {
                        Button {
                            Task {
                                if model.isPaused { await model.resumeRecording() }
                                else { await model.pauseRecording() }
                            }
                        } label: {
                            Label(model.isPaused ? "Resume" : "Pause",
                                  systemImage: model.isPaused ? "play.fill" : "pause.fill")
                                .font(.callout.weight(.semibold))
                                .frame(width: 84, height: 26)
                        }
                        .labelStyle(.titleAndIcon)
                        .disabled(model.changingRecording)
                        .help(model.isPaused ? "Resume Recording" : "Pause Recording")
                    }
                    Button {
                        Task {
                            if model.isRecording { await model.stop() }
                            else { await model.start(privacy: model.privacyMode) }
                        }
                    } label: {
                        Label(model.isRecording ? "Stop" : "Start",
                              systemImage: model.isRecording ? "stop.fill" : "record.circle")
                            .frame(width: 96, height: 26)
                    }
                    .buttonStyle(RecordingButtonStyle(
                        tint: model.isRecording ? Color(red: 0.78, green: 0.10, blue: 0.14) : .accentColor
                    ))
                    .disabled(model.changingRecording)
                    .help(status)
                }
            }
        }
        .navigationTitle("Listen")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .frame(minWidth: 770, minHeight: 470)
        .background {
            TitlebarSeparatorHider().frame(width: 0, height: 0)
        }
        .task(id: model.selectedID) { await model.select(model.selectedID) }
        .alert("Delete Meeting?", isPresented: Binding(
            get: { model.pendingDeleteMeeting != nil },
            set: { if !$0 { model.pendingDeleteMeeting = nil } }
        ), presenting: model.pendingDeleteMeeting) { meeting in
            Button("Cancel", role: .cancel) {}
            Button("Delete Meeting", role: .destructive) {
                Task { await model.deleteMeeting(meeting) }
            }
            .disabled(!model.canDeleteMeeting(meeting))
        } message: { meeting in
            Text("Permanently delete “\(meeting.title)” and its local audio archive?")
        }
        .onChange(of: focusedTitle) { previous, _ in
            if let previous { model.submitTitle(for: previous) }
        }
        .onChange(of: chatBlocked) { _, blocked in
            if blocked { model.showChat = false }
        }
    }

    private var sidebar: some View {
        let query = model.meetingSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let meetings = query.isEmpty ? model.meetings
            : model.meetings.filter { $0.title.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 0) {
            TextField("Search meetings", text: $model.meetingSearchQuery)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .padding(8)
            List(selection: $model.selectedID) {
                let events = model.calendar.events.filter { !$0.isAllDay && $0.endsAt > Date() }
                if !events.isEmpty {
                    Section("Upcoming") {
                        ForEach(events.prefix(8)) { event in
                            Button {
                                Task { await model.startRecording(calendarEvent: event) }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(event.title).lineLimit(1)
                                    Text(event.startsAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isRecording || model.changingRecording)
                            .help("Click to start recording")
                        }
                    }
                }
                Section("Recent Meetings") {
                    ForEach(meetings, id: \.meetingID) { meeting in
                        let date = meeting.startedAt.formatted(date: .abbreviated, time: .shortened)
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(meeting.title).lineLimit(1)
                                if meeting.title != date {
                                    Text(date).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if meeting.meetingID == model.recordingMeetingID {
                                Circle().fill(model.isPaused ? Color.secondary : .red).frame(width: 7, height: 7)
                                    .accessibilityLabel(model.isPaused ? "Paused" : "Recording")
                            }
                            if meeting.privacyMode {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Privacy Mode")
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(meeting.meetingID)
                        .contextMenu {
                            Button("Reveal in Finder") {
                                guard let url = model.directory(for: meeting) else { return }
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                            Button("Delete Meeting…", role: .destructive) {
                                model.pendingDeleteMeeting = meeting
                            }
                            .disabled(!model.canDeleteMeeting(meeting))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
    }

    private var welcome: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text("Welcome to Listen").font(.largeTitle.weight(.semibold))
                Text("Record a meeting or choose one from the sidebar.")
                    .foregroundStyle(.secondary)
            }
            Button {
                Task { await model.start(privacy: model.privacyMode) }
            } label: {
                Label("Start Recording", systemImage: model.privacyMode ? "lock.fill" : "record.circle")
                    .padding(.horizontal, 12)
                    .frame(height: 26)
            }
            .buttonStyle(RecordingButtonStyle())
            .disabled(model.isRecording || model.changingRecording)
            setupChecklist
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func alertBar(_ warning: String, opensListenSettings: Bool = false, dismiss: (() -> Void)? = nil) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                Text(warning)
                Spacer()
                if let url = systemSettingsURL(for: warning) {
                    Button("Open Settings…") { NSWorkspace.shared.open(url) }
                } else if opensListenSettings || warning.localizedCaseInsensitiveContains("in Settings")
                            || warning.localizedCaseInsensitiveContains("AssemblyAI credential") {
                    SettingsLink { Text("Open Settings…") }
                }
                if let dismiss {
                    Button("Dismiss", systemImage: "xmark", action: dismiss)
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

    private func systemSettingsURL(for warning: String) -> URL? {
        guard warning.localizedCaseInsensitiveContains("System Settings") else { return nil }
        let securityPane = "x-apple.systempreferences:com.apple.preference.security"
        if warning.localizedCaseInsensitiveContains("microphone") {
            return URL(string: securityPane + "?Privacy_Microphone")
        }
        if warning.localizedCaseInsensitiveContains("screen") {
            return URL(string: securityPane + "?Privacy_ScreenCapture")
        }
        if warning.localizedCaseInsensitiveContains("accessibility") {
            return URL(string: securityPane + "?Privacy_Accessibility")
        }
        return URL(string: securityPane)
    }

    private var status: String {
        if model.changingRecording {
            return model.captureState == .finalizing ? "Finishing" : "Please wait"
        }
        if model.isPaused { return "Paused" }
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
                Button("Start Recording") { Task { await model.start(privacy: model.privacyMode) } }
                    .buttonStyle(.borderedProminent)
                Button("Dismiss") { Task { await model.dismissPrompt() } }
            }
            .disabled(model.changingRecording)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }

    private func editor(_ document: MeetingDocument) -> some View {
        @Bindable var document = document
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                TextField("Meeting Title", text: Binding(
                    get: { document.titleDraft ?? document.manifest.title },
                    set: { model.editTitle($0, in: document) }
                ))
                .font(.largeTitle.weight(.semibold))
                .textFieldStyle(.plain)
                .focused($focusedTitle, equals: document.manifest.meetingID)
                .disabled(!model.canEditTitle(for: document))
                .onSubmit { model.submitTitle(for: document.manifest.meetingID) }
                Text(document.manifest.startedAt.formatted(date: .long, time: .shortened))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { editorActions(document) }
                VStack(alignment: .leading, spacing: 6) { editorActions(document) }
            }
            if !document.screenshotURLs.isEmpty || (model.canControlScreenCapture(for: document)
                && (model.screenShareDetected || model.manualShareOverride)) {
                screenshots(document)
            }
            Divider()
            HStack {
                Text("Notes").font(.headline)
                Spacer()
                copyButton(copied: $document.copiedNotes) { document.notes }
                    .disabled(document.notes.isEmpty)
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
        .padding(.horizontal, 36)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func editorActions(_ document: MeetingDocument) -> some View {
        if document.manifest.endedAt != nil && !model.isRecording && !model.changingRecording {
            Button("Continue Recording", systemImage: "record.circle") {
                Task { await model.continueMeeting(document) }
            }
            .controlSize(.small)
            .disabled(document.reanalyzing || document.editingSpeaker)
        }
        Button("Enhance Notes", systemImage: "sparkles") {
            Task { await model.enhance(document) }
        }
        .controlSize(.small)
        .disabled(!model.canEnhance(document))
        if model.aiBlocked(for: document) {
            Label("Cloud AI blocked", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
        } else if model.aiDisabledLocalOnly(for: document) {
            Label("Local notes only", systemImage: "note.text").font(.caption).foregroundStyle(.secondary)
        }
        if document.enhancing { ProgressView().controlSize(.small) }
        if model.canReanalyzeSpeakers(for: document) {
            Button("Re-analyze Speakers", systemImage: "arrow.clockwise") {
                Task { await model.reanalyzeSpeakers(for: document) }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(document.reanalyzing || document.editingSpeaker)
            if document.reanalyzing {
                ProgressView().controlSize(.small).accessibilityLabel("Re-analyzing speakers")
            }
        }
        if model.canControlScreenCapture(for: document) {
            screenCaptureMenu
        }
    }

    private var screenCaptureMenu: some View {
        Menu {
            screenCaptureOption("Auto (on screen share)", forced: false)
            screenCaptureOption("Always capture display changes", forced: true)
            if !model.screenshotAccess {
                Divider()
                Button("Allow Screen Recording…", action: model.requestScreenshotAccess)
            }
        } label: {
            Label("Screen Capture", systemImage: "display")
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help("Captures slides automatically when screen sharing is detected.")
    }

    private func screenCaptureOption(_ title: LocalizedStringKey, forced: Bool) -> some View {
        Button {
            model.setManualShareOverride(forced)
        } label: {
            if model.manualShareOverride == forced { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func screenshots(_ document: MeetingDocument) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if document.screenshotURLs.isEmpty {
                Label(model.screenShareDetected ? "Screen sharing detected" : "Display capture enabled",
                      systemImage: "photo.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("\(document.screenshotURLs.count) screenshots", systemImage: "photo.on.rectangle")
                    .font(.caption)
            }
            if model.canControlScreenCapture(for: document), let error = model.screenshotError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            if !document.screenshotURLs.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(document.screenshotURLs, id: \.self) { url in
                            if let image = NSImage(contentsOf: url) {
                                Button {
                                    NSWorkspace.shared.open(url)
                                } label: {
                                    Image(nsImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 96, height: 54)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Screenshot")
                                .help("Open screenshot in Preview")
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
        let isActiveMeeting = model.recordingMeetingID == document.manifest.meetingID
        let paragraphs = TranscriptParagraph.coalescing(document.turns)
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(isActiveMeeting ? "Live Transcript" : "Transcript").font(.headline)
                    Spacer(minLength: 4)
                    copyButton(copied: $document.copiedTranscript) {
                        paragraphs.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n\n")
                    }
                    .disabled(paragraphs.isEmpty)
                    if !document.turns.isEmpty {
                        Button("Latest", systemImage: "arrow.down") {
                            document.followLiveTranscript = true
                            scrollToLatest(proxy)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Jump to Latest")
                    }
                }
                if document.turns.isEmpty {
                    Text("Transcript will appear here.").foregroundStyle(.secondary).font(.callout)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(paragraphs) { paragraph in
                                VStack(alignment: .leading, spacing: 4) {
                                    speakerMenu(for: paragraph, in: document)
                                    Text(paragraph.text).lineSpacing(3)
                                }
                            }
                            Color.clear.frame(height: 1).id("transcript-bottom")
                        }
                        .padding(.top, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    .scrollIndicators(.visible)
                    .clipped()
                    .onScrollPhaseChange { _, phase, context in
                        let geometry = context.geometry
                        if phase == .interacting {
                            document.transcriptScrollStart = geometry.contentOffset.y
                        } else if phase == .idle {
                            defer { document.transcriptScrollStart = nil }
                            guard let start = document.transcriptScrollStart else { return }
                            let remaining = geometry.contentSize.height - geometry.visibleRect.maxY
                            if remaining <= 12 { document.followLiveTranscript = true }
                            else if geometry.contentOffset.y < start { document.followLiveTranscript = false }
                        } else if phase == .animating {
                            document.transcriptScrollStart = nil
                        }
                    }
                    .onChange(of: TranscriptTail(document.turns), initial: true) {
                        guard isActiveMeeting, document.followLiveTranscript,
                              document.transcriptScrollStart == nil else { return }
                        scrollToLatest(proxy)
                    }
                    .onChange(of: isActiveMeeting) {
                        if isActiveMeeting, document.followLiveTranscript { scrollToLatest(proxy) }
                    }
                    .onDisappear { document.transcriptScrollStart = nil }
                }
            }
        }
        .id(document.manifest.meetingID)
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

    private func copyButton(copied: Binding<Bool>, text: @escaping () -> String) -> some View {
        Button(copied.wrappedValue ? "Copied" : "Copy",
               systemImage: copied.wrappedValue ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(text(), forType: .string) else { return }
            copied.wrappedValue = true
            Task {
                try? await Task.sleep(for: .milliseconds(1_500))
                copied.wrappedValue = false
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(copied.wrappedValue)
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            proxy.scrollTo("transcript-bottom", anchor: .bottom)
        }
    }

    private struct TranscriptTail: Equatable {
        let count: Int
        let lastID: String?
        let lastText: String?

        init(_ turns: [TranscriptTurn]) {
            count = turns.count
            lastID = turns.last?.turnID
            lastText = turns.last?.text
        }
    }

    private func speakerMenu(for paragraph: TranscriptParagraph, in document: MeetingDocument) -> some View {
        Menu(paragraph.speaker) {
            Button("This is Me") {
                Task { await model.labelSpeaker(paragraph.speakerGroup, in: document) }
            }
            ForEach(model.people.filter { !$0.isSelf }) { person in
                Button(person.displayName) {
                    Task { await model.labelSpeaker(paragraph.speakerGroup, in: document, person: person) }
                }
            }
            Button("New Person…") {
                document.newPersonName = ""
                document.newPersonCluster = paragraph.speakerGroup
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.caption.weight(.semibold))
        .disabled(!model.canLabelSpeakers || document.editingSpeaker || document.reanalyzing
                  || (document.manifest.endedAt == nil && model.changingRecording))
    }
}

private struct TitlebarSeparatorHider: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ProbeView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window, window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
    }

    private final class ProbeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titlebarSeparatorStyle = .none
        }
    }
}

private struct RecordingButtonStyle: ButtonStyle {
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration, tint: tint)
    }

    private struct Content: View {
        let configuration: Configuration
        let tint: Color
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let foreground: Color = tint == .accentColor
                ? Color(nsColor: .alternateSelectedControlTextColor)
                : .white
            configuration.label
                .labelStyle(.titleAndIcon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(foreground)
                .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .brightness(configuration.isPressed ? -0.1 : 0)
                .opacity(isEnabled ? 1 : 0.55)
        }
    }
}

private struct RecordingHUD: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barWeights = [0.46, 0.73, 1.0, 0.79, 0.48]

    var body: some View {
        let elapsed = model.recordingElapsedSec
        let seconds = Int(elapsed)
        let timer = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        let level = max(model.micLevel, model.systemLevel)
        let paused = model.isPaused
        HStack(spacing: 8) {
            Circle().fill(paused ? Color.secondary : .red)
                .frame(width: 8, height: 8)
                .opacity(paused || reduceMotion ? 1 : 0.74 + 0.26 * cos(elapsed * .pi * 1.6))
            Text(timer).font(.system(.callout, design: .monospaced).weight(.semibold))
                .frame(minWidth: 42)
                .fixedSize()
            Group {
                if paused {
                    Text("Paused").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 2) {
                        ForEach(Self.barWeights.indices, id: \.self) { index in
                            let motion = reduceMotion ? 1 : 0.76 + 0.24 * sin(elapsed * 17 + Double(index) * 1.7)
                            Capsule().fill(.red)
                                .frame(width: 3, height: 3 + 13 * Self.barWeights[index] * level * motion)
                        }
                    }
                    .animation(reduceMotion ? nil : .linear(duration: 0.07), value: elapsed)
                }
            }
            .frame(width: 42, height: 16)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background((paused ? Color.secondary : .red).opacity(0.09), in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(paused ? "Paused" : "Recording")
        .accessibilityValue(Text(timer))
    }
}

private struct TranscriptChat: View {
    let model: AppModel
    @Bindable var document: MeetingDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Chat with Transcript").font(.headline)
                Spacer()
                if !document.chat.isEmpty {
                    Button("Clear") { document.chat.removeAll() }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
            if model.aiDisabledLocalOnly(for: document) {
                Text("Choose an AI engine in Settings to use chat.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                if !document.chat.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(Array(document.chat.enumerated()), id: \.offset) { index, message in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(message.role == .user ? "You" : "Listen").font(.caption.weight(.semibold))
                                        Text(message.content).textSelection(.enabled)
                                    }
                                    .id(index)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .onChange(of: document.chat.count, initial: true) { _, count in
                            if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                        }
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
