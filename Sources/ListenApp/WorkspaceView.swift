import AppKit
import ImageIO
import ListenCore
import Observation
import SwiftUI

struct WorkspaceView: View {
    @Bindable var model: AppModel
    @FocusState private var focusedTitle: MeetingID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel) {
        self.model = model
    }

    var body: some View {
        let selectedID = model.selectedID
        let searchRequest = model.meetingSearchRequest
        return VStack(spacing: 0) {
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
                editor(document)
            } else {
                categoryCanvas(searchRequest: searchRequest)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .toolbar {
            if let document = model.currentDocument {
                ToolbarItem(placement: .navigation) {
                    Button(action: model.returnToCategoryList) {
                        Label(categoryTitle, systemImage: "chevron.backward")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Back to \(categoryTitle)")
                    .keyboardShortcut("[", modifiers: .command)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    enhanceMenu(for: document)
                    if document.manifest.endedAt != nil && document.hasAudioArchive {
                        Button { model.openAudioSamples(in: document) } label: {
                            Label("Audio & Samples", systemImage: "waveform").labelStyle(.iconOnly)
                        }
                        .disabled(!model.canUseMeetingAudio(in: document))
                        .help("Play saved meeting audio and select any clip as a voice sample")
                    }
                    meetingActionsMenu(for: document)
                }
                ToolbarItemGroup {
                    Toggle(isOn: Binding(
                        get: { model.isShowingTranscript },
                        set: { _ in model.toggleInspector(.transcript) }
                    )) {
                        Label("Transcript", systemImage: "text.alignleft")
                    }
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .help(model.isShowingTranscript ? "Hide the transcript" : "Show the transcript")
                    Toggle(isOn: Binding(
                        get: { model.isShowingChat },
                        set: { _ in model.toggleInspector(.chat) }
                    )) {
                        Label("Chat", systemImage: "bubble.left")
                    }
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .help(model.isShowingChat ? "Hide chat" : "Ask questions about this meeting")
                }
            }
        }
        .inspector(isPresented: Binding(
            get: { model.showInspector && model.currentDocument != nil },
            set: { model.showInspector = $0 }
        )) {
            inspectorContent
        }
        .safeAreaInset(edge: .bottom, alignment: .center, spacing: 0) {
            VStack(spacing: 0) {
                if model.isRecording {
                    recordingTransportDock
                        .transition(.opacity)
                } else if model.currentDocument == nil {
                    workspaceDock
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.isRecording)
        }
        .background(.background)
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background { WorkspaceWindowReader(model: model).allowsHitTesting(false) }
        .task(id: selectedID) { await model.loadSelectedMeeting(selectedID) }
        .task(id: searchRequest) { await model.searchMeetingContent(searchRequest) }
        .onAppear {
            model.openWorkspaceAction = { [openWindow] in openWindow(id: "workspace") }
            model.refreshDictationAccessibility()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshDictationAccessibility()
        }
        .onDisappear { model.audioPlayer.stop() }
        .alert("Delete Meeting?", isPresented: Binding(
            get: { model.pendingDeleteMeeting != nil },
            set: { if !$0 { model.pendingDeleteMeeting = nil } }
        ), presenting: model.pendingDeleteMeeting) { meeting in
            Button("Cancel", role: .cancel) {}
                .help("Keep this meeting and its audio")
            Button("Delete Meeting", role: .destructive) {
                Task { await model.deleteMeeting(meeting) }
            }
            .disabled(!model.canDeleteMeeting(meeting))
            .help("Permanently delete the meeting and its saved audio")
        } message: { _ in
            Text("Deletes this meeting and its local audio from this Mac.")
        }
        .onChange(of: focusedTitle) { previous, _ in
            if let previous { model.submitTitle(for: previous) }
        }
    }

    @ViewBuilder
    private var inspectorContent: some View {
        if let document = model.currentDocument {
            VStack(spacing: 0) {
                Picker("Inspector", selection: $model.inspectorTab) {
                    Text("Transcript").tag(InspectorTab.transcript)
                    Text("Chat").tag(InspectorTab.chat)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)

                Divider()

                switch model.inspectorTab {
                case .transcript:
                    transcript(document)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case .chat:
                    TranscriptChat(model: model, document: document)
                        .id(document.manifest.meetingID)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .inspectorColumnWidth(min: 320, ideal: 400, max: 560)
        }
    }

    private var categoryTitle: String {
        model.activeCategory == .meetings ? "Meetings" : "Private"
    }

    private var workspaceDock: some View {
        HStack(spacing: 8) {
            dockPill {
                HStack(spacing: 4) {
                    dockTab(.meetings, title: "Meetings")
                    dockTab(.privateMeetings, title: "Private", icon: "lock.fill")
                    Divider().frame(height: 16)
                    SettingsLink {
                        Label("Settings", systemImage: "gearshape")
                            .labelStyle(.iconOnly)
                            .overlay(alignment: .topTrailing) {
                                if model.setupNeedsAttention {
                                    Circle()
                                        .fill(.orange)
                                        .frame(width: 5, height: 5)
                                        .offset(x: 3, y: -2)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(width: 30, height: 30)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(model.setupNeedsAttention ? "Setup needs attention" : "")
                    .help("Settings")
                }
            }
            recordPill
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func dockTab(_ category: MeetingCategory, title: String, icon: String? = nil) -> some View {
        let isSelected = model.activeCategory == category
        return Button { model.showCategory(category) } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .accessibilityHidden(true)
                }
                Text(title)
            }
            .fontWeight(.medium)
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(Color.accentColor.opacity(isSelected ? 0.15 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var recordPill: some View {
        let defaultPrivacy = model.settings.defaultPrivacy
        return dockPill {
            HStack(spacing: 4) {
                Button {
                    Task { await model.start(privacy: defaultPrivacy) }
                } label: {
                    Label(defaultPrivacy ? "Private" : "Record",
                          systemImage: defaultPrivacy ? "lock.fill" : "record.circle.fill")
                        .fixedSize()
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                }
                .buttonStyle(RecordingButtonStyle())
                .clipShape(Capsule())
                .accessibilityLabel(defaultPrivacy ? "Record Private Meeting" : "Record")
                .help(model.startRecordingHelp)

                Divider().frame(height: 16)

                Menu {
                    Button(defaultPrivacy ? "Record Standard Meeting" : "Record Private Meeting",
                           systemImage: defaultPrivacy ? "record.circle.fill" : "lock.fill") {
                        Task { await model.start(privacy: !defaultPrivacy) }
                    }
                } label: {
                    Label("Recording options", systemImage: "chevron.down")
                        .labelStyle(.iconOnly)
                        .font(.caption.weight(.semibold))
                        .frame(width: 26, height: 30)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Recording options")
            }
        }
        .disabled(!model.canStartRecording)
    }

    private func dockPill<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(4)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
    }

    private func categoryCanvas(searchRequest: MeetingSearchRequest?) -> some View {
        let now = Date()
        let showsCalendar = model.activeCategory == .meetings && searchRequest == nil
        let calendarCount = model.settings.googleAccounts.count + (model.settings.appleCalendar ? 1 : 0)
        let groups = MeetingDateGroup.group(model.categoryMeetings, relativeTo: now)

        return VStack(spacing: 0) {
            categoryHeader(now: now)
                .frame(maxWidth: 680)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showsCalendar {
                        if model.setupNeedsAttention {
                            setupChecklist(calendarCount: calendarCount)
                                .padding(.bottom, 16)
                        }
                        upcomingMeetings(model.calendar.events.filter { !$0.isAllDay && $0.endsAt > now },
                                         calendarCount: calendarCount)
                            .padding(.bottom, 16)
                    }
                    if groups.isEmpty {
                        categoryEmptyState(searchRequest: searchRequest)
                    } else {
                        meetingHistory(groups)
                    }
                    if !model.setupNeedsAttention {
                        Label("Ready", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 20)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .id(model.activeCategory)
        }
    }

    private func categoryHeader(now: Date) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(categoryTitle)
                    .font(.largeTitle.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if model.activeCategory == .meetings {
                    Text(now.formatted(date: .complete, time: .omitted))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search meetings", text: $model.meetingSearchQuery)
                    .textFieldStyle(.plain)
                if !model.meetingSearchQuery.isEmpty {
                    Button {
                        model.meetingSearchQuery = ""
                    } label: {
                        Label("Clear Search", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                }
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.5), in: Capsule())
            .frame(minWidth: 140, maxWidth: 210)
        }
    }

    private func upcomingMeetings(_ upcoming: [CalendarEvent], calendarCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Upcoming").font(.headline)
            canvasCard {
                if upcoming.isEmpty {
                    HStack {
                        if calendarCount > 0 {
                            Text("No upcoming meetings on your connected calendars.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Connect a calendar to see upcoming meetings here.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Connect…", action: openCalendarSettings)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                } else {
                    ForEach(upcoming.prefix(8)) { event in
                        if event.id != upcoming.first?.id {
                            Divider().padding(.horizontal, 14)
                        }
                        let start = event.startsAt.formatted(date: .abbreviated, time: .shortened)
                        let attendees = event.attendeeNames.prefix(3).joined(separator: ", ")
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(event.title).font(.body.weight(.medium)).lineLimit(1)
                                Text(attendees.isEmpty ? start : "\(start) · \(attendees)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("Record") {
                                Task { await model.startMeeting(from: event) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!model.canStartRecording)
                            .help(!model.canStartRecording ? model.startRecordingHelp
                                  : "Start recording this calendar meeting")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func categoryEmptyState(searchRequest: MeetingSearchRequest?) -> some View {
        if let searchRequest {
            if model.searchingMeetingContent {
                ProgressView("Searching meetings…")
                    .controlSize(.small)
            } else if model.storageReady {
                ContentUnavailableView.search(text: searchRequest.query)
                    .frame(maxWidth: .infinity)
            }
        } else if model.storageReady, model.activeCategory == .privateMeetings {
            Text("No private meetings yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if model.storageReady {
            Text("No meetings yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func meetingHistory(_ groups: [MeetingDateGroup: [MeetingManifest]]) -> some View {
        ForEach(MeetingDateGroup.allCases, id: \.self) { group in
            if let meetings = groups[group] {
                Section {
                    ForEach(meetings, id: \.meetingID) { meeting in
                        meetingRow(meeting)
                        Divider()
                    }
                } header: {
                    Text(group.rawValue)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                }
            }
        }
    }

    private func meetingRow(_ meeting: MeetingManifest) -> some View {
        Button { model.selectedID = meeting.meetingID } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 7) {
                    Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                    if meeting.privacyMode {
                        Image(systemName: "lock.fill")
                            .accessibilityLabel("Private meeting")
                    }
                    if meeting.status == .failed {
                        transcriptionIncompleteBadge
                    }
                    if model.isFinalizing(meeting.meetingID) {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel("Finishing transcript")
                            .help("Finishing transcript in the background")
                    } else if meeting.meetingID == model.recordingMeetingID {
                        Circle()
                            .fill(model.isPaused ? Color.secondary : .red)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel(model.isPaused ? "Paused" : "Recording")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this meeting")
        .contextMenu {
            if !meeting.privacyMode {
                revealInFinderButton(for: meeting)
            }
            Button("Delete Meeting…", systemImage: "trash", role: .destructive) {
                model.pendingDeleteMeeting = meeting
            }
            .disabled(!model.canDeleteMeeting(meeting))
            .help(model.canDeleteMeeting(meeting) ? "Review and confirm deletion of this meeting"
                  : "Wait for the recording or deletion to finish")
        }
    }

    private func canvasCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    private func openCalendarSettings() {
        model.settingsDraft.selectedTab = .calendars
        openSettings()
    }

    private func setupChecklist(calendarCount: Int) -> some View {
        let settings = model.settings
        let transcriptionReady = model.transcriptionReady
        let transcriptionStatus = settings.speechEngine == .parakeet ? settings.speechEngine.displayName : "AssemblyAI configured"
        let dictationWarning = model.dictationHotkeyWarning
        let notesEngineConfigured = model.notesEngineConfigured

        return canvasCard {
            VStack(alignment: .leading, spacing: 0) {
                Text("Setup")
                    .font(.headline)
                    .padding(.bottom, 4)
                setupRow("Meeting Transcription", configured: transcriptionReady, required: true) {
                    Text(transcriptionReady ? transcriptionStatus : "Add an AssemblyAI key or use on-device mode")
                } actions: {
                    if !transcriptionReady {
                        SettingsLink { Text("Add Key…") }
                            .help("Open Listen Settings to add an AssemblyAI key")
                        Button("Use On-Device", action: model.useLocalParakeet)
                            .help("Use Parakeet Ultra for on-device transcription")
                    }
                }
                Divider()
                setupRow("Dictation", configured: model.dictationReady, warning: dictationWarning != nil) {
                    Text(dictationWarning ?? (model.dictationReady
                        ? settings.dictationShortcut.displayName : "Optional · Global shortcut off"))
                } actions: {
                    if !model.dictationReady {
                        Button("Set Up…") {
                            model.settingsDraft.selectedTab = .dictation
                            openSettings()
                        }
                        .help("Open Listen Settings to configure dictation")
                    }
                }
                Divider()
                setupRow("Calendars", configured: calendarCount > 0) {
                    if calendarCount > 0 { Text("\(calendarCount) connected") }
                    else { Text("Optional · Auto-detect meetings") }
                } actions: {
                    if calendarCount == 0 {
                        Button("Connect…", action: openCalendarSettings)
                            .help("Open Listen Settings to connect a calendar")
                    }
                }
                Divider()
                setupRow("AI Notes & Chat", configured: notesEngineConfigured) {
                    Text(settings.notesEngine.displayName)
                } actions: {
                    if !notesEngineConfigured {
                        Button("Choose Engine…") {
                            model.settingsDraft.selectedTab = .engines
                            openSettings()
                        }
                        .help("Open Engines settings to configure AI notes and chat")
                    }
                }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func setupRow<Subtitle: View, Actions: View>(
        _ title: LocalizedStringKey, configured: Bool, required: Bool = false, warning: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle, @ViewBuilder actions: () -> Actions
    ) -> some View {
        let icon = configured ? "checkmark.circle.fill" : warning ? "exclamationmark.triangle.fill"
            : required ? "exclamationmark.circle.fill" : "circle"
        let color: Color = configured ? .green : (required || warning ? .orange : .secondary)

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
                        .help("Open the relevant macOS permission settings")
                } else if opensListenSettings || warning.localizedCaseInsensitiveContains("in Settings")
                            || warning.localizedCaseInsensitiveContains("AssemblyAI credential") {
                    SettingsLink { Text("Open Settings…") }
                        .help("Open Listen Settings")
                }
                if let dismiss {
                    Button("Dismiss", systemImage: "xmark", action: dismiss)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Dismiss this message")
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

    private var recordingTransportDock: some View {
        VStack(spacing: 8) {
            if let warning = recordingWarning {
                Label(warning.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.10), in: Capsule())
                    .background(.regularMaterial, in: Capsule())
                    .help(warning.help)
            }
            if let countdown = model.callEndCountdown {
                HStack(spacing: 8) {
                    Image(systemName: "phone.down.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("\(countdown.appName) call ended · Stopping in \(countdown.secondsRemaining)s")
                        .font(.caption.weight(.medium))
                    Button("Keep Recording") { model.keepRecordingAfterCallEnd() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    Button("Stop Now") { model.stopNowAfterCallEnd() }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.78, green: 0.10, blue: 0.14))
                        .controlSize(.mini)
                        .disabled(model.changingRecording)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
            }
            Group {
                if model.captureState == .finalizing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Finishing recording…").font(.callout.weight(.medium))
                    }
                } else {
                    HStack(spacing: 8) {
                        RecordingHUD(model: model)
                        if let recording = model.recordingMeeting {
                            if recording.privacyMode {
                                Image(systemName: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Private recording")
                                    .help("Private recording")
                            }
                            let recID = recording.meetingID
                            if model.selectedID != recID {
                                Button { model.selectedID = recID } label: {
                                    Label(recording.title, systemImage: "arrow.up.right.circle")
                                        .lineLimit(1)
                                        .frame(maxWidth: 160)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Go to recording: \(recording.title)")
                            }
                        }
                        Divider().frame(height: 20)
                        Button {
                            Task { await model.toggleRecordingPause() }
                        } label: {
                            Label(model.isPaused ? "Resume" : "Pause",
                                  systemImage: model.isPaused ? "play.fill" : "pause.fill")
                                .fixedSize()
                        }
                        .buttonStyle(.bordered)
                        .disabled(!model.canToggleRecordingPause)
                        .help(model.changingRecording ? "Wait for the recording change to finish"
                              : model.isPaused ? "Resume recording in this meeting" : "Pause capture without ending the meeting")

                        Button {
                            Task { await model.toggleRecording() }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                                .frame(minWidth: 64, minHeight: 26)
                        }
                        .buttonStyle(RecordingButtonStyle(tint: Color(red: 0.78, green: 0.10, blue: 0.14)))
                        .disabled(!model.canToggleRecording)
                        .help(model.stopRecordingHelp)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 1).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    private var recordingWarning: (title: String, help: String)? {
        switch model.captureState {
        case .reconnectingTap: return ("Reconnecting audio", "Listen is trying to restore system audio")
        case .degradedMicOnly: return ("Microphone only", "System audio is unavailable. Listen is recording the microphone")
        default: return nil
        }
    }

    private func promptBar(_ prompt: MeetingPrompt) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: prompt.event == nil ? "mic" : "calendar")
                    .foregroundStyle(.secondary)
                Text(model.promptTitle ?? prompt.title).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                Button("Start Recording") { Task { await model.startMeeting(from: prompt.event) } }
                    .buttonStyle(.borderedProminent)
                    .help(model.startRecordingHelp)
                Button("Dismiss") { Task { await model.dismissPrompt() } }
                    .help("Dismiss this recording suggestion")
            }
            .disabled(!model.canStartRecording)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }

    private func editor(_ document: MeetingDocument) -> some View {
        let participants = MeetingParticipants.summarize(
            paragraphs: document.paragraphs,
            manifestParticipants: document.manifest.participants,
            calendarAttendees: document.attendeeNames
        )
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    TextField("Meeting Title", text: Binding(
                        get: { document.titleDraft ?? document.manifest.title },
                        set: { model.editTitle($0, in: document) }
                    ))
                    .font(.largeTitle.weight(.semibold))
                    .textFieldStyle(.plain)
                    .focused($focusedTitle, equals: document.manifest.meetingID)
                    .disabled(!model.canEditTitle(for: document))
                    .help("Edit the title of this meeting")
                    .onSubmit { model.submitTitle(for: document.manifest.meetingID) }
                    if document.suggestingTitle {
                        Text("Suggesting title…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                HStack(spacing: 8) {
                    Text(document.manifest.startedAt.formatted(date: .long, time: .shortened))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if document.manifest.privacyMode {
                        Label("Private Meeting", systemImage: "lock.fill")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.quaternary, in: Capsule())
                            .help("This meeting uses on-device transcription and local-only storage")
                    }
                }
                if model.isFinalizing(document.manifest.meetingID) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text("Finishing transcript in the background… You can start a new meeting right away.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                }
                if document.manifest.status == .failed {
                    transcriptionIncompleteBadge
                }
                if model.aiBlocked(for: document) {
                    HStack(spacing: 8) {
                        Text("Private meeting · Cloud AI blocked")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Enable Local AI…") {
                            model.settingsDraft.selectedTab = .engines
                            openSettings()
                        }
                        .controlSize(.small)
                        .help("Open Engines settings to enable local AI for private meetings")
                    }
                }
            }
            SpeakerStatusBanner(model: model, document: document)
            if !document.screenshotURLs.isEmpty || (model.canControlScreenCapture(for: document)
                && (model.screenShareDetected || model.manualShareOverride)) {
                screenshots(document)
            }
            if !participants.isEmpty { participantSection(participants) }
            Divider()
            HStack {
                Text("Notes").font(.headline)
                Spacer()
                Group {
                    if document.editingNotes {
                        Button("Done") { document.editingNotes = false }
                            .help("Show formatted notes")
                    } else {
                        Button("Edit") { document.editingNotes = true }
                            .disabled(document.enhancing || !model.canEditNotes(in: document))
                            .help("Edit notes in Markdown")
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                copyButton(copied: document.copiedNotes, contentName: "notes") { model.copyNotes(in: document) }
                    .disabled(document.notes.isEmpty)
            }
            if document.enhancing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Enhancing notes from transcript…").foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Cancel") { model.cancelEnhancement(in: document) }
                        .help("Cancel note enhancement")
                }
                .font(.callout)
                .controlSize(.small)
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }
            if let brief = document.previousBrief {
                previousMeetingBrief(brief, document: document)
            }
            if document.previousNotesBeforeEnhance != nil {
                HStack {
                    Text("Enhanced from transcript").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore Original") { model.restoreOriginalNotes(in: document) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(document.enhancing)
                        .help("Restore your notes from before AI enhancement")
                }
            }
            Group {
                if document.editingNotes {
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
                            .disabled(document.enhancing || !model.canEditNotes(in: document))
                            .help("Write or edit notes for this meeting")
                    }
                } else {
                    NotesMarkdownView(
                        markdown: document.notes,
                        paragraphs: document.paragraphs,
                        document: document,
                        canEdit: model.canEditNotes(in: document) && !document.enhancing,
                        onToggleTask: { line in model.toggleNoteTask(atLine: line, in: document) },
                        onStartEditing: { document.editingNotes = true },
                        onShowTranscriptParagraph: { id in
                            document.dismissCitationPopover()
                            document.followLiveTranscript = false
                            model.showTranscriptInspector()
                            document.requestedTranscriptParagraphID = id
                        }
                    )
                    .id(document.manifest.meetingID)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: Binding(
            get: { document.audioSampleDraft != nil },
            set: { if !$0 { model.closeAudioSamples(in: document) } }
        )) {
            if let draft = document.audioSampleDraft {
                AudioSamplesSheet(model: model, document: document, draft: draft)
            }
        }
    }

    private func participantSection(_ participants: [MeetingParticipant]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Participants")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ParticipantFlowLayout {
                ForEach(participants) { participant in
                    let background = participant.isSelf
                        ? AnyShapeStyle(Color.accentColor.opacity(0.14))
                        : AnyShapeStyle(HierarchicalShapeStyle.quaternary.opacity(0.55))
                    HStack(spacing: 5) {
                        Image(systemName: "person.fill").font(.caption2)
                            .accessibilityHidden(true)
                        Text(participant.name)
                            .font(.caption.weight(participant.isSelf ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(background, in: Capsule())
                    .help(participant.spoke
                        ? "Spoke in \(participant.turnCount) \(participant.turnCount == 1 ? "segment" : "segments") · \(elapsedTimestamp(participant.speakingDurationSec))"
                        : "Listed participant")
                }
            }
        }
    }

    private func previousMeetingBrief(_ brief: PreviousMeetingBrief, document: MeetingDocument) -> some View {
        @Bindable var document = document
        let date = brief.startedAt.formatted(date: .abbreviated, time: .omitted)
        return DisclosureGroup("Last Time We Met · \(date)", isExpanded: $document.showPreviousBrief) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(brief.openActionItems.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "square").accessibilityHidden(true)
                            Text(item)
                            Spacer(minLength: 4)
                            Button {
                                model.carryForward(item, in: document)
                            } label: {
                                Label("Add this action item to today's notes", systemImage: "plus.circle")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .help("Add this action item to today's notes")
                            .disabled(!model.canEditNotes(in: document) || document.enhancing)
                        }
                    }
                    ForEach(Array(brief.summaryBullets.enumerated()), id: \.offset) { _, bullet in
                        Text("• \(bullet)").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(idealHeight: 100, maxHeight: 128)
            Button("Open Previous") { model.openPreviousMeeting(brief.meetingID) }
                .buttonStyle(.borderless)
                .help("Open \(brief.title)")
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func meetingActionsMenu(for document: MeetingDocument) -> some View {
        Menu {
            if document.manifest.endedAt != nil {
                if model.canStartRecording {
                    Button("Continue Recording This Meeting", systemImage: "record.circle") {
                        Task { await model.continueMeeting(document) }
                    }
                    .disabled(model.isFinalizing(document.manifest.meetingID) || document.reanalyzing
                              || document.editingSpeaker || document.savingVoiceSample)
                    .help("Append a new recording to this meeting")
                }
                ReidentifySpeakersButton(model: model, document: document)
            }
            if model.canControlScreenCapture(for: document) {
                screenCaptureOption("Auto (when sharing screen)", forced: false)
                screenCaptureOption("Always capture screen changes", forced: true)
                if !model.screenshotAccess {
                    Divider()
                    Button("Allow Screen Recording…", action: model.requestScreenshotAccess)
                        .help("Request macOS permission to capture screenshots")
                }
            }
            Divider()
            Button("Copy Notes", systemImage: "doc.on.doc") { model.copyNotes(in: document) }
                .disabled(document.notes.isEmpty)
            Button("Copy Transcript", systemImage: "text.quote") { model.copyTranscript(in: document) }
                .disabled(document.paragraphs.isEmpty)
            revealInFinderButton(for: document.manifest)
            Divider()
            Button("Delete Meeting…", systemImage: "trash", role: .destructive) {
                model.pendingDeleteMeeting = document.manifest
            }
            .disabled(!model.canDeleteMeeting(document.manifest))
        } label: {
            Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .help("More meeting actions")
    }

    private func revealInFinderButton(for meeting: MeetingManifest) -> some View {
        Button("Reveal in Finder", systemImage: "folder") {
            guard let url = model.directory(for: meeting) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        .help("Show this meeting’s folder in Finder")
    }

    private func enhanceMenu(for document: MeetingDocument) -> some View {
        @Bindable var settings = model.settings
        return Menu {
            Picker("Enhance Template", selection: $settings.defaultEnhanceTemplate) {
                ForEach(EnhanceTemplate.allCases) { Text($0.displayName).tag($0) }
            }
        } label: {
            Label("Enhance", systemImage: "sparkles").labelStyle(.iconOnly)
        } primaryAction: {
            Task { await model.enhance(document) }
        }
        .disabled(!model.canEnhance(document))
        .accessibilityValue(settings.defaultEnhanceTemplate.displayName)
        .help(enhanceHelp(for: document))
    }

    private var transcriptionIncompleteBadge: some View {
        Label("Transcription incomplete", systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
    }

    private func enhanceHelp(for document: MeetingDocument) -> String {
        if document.enhancing { return "Listen is enhancing your notes" }
        if model.aiBlocked(for: document) { return "Enable local AI in Settings to enhance private notes" }
        if model.aiDisabledLocalOnly(for: document) { return "Choose an AI engine in Settings to enhance notes" }
        if !model.canEnhance(document) { return "Add notes or a transcript before enhancing" }
        return "Use AI to enhance your notes with context from the transcript"
    }

    private func screenCaptureOption(_ title: LocalizedStringKey, forced: Bool) -> some View {
        Button {
            model.setManualShareOverride(forced)
        } label: {
            if model.manualShareOverride == forced { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
        .help(forced ? "Save screenshots when the display changes" : "Save screenshots during detected screen sharing")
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
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Group {
                                    if let image = model.screenshotThumbnails.image(for: url) {
                                        Image(nsImage: image)
                                            .resizable()
                                            .scaledToFit()
                                    } else {
                                        RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                                    }
                                }
                                .frame(width: 96, height: 54)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Screenshot")
                            .help("Open screenshot in Preview")
                            .task { await model.screenshotThumbnails.load(url) }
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
        let paragraphs = document.paragraphs
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(isActiveMeeting ? "Live Transcript" : "Transcript").font(.headline)
                    Spacer(minLength: 4)
                    copyButton(copied: document.copiedTranscript, contentName: "transcript") {
                        model.copyTranscript(in: document)
                    }
                    .disabled(paragraphs.isEmpty)
                    if isActiveMeeting && !document.followLiveTranscript {
                        Button("Latest", systemImage: "arrow.down") {
                            document.followLiveTranscript = true
                            scrollToLatest(proxy)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Jump to the latest transcript text")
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
                                    HStack(spacing: 5) {
                                        speakerMenu(for: paragraph, in: document)
                                        Text(elapsedTimestamp(paragraph.startSec))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if document.manifest.endedAt != nil,
                                           document.availableAudioTracks.contains(paragraph.track) {
                                            inlinePlayback(for: paragraph, in: document)
                                        }
                                    }
                                    Text(paragraph.text).lineSpacing(3)
                                }
                                .id(paragraph.id)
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
                    .onChange(of: document.requestedTranscriptParagraphID, initial: true) { _, id in
                        guard let id else { return }
                        document.followLiveTranscript = false
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                        document.requestedTranscriptParagraphID = nil
                    }
                    .onDisappear { document.transcriptScrollStart = nil }
                }
            }
        }
        .id(document.manifest.meetingID)
        .padding(18)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .alert("New Person", isPresented: Binding(
            get: { document.newPersonAction != nil },
            set: { if !$0 { document.newPersonAction = nil } }
        ), presenting: document.newPersonAction) { action in
            TextField("Name", text: $document.newPersonName)
                .help("Enter the name for the new People profile")
            Button("Cancel", role: .cancel) {}
                .help("Close without creating a profile")
            Button(newPersonButtonTitle(for: action)) {
                let name = document.newPersonName
                Task {
                    switch action {
                    case .assignSpeaker(let cluster):
                        await model.labelSpeaker(cluster, in: document, newName: name)
                    case .saveSample(let selection):
                        await model.saveMeetingSample(selection, target: .newPerson, name: name, in: document)
                    }
                }
            }
            .disabled(document.newPersonName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help(newPersonHelp(for: action))
        }
    }

    private func newPersonButtonTitle(for action: NewMeetingPersonAction) -> String {
        switch action {
        case .assignSpeaker: "Assign"
        case .saveSample: "Save Sample"
        }
    }

    private func newPersonHelp(for action: NewMeetingPersonAction) -> String {
        switch action {
        case .assignSpeaker: "Create a profile and assign this speaker to it"
        case .saveSample: "Create a profile and save this turn to it as a voice sample"
        }
    }

    private func copyButton(copied: Bool, contentName: String, action: @escaping () -> Void) -> some View {
        Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc", action: action)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(copied)
        .help(copied ? "Copied to the clipboard" : "Copy \(contentName) to the clipboard")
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

    private func inlinePlayback(for paragraph: TranscriptParagraph, in document: MeetingDocument) -> some View {
        let isPlaying = model.audioPlayer.activeParagraphID == paragraph.id
        return Button(isPlaying ? "Stop playback" : "Play this turn's audio",
                      systemImage: isPlaying ? "stop.fill" : "play.fill") {
            model.playMeetingClip(.init(track: paragraph.track, startSec: paragraph.startSec, endSec: paragraph.endSec),
                                  in: document, paragraphID: paragraph.id)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(!model.canUseMeetingAudio(in: document))
        .help(isPlaying ? "Stop playback" : "Play this turn's audio")
    }

    private func speakerMenu(for paragraph: TranscriptParagraph, in document: MeetingDocument) -> some View {
        let others = model.people.filter { !$0.isSelf }
        let selfName = model.people.first(where: \.isSelf)?.displayName
        let hasAudio = document.manifest.endedAt != nil && document.availableAudioTracks.contains(paragraph.track)
        let canAssign = model.canLabelSpeakers && !document.editingSpeaker && !document.reanalyzing
            && !document.savingVoiceSample && !model.isFinalizing(document.manifest.meetingID)
            && !(document.manifest.endedAt == nil && model.changingRecording)
        return Menu {
            Group {
                if paragraph.speaker != "Me" && paragraph.speaker != selfName {
                    Button("This is Me") {
                        Task { await model.labelSpeaker(paragraph.speakerGroup, in: document) }
                    }
                    .help("Assign this speaker to your Me profile")
                }
                ForEach(others.filter { $0.displayName != paragraph.speaker }) { person in
                    Button(person.displayName) {
                        Task { await model.labelSpeaker(paragraph.speakerGroup, in: document, person: person) }
                    }
                    .help("Assign this speaker to \(person.displayName)")
                }
                Button("New Person…") {
                    document.newPersonName = ""
                    document.newPersonAction = .assignSpeaker(paragraph.speakerGroup)
                }
                .help("Create a People profile and assign this speaker to it")
            }
            .disabled(!canAssign)
            if hasAudio {
                Divider()
                let selection = MeetingAudioSelection(track: paragraph.track, startSec: paragraph.startSec,
                                                      endSec: paragraph.endSec)
                Button("Open in Audio & Samples…", systemImage: "waveform") {
                    model.openAudioSamples(in: document, selection: selection)
                }
                .disabled(!model.canUseMeetingAudio(in: document))
                .help("Open this turn’s audio and selection bounds")
                if paragraph.endSec - paragraph.startSec >= VoiceprintStore.minSpeechDuration {
                    Menu("Add Turn as Voice Sample") {
                        Button("This is Me") {
                            Task { await model.saveMeetingSample(selection, target: .me, in: document) }
                        }
                        .help("Save this turn to your Me profile")
                        ForEach(others) { person in
                            Button(person.displayName) {
                                Task { await model.saveMeetingSample(selection, target: .person(person.id), in: document) }
                            }
                            .help("Save this turn to \(person.displayName)’s profile")
                        }
                        Button("New Person…") {
                            document.newPersonName = ""
                            document.newPersonAction = .saveSample(selection)
                        }
                        .help("Create a People profile from this voice sample")
                    }
                    .disabled(!model.canSaveMeetingSample(in: document))
                    .help("Save audio from this turn to improve speaker identification")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(paragraph.speaker)
                    .foregroundStyle(paragraph.speaker == "Me" ? Color.accentColor : Color.primary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .font(.caption.weight(.semibold))
        .disabled(!canAssign && !hasAudio)
        .help("Click to assign a speaker name or save this turn as a voice sample")
    }
}

private enum MeetingDateGroup: String, CaseIterable {
    case today = "Today"
    case yesterday = "Yesterday"
    case earlier = "Earlier"

    static func group(_ meetings: [MeetingManifest], relativeTo now: Date,
                      calendar: Calendar = .current) -> [Self: [MeetingManifest]] {
        let startOfToday = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday)
        return Dictionary(grouping: meetings) { meeting in
            if calendar.isDate(meeting.startedAt, inSameDayAs: startOfToday) { return .today }
            if let yesterday, calendar.isDate(meeting.startedAt, inSameDayAs: yesterday) { return .yesterday }
            return .earlier
        }
    }
}

private struct WorkspaceWindowReader: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> WindowReaderView {
        let view = WindowReaderView()
        view.model = model
        return view
    }

    func updateNSView(_ nsView: WindowReaderView, context: Context) {}

    final class WindowReaderView: NSView {
        weak var model: AppModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { model?.workspaceWindow = window }
        }
    }
}

@MainActor @Observable
final class ScreenshotThumbnailCache {
    @ObservationIgnored private let images = NSCache<NSURL, NSImage>()
    @ObservationIgnored private var loading: Set<URL> = []
    private var revision = 0

    init() { images.totalCostLimit = 16 * 1024 * 1024 }

    func image(for url: URL) -> NSImage? {
        _ = revision
        return images.object(forKey: url as NSURL)
    }

    func load(_ url: URL) async {
        guard images.object(forKey: url as NSURL) == nil, loading.insert(url).inserted else { return }
        defer { loading.remove(url) }
        let thumbnail = await Task.detached(priority: .utility) { Self.downsample(url) }.value
        guard let thumbnail else { return }
        let image = NSImage(cgImage: thumbnail, size: .zero)
        images.setObject(image, forKey: url as NSURL, cost: thumbnail.bytesPerRow * thumbnail.height)
        revision += 1
    }

    private nonisolated static func downsample(_ url: URL) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache as String: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options: [String: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways as String: true,
            kCGImageSourceCreateThumbnailWithTransform as String: true,
            kCGImageSourceShouldCacheImmediately as String: true,
            kCGImageSourceThumbnailMaxPixelSize as String: 192,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private struct ParticipantFlowLayout: Layout {
    private let spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width, origin: bounds.origin)
    }

    private func arrange(_ subviews: Subviews, width: CGFloat, origin: CGPoint? = nil) -> CGSize {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var contentWidth: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width <= width ? ideal
                : subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + spacing + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            if x > 0 { x += spacing }
            if let origin {
                subview.place(at: CGPoint(x: origin.x + x, y: origin.y + y), anchor: .topLeading,
                              proposal: ProposedViewSize(size))
            }
            x += size.width
            rowHeight = max(rowHeight, size.height)
            contentWidth = max(contentWidth, x)
        }
        return CGSize(width: contentWidth, height: y + rowHeight)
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

    private static let edgeTaper = [0.70, 0.90, 1.0, 1.0, 1.0, 0.90, 0.70]
    private static let staticWeights = [0.45, 0.70, 0.90, 1.0, 0.90, 0.70, 0.45]

    var body: some View {
        let elapsed = model.recordingElapsedSec
        let timer = elapsedTimestamp(elapsed)
        let paused = model.isPaused
        HStack(spacing: 8) {
            Circle().fill(paused ? Color.secondary : .red)
                .frame(width: 8, height: 8)
                .opacity(paused || reduceMotion ? 1 : 0.80 + 0.20 * cos(elapsed * .pi))
                .animation(paused || reduceMotion ? nil : .easeInOut(duration: 0.45), value: elapsed)
            Text(timer).font(.system(.callout, design: .monospaced).weight(.semibold))
                .frame(minWidth: 42)
                .fixedSize()
            Group {
                if paused {
                    Text("Paused").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 2) {
                        ForEach(model.recordingWaveformLevels.indices, id: \.self) { index in
                            let sample = reduceMotion ? model.recordingWaveLevel * Self.staticWeights[index]
                                : model.recordingWaveformLevels[index] * Self.edgeTaper[index]
                            let active = sample >= 0.02
                            Capsule()
                                .fill(.red.opacity(active ? 0.92 : 0.35))
                                .frame(width: 3, height: active ? 3 + 13 * sample : 3)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: model.recordingWaveformLevels)
                }
            }
            .frame(width: 42, height: 16)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(paused ? "Paused" : "Recording")
        .accessibilityValue(Text(timer))
    }
}

private struct TranscriptChat: View {
    let model: AppModel
    @Bindable var document: MeetingDocument
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let chatBlocked = model.aiBlocked(for: document)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Chat with Transcript").font(.headline)
                Spacer()
                if !document.chat.isEmpty {
                    Button("Clear", action: document.clearChat)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Clear this meeting’s chat")
                }
            }
            if chatBlocked || model.aiDisabledLocalOnly(for: document) {
                Text(chatBlocked ? "Private meeting · Cloud AI is blocked"
                                 : "Choose an AI engine in Settings to use chat.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button(chatBlocked ? "Enable Local AI…" : "Choose Engine…") {
                    model.settingsDraft.selectedTab = .engines
                    openSettings()
                }
                Spacer(minLength: 0)
            } else {
                thread
                if !document.asking {
                    let recipes = matchingRecipes
                    if !recipes.isEmpty { recipePopup(recipes) }
                }
                composer
            }
        }
        .padding(16)
    }

    private var thread: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if document.chat.isEmpty && !document.asking {
                        starters
                    }
                    ForEach(Array(document.chat.enumerated()), id: \.offset) { index, message in
                        if message.role == .user {
                            userBubble(message.content).id(index)
                        } else {
                            assistantCard(message.content, at: index).id(index)
                        }
                    }
                    if document.asking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Thinking…").font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .id("chat-thinking")
                    }
                }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: document.chat.count, initial: true) { scrollToLatest(using: proxy) }
            .onChange(of: document.asking) { scrollToLatest(using: proxy) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var starters: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Ask about this meeting").font(.headline)
            Text("Get a quick summary, pull out decisions, or ask anything from the transcript.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(model.chatRecipes.prefix(5)) { recipe in
                Button { send(recipe.prompt) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(recipe.title).font(.callout.weight(.medium))
                            Text(recipe.slash).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background { panelBackground(cornerRadius: 10, opacity: 0.32) }
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(recipe.prompt)
            }
        }
        .padding(.top, 6)
    }

    private func userBubble(_ content: String) -> some View {
        HStack {
            Spacer(minLength: 36)
            Text(content)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func assistantCard(_ content: String, at index: Int) -> some View {
        let copied = document.copiedChatMessage?.index == index
        let added = document.addedChatMessage?.index == index
        return VStack(alignment: .leading, spacing: 8) {
            Text("Listen").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            messageText(content).lineSpacing(3).textSelection(.enabled)
            HStack(spacing: 12) {
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    if model.copyChatMessage(content) { document.showChatFeedback(at: index, in: \.copiedChatMessage) }
                }
                Button(added ? "Added" : "Add to Notes", systemImage: added ? "checkmark" : "plus") {
                    if model.appendChatAnswerToNotes(content, in: document) {
                        document.showChatFeedback(at: index, in: \.addedChatMessage)
                    }
                }
                .disabled(!model.canEditNotes(in: document) || document.enhancing)
            }
            .buttonStyle(.borderless)
            .labelStyle(.titleAndIcon)
            .controlSize(.small)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func scrollToLatest(using proxy: ScrollViewProxy) {
        if document.asking {
            proxy.scrollTo("chat-thinking", anchor: .bottom)
        } else if !document.chat.isEmpty {
            proxy.scrollTo(document.chat.count - 1, anchor: .bottom)
        }
    }

    private var matchingRecipes: [ChatRecipe] {
        ChatRecipeStore.matching(query: document.chatQuestion, among: model.chatRecipes)
    }

    private func recipePopup(_ recipes: [ChatRecipe]) -> some View {
        let rowHeight: CGFloat = 30
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(recipes) { recipe in
                    Button { send(recipe.prompt) } label: {
                        HStack(spacing: 8) {
                            Text(recipe.slash).font(.caption.monospaced())
                            Text(recipe.title).font(.callout).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(recipe.prompt)
                }
            }
        }
        .frame(height: CGFloat(min(recipes.count, 5)) * rowHeight)
        .padding(4)
        .background { panelBackground(cornerRadius: 10, opacity: 0.32) }
    }

    private var composer: some View {
        let canSend = !document.asking && !document.chatQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Ask about this meeting", text: $document.chatQuestion,
                      prompt: Text("Ask anything or type / for recipes…"), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .onSubmit(send)

            HStack {
                Menu {
                    ForEach(model.chatRecipes) { recipe in
                        Button(recipe.title) { send(recipe.prompt) }
                    }
                } label: {
                    Label("Recipes", systemImage: "slash.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(document.asking || model.chatRecipes.isEmpty)
                .help("Run a chat recipe")

                Spacer()

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .help(document.asking ? "Wait for the current answer" : "Send your question about this meeting")
            }
        }
        .padding(10)
        .background { panelBackground(cornerRadius: 12, opacity: 0.28) }
    }

    private func panelBackground(cornerRadius: CGFloat, opacity: Double) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return shape.fill(.quaternary.opacity(opacity))
            .overlay { shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5) }
            .allowsHitTesting(false)
    }

    private func messageText(_ content: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let markdown = try? AttributedString(markdown: content, options: options) {
            return Text(markdown)
        }
        return Text(content)
    }

    private func send() {
        send(matchingRecipes.first?.prompt ?? document.chatQuestion)
    }

    private func send(_ message: String) {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !document.asking,
              !model.aiBlocked(for: document), !model.aiDisabledLocalOnly(for: document) else { return }
        document.chatQuestion = ""
        Task { await model.askChat(message, in: document) }
    }
}
