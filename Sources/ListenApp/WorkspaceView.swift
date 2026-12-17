import AppKit
import ImageIO
import ListenCore
import Observation
import SwiftUI

struct WorkspaceView: View {
    @Bindable var model: AppModel
    @FocusState private var focusedTitle: MeetingID?
    @FocusState private var searchFocused: Bool
    @Namespace private var captureGeometry
    @Namespace private var filterGeometry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel) {
        self.model = model
    }

    var body: some View {
        @Bindable var ui = model.ui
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
            if let prompt = model.prompt, !model.isRecording, model.settings.callPromptSurface == .inWindow {
                promptBar(prompt)
            }
            if let document = model.currentDocument {
                editor(document)
            } else {
                meetingsCanvas(searchRequest: searchRequest)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .toolbar {
            if let document = model.currentDocument {
                ToolbarItem(placement: .navigation) {
                    Button(action: model.returnToMeetings) {
                        Label("Meetings", systemImage: "chevron.backward")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("Back to Meetings")
                    .keyboardShortcut("[", modifiers: .command)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    enhanceMenu(for: document)
                    if document.manifest.endedAt != nil && document.hasAudioArchive {
                        Button { model.openAudioSamples(in: document) } label: {
                            Label("Audio & Voice Samples", systemImage: "waveform").labelStyle(.iconOnly)
                        }
                        .disabled(!model.canUseMeetingAudio(in: document))
                        .help("Play saved meeting audio and select any clip as a voice sample")
                    }
                    meetingActionsMenu(for: document)
                }
                ToolbarItem(placement: .primaryAction) {
                    Toggle("Inspector", systemImage: "sidebar.trailing", isOn: $model.showInspector)
                        .toggleStyle(.button)
                        .labelStyle(.iconOnly)
                        .help(model.showInspector ? "Hide Inspector" : "Show Inspector")
                }
            } else {
                ToolbarItemGroup(placement: .primaryAction) {
                    searchControl

                    Button {
                        openPeople()
                    } label: {
                        Label("People", systemImage: "person.2")
                            .labelStyle(.iconOnly)
                    }
                    .help("Manage People")

                    SettingsLink {
                        Label("Settings", systemImage: "gearshape")
                            .labelStyle(.iconOnly)
                            .overlay(alignment: .topTrailing) {
                                if model.setupNeedsAttention {
                                    Circle()
                                        .fill(ListenTokens.statusWarn)
                                        .frame(width: 5, height: 5)
                                        .offset(x: 3, y: -2)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                    .accessibilityValue(model.setupNeedsAttention ? "Setup needs attention" : "")
                    .help("Settings")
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
            VStack(spacing: 8) {
                if model.isRecording {
                    recordingNotices
                }
                if model.isRecording || model.currentDocument == nil {
                    heroPill
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 12)))
                }
            }
            .animation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion),
                       value: model.isRecording || model.currentDocument == nil)
        }
        .background(ListenTokens.canvas)
        .sheet(isPresented: $ui.showingPeopleSheet, onDismiss: {
            model.navigateAfterPeopleDismissal(from: .workspace)
        }) {
            PeopleLibrarySheet(model: model, source: .workspace, focusedProfileID: model.ui.peopleProfileID)
        }
        .navigationTitle("")
        .modifier(WorkspaceToolbarBackground())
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
            .inspectorColumnWidth(min: 320, ideal: 380, max: 520)
        }
    }

    private var searchControl: some View {
        let expanded = model.ui.searchExpanded
        return HStack(spacing: expanded ? 6 : 0) {
            Button(action: openSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(expanded ? ListenTokens.inkSecondary : .primary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(TactileButtonStyle(compact: true))
            .accessibilityLabel("Search")
            .help("Search meetings (⌘F)")
            .keyboardShortcut("f")

            if expanded {
                TextField("Search meetings", text: $model.meetingSearchQuery)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onExitCommand(perform: closeSearch)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
                Button(action: closeSearch) {
                    Label("Close Search", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(ListenTokens.inkTertiary)
                }
                .buttonStyle(TactileButtonStyle(compact: true))
                .help("Clear and close search")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.75)))
            }
        }
        .font(.callout)
        .padding(.horizontal, expanded ? 8 : 2)
        .frame(width: expanded ? 216 : 28, height: 28, alignment: .leading)
        .background(
            Capsule()
                .fill(expanded ? ListenTokens.well : .clear)
        )
        .overlay(
            Capsule()
                .strokeBorder(expanded ? ListenTokens.hairline : .clear, lineWidth: 0.5)
        )
        .clipped()
        .animation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion), value: expanded)
    }

    private func openSearch() {
        withAnimation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion)) {
            model.ui.searchExpanded = true
        }
        searchFocused = true
    }

    private func closeSearch() {
        model.meetingSearchQuery = ""
        searchFocused = false
        withAnimation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion)) {
            model.ui.searchExpanded = false
        }
    }

    private var heroPill: some View {
        GlassPillContainer(isPrivate: model.isRecording ? model.recordingPrivacyMode : model.privacyMode) {
            if !model.isRecording {
                captureControls.transition(heroTransition)
            } else if model.captureState == .finalizing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Finishing recording…").font(.callout.weight(.medium))
                }
                .padding(.horizontal, 10)
                .transition(heroTransition)
            } else {
                recordingControls.transition(heroTransition)
            }
        }
        .animation(ListenMotion.animation(ListenMotion.hero, reduceMotion: reduceMotion), value: model.isRecording)
        .animation(ListenMotion.animation(ListenMotion.hero, reduceMotion: reduceMotion), value: model.captureState)
        .animation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion), value: model.privacyMode)
    }

    private var heroTransition: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.92))
    }

    private var captureControls: some View {
        HStack(spacing: 5) {
            Button(action: model.togglePrivacyMode) {
                Label(title: { Text("Private") }, icon: { privacyToggleIcon })
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.privacyMode ? ListenTokens.privacyIndigo : ListenTokens.inkSecondary)
                    .padding(.horizontal, 12)
                    .frame(height: ListenTokens.captureButtonHeight)
                    .background(model.privacyMode ? ListenTokens.privacyFill : .clear, in: Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(TactileButtonStyle(compact: true))
            .disabled(!model.canTogglePrivacyMode)
            .accessibilityValue(model.privacyMode ? "On" : "Off")
            .help(model.privacyModeHelp)

            pillDivider

            Button {
                Task { await model.start() }
            } label: {
                captureActionLabel("Record") {
                    heroDot(Circle().fill(.white).frame(width: 8, height: 8))
                }
            }
            .buttonStyle(TactileButtonStyle(compact: true))
            .disabled(!model.canStartRecording)
            .accessibilityLabel(model.privacyMode ? "Record Private Meeting" : "Record")
            .help(model.startRecordingHelp)
        }
    }

    @ViewBuilder
    private var privacyToggleIcon: some View {
        let lock = Image(systemName: model.privacyMode ? "lock.fill" : "lock.open")
        if reduceMotion {
            lock
        } else {
            lock.contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: model.ui.privacyBounceToken)
        }
    }

    @ViewBuilder
    private func heroDot<Dot: View>(_ dot: Dot) -> some View {
        if reduceMotion {
            dot
        } else {
            dot.matchedGeometryEffect(id: "liveDot", in: captureGeometry, properties: .position)
        }
    }

    private var pillDivider: some View {
        Rectangle().fill(ListenTokens.hairline).frame(width: 1, height: 18)
            .accessibilityHidden(true)
    }

    private func meetingsCanvas(searchRequest: MeetingSearchRequest?) -> some View {
        let now = Date()
        let calendarCount = model.settings.googleAccounts.count + (model.settings.appleCalendar ? 1 : 0)
        let sections = HistorySection.group(model.historyMeetings, relativeTo: now)

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Meetings")
                    .font(.system(size: 26, weight: .semibold))
                    .tracking(-0.45)
                    .foregroundStyle(ListenTokens.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                    .font(.system(size: 13))
                    .foregroundStyle(ListenTokens.inkSecondary)
            }
            .frame(maxWidth: ListenTokens.homeMeasure, alignment: .leading)
            .padding(.horizontal, ListenTokens.homePadding)
            .padding(.vertical, 16)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if searchRequest == nil, model.setupNeedsAttention {
                        setupChecklist(calendarCount: calendarCount)
                            .padding(.bottom, 16)
                    }
                    if searchRequest == nil, model.historyFilter == .all {
                        upcomingMeetings(model.calendar.events.filter { !$0.isAllDay && $0.endsAt > now },
                                         calendarCount: calendarCount)
                            .padding(.bottom, 16)
                    }

                    historyHeader
                    meetingHistory(sections, searchRequest: searchRequest)
                        .padding(.top, 6)
                }
                .frame(maxWidth: ListenTokens.homeMeasure, alignment: .leading)
                .padding(.horizontal, ListenTokens.homePadding)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
                .animation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion),
                           value: model.historyFilter)
                .animation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion),
                           value: model.setupNeedsAttention)
            }
        }
    }

    private var historyHeader: some View {
        HStack {
            homeSectionTitle("History")
            Spacer()
            if model.showsHistoryFilter {
                HStack(spacing: 0) {
                    historyFilterButton(.all) { Text("All") }
                    historyFilterButton(.privateOnly) { Label("Private", systemImage: "lock.fill") }
                }
                .background {
                    if !reduceMotion {
                        historyFilterHighlight
                            .matchedGeometryEffect(id: "historyFilter", in: filterGeometry, isSource: false)
                            .allowsHitTesting(false)
                    }
                }
                .padding(ListenTokens.filterInset)
                .background(ListenTokens.well, in: Capsule(style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("History Filter")
            }
        }
    }

    private func historyFilterButton<Title: View>(_ filter: HistoryFilter,
                                                  @ViewBuilder title: () -> Title) -> some View {
        let selected = model.historyFilter == filter
        return Button { model.historyFilter = filter } label: {
            title()
                .font(.caption.weight(.medium))
                .fixedSize()
                .padding(.horizontal, 9)
                .frame(height: 2 * (ListenTokens.filterRadius - ListenTokens.filterInset))
                .foregroundStyle(selected && filter == .privateOnly ? ListenTokens.privacyIndigo : ListenTokens.inkPrimary)
                .background {
                    if selected {
                        if reduceMotion {
                            historyFilterHighlight
                        } else {
                            Color.clear.matchedGeometryEffect(id: "historyFilter", in: filterGeometry)
                        }
                    }
                }
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var historyFilterHighlight: some View {
        Capsule(style: .continuous)
            .fill(ListenTokens.filterSelection)
            .shadow(color: ListenTokens.cardShadow, radius: 2, y: 1)
    }

    private func upcomingMeetings(_ upcoming: [CalendarEvent], calendarCount: Int) -> some View {
        let visibleEvents = upcoming.prefix(8)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                model.ui.upcomingExpanded.toggle()
                if !model.ui.upcomingExpanded { model.ui.hoveredUpcomingID = nil }
            } label: {
                HStack(spacing: 7) {
                    homeSectionTitle("Upcoming")
                    if !visibleEvents.isEmpty {
                        Text(visibleEvents.count.formatted())
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ListenTokens.well, in: Capsule(style: .continuous))
                            .accessibilityHidden(true)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(model.ui.upcomingExpanded ? 90 : 0))
                }
                .foregroundStyle(ListenTokens.inkSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactileButtonStyle())
            .accessibilityValue(model.ui.upcomingExpanded ? "Expanded" : "Collapsed")
            .help(model.ui.upcomingExpanded ? "Collapse Upcoming" : "Expand Upcoming")
            VStack(spacing: 0) {
                if model.ui.upcomingExpanded {
                    canvasCard {
                        if visibleEvents.isEmpty {
                            HStack {
                                if calendarCount > 0 {
                                    Text("No upcoming meetings on your connected calendars.")
                                } else {
                                    Text("Connect a calendar to see upcoming meetings here.")
                                    Spacer()
                                    Button("Connect…", action: openCalendarSettings)
                                        .controlSize(.small)
                                }
                            }
                            .font(.callout)
                            .foregroundStyle(ListenTokens.inkSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                        } else {
                            ForEach(visibleEvents) { event in
                                upcomingRow(event)
                            }
                        }
                    }
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
                }
            }
        }
        .animation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion),
                   value: model.ui.upcomingExpanded)
    }

    private func upcomingRow(_ event: CalendarEvent) -> some View {
        let hovered = model.ui.hoveredUpcomingID == event.id
        let hoverFill = model.privacyMode ? ListenTokens.privacyFill : ListenTokens.recordCoralSoft
        let start = event.startsAt.formatted(date: .abbreviated, time: .shortened)
        let attendees = event.attendeeNames.prefix(3).joined(separator: ", ")

        return HStack(spacing: 10) {
            Capsule(style: .continuous)
                .fill(ListenTokens.inkTertiary.opacity(0.45))
                .frame(width: 3, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(event.title)
                    .font(.system(size: 14, weight: .medium))
                    .tracking(-0.1)
                    .foregroundStyle(ListenTokens.inkPrimary)
                    .lineLimit(1)
                Text(attendees.isEmpty ? start : "\(start) · \(attendees)")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                Task { await model.startMeeting(from: event) }
            } label: {
                Group {
                    if model.privacyMode {
                        Label("Record", systemImage: "lock.fill")
                    } else {
                        Text("Record")
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(model.privacyMode ? ListenTokens.privacyIndigo
                    : hovered ? ListenTokens.recordCoral : ListenTokens.inkSecondary)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(hovered ? hoverFill : .clear, in: Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous).strokeBorder(ListenTokens.hairline, lineWidth: 0.5)
                }
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(TactileButtonStyle())
            .disabled(!model.canStartRecording)
            .accessibilityLabel(model.privacyMode ? "Record Private Meeting" : "Record")
            .help(!model.canStartRecording ? model.startRecordingHelp : "Start recording this calendar meeting")
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 52)
        .modifier(HomeRowHover(isHovered: hovered))
        .onHover { isHovering in
            if isHovering { model.ui.hoveredUpcomingID = event.id }
            else if model.ui.hoveredUpcomingID == event.id { model.ui.hoveredUpcomingID = nil }
        }
        .onDisappear {
            if model.ui.hoveredUpcomingID == event.id { model.ui.hoveredUpcomingID = nil }
        }
    }

    @ViewBuilder
    private func historyEmptyState(searchRequest: MeetingSearchRequest?) -> some View {
        if let searchRequest {
            if model.searchingMeetingContent {
                ProgressView("Searching meetings…")
                    .controlSize(.small)
            } else if model.storageReady {
                ContentUnavailableView.search(text: searchRequest.query)
                    .frame(maxWidth: .infinity)
            }
        } else if model.storageReady {
            Text("No meetings yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func meetingHistory(_ sections: [HistorySection], searchRequest: MeetingSearchRequest?) -> some View {
        if sections.isEmpty, searchRequest != nil || model.storageReady {
            canvasCard {
                historyEmptyState(searchRequest: searchRequest)
                    .padding(8)
            }
        } else if !sections.isEmpty {
            historyCard(sections)
        }
    }

    private func historyCard(_ sections: [HistorySection]) -> some View {
        canvasCard {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.meetings, id: \.meetingID) { meeting in
                            meetingRow(meeting)
                        }
                    } header: {
                        homeSectionTitle(section.group.title())
                            .padding(.horizontal, 8)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                    }
                }
            }
        }
    }

    private func meetingRow(_ meeting: MeetingManifest) -> some View {
        let id = meeting.meetingID
        let hovered = model.ui.hoveredMeetingID == id
        return Button { model.selectedID = id } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting.title)
                        .font(.system(size: 14, weight: .medium))
                        .tracking(-0.1)
                        .foregroundStyle(ListenTokens.inkPrimary)
                        .lineLimit(1)
                    Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(ListenTokens.inkSecondary)
                }
                Spacer(minLength: 8)
                if meeting.privacyMode {
                    Image(systemName: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(ListenTokens.privacyIndigo)
                        .accessibilityLabel("Private meeting")
                }
                if meeting.status == .failed {
                    transcriptionIncompleteBadge
                }
                if model.isFinalizing(id) {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Finishing transcript")
                        .help("Finishing transcript in the background")
                } else if id == model.recordingMeetingID {
                    BreathingRecordingDot(diameter: 7, paused: model.isPaused)
                        .accessibilityLabel(model.isPaused ? "Paused" : "Recording")
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 54)
            .modifier(HomeRowHover(isHovered: hovered))
        }
        .buttonStyle(TactileButtonStyle())
        .onHover { isHovering in
            if isHovering { model.ui.hoveredMeetingID = id }
            else if model.ui.hoveredMeetingID == id { model.ui.hoveredMeetingID = nil }
        }
        .onDisappear {
            if model.ui.hoveredMeetingID == id { model.ui.hoveredMeetingID = nil }
        }
        .help("Open this meeting")
        .contextMenu {
            revealInFinderButton(for: meeting)
            Button("Delete Meeting…", systemImage: "trash", role: .destructive) {
                model.pendingDeleteMeeting = meeting
            }
            .disabled(!model.canDeleteMeeting(meeting))
            .help(model.canDeleteMeeting(meeting) ? "Review and confirm deletion of this meeting"
                  : "Wait for the recording or deletion to finish")
        }
    }

    private func homeSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12.5, weight: .semibold))
            .tracking(-0.05)
            .foregroundStyle(ListenTokens.inkSecondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func canvasCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(ListenTokens.cardInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ListenPaperSurface())
    }

    private var cardHairline: some View {
        Rectangle().fill(ListenTokens.hairline)
            .frame(height: 0.5)
            .padding(.horizontal, 8)
            .accessibilityHidden(true)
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
                homeSectionTitle("Setup")
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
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
                cardHairline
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
                cardHairline
                setupRow("Calendars", configured: calendarCount > 0) {
                    if calendarCount > 0 { Text("\(calendarCount) connected") }
                    else { Text("Optional · Auto-detect meetings") }
                } actions: {
                    if calendarCount == 0 {
                        Button("Connect…", action: openCalendarSettings)
                            .help("Open Listen Settings to connect a calendar")
                    }
                }
                cardHairline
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
        }
    }

    private func setupRow<Subtitle: View, Actions: View>(
        _ title: LocalizedStringKey, configured: Bool, required: Bool = false, warning: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle, @ViewBuilder actions: () -> Actions
    ) -> some View {
        let icon = configured ? "checkmark.circle.fill" : warning ? "exclamationmark.triangle.fill"
            : required ? "exclamationmark.circle.fill" : "circle"
        let color: Color = configured ? ListenTokens.statusSuccess
            : required || warning ? ListenTokens.statusWarn : ListenTokens.inkTertiary

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                subtitle()
                    .font(.caption)
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            HStack(spacing: 6, content: actions)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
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

    private var recordingNotices: some View {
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
            if let countdown = model.callEndCountdown, model.settings.callEndCountdownSurface == .inWindow {
                HStack(spacing: 8) {
                    Image(systemName: "phone.down.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("\(countdown.appName) call ended · Stopping in \(countdown.secondsRemaining)s")
                        .font(.caption.weight(.medium))
                    Button("Keep", action: model.keepRecordingAfterCallEnd)
                    Button("Stop", action: model.stopNowAfterCallEnd)
                        .buttonStyle(.borderedProminent)
                        .tint(ListenTokens.recordCoral)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(model.changingRecording)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
            }
        }
    }

    private var recordingControls: some View {
        let paused = model.isPaused
        let pauseLabel = paused ? "Resume" : "Pause"
        let timer = elapsedTimestamp(model.recordingElapsedSec)

        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                heroDot(BreathingRecordingDot(diameter: 8, paused: paused))
                Text(timer)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ListenTokens.inkPrimary)
                    .fixedSize()
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(ListenMotion.animation(ListenMotion.timer, reduceMotion: reduceMotion), value: timer)
                RecordingWaveform(model: model)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(paused ? "Paused" : "Recording")
            .accessibilityValue(Text(timer))

            if model.recordingPrivacyMode {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(ListenTokens.privacyIndigo)
                    .frame(width: 26, height: 24)
                    .background(ListenTokens.privacyFill, in: Capsule(style: .continuous))
                    .accessibilityLabel("Private recording")
                    .help("Private recording")
                    .transition(heroTransition)
            }
            if let recording = model.recordingMeeting, model.selectedID != recording.meetingID {
                Button { model.selectedID = recording.meetingID } label: {
                    Label(recording.title, systemImage: "arrow.up.right")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: 150)
                        .frame(height: ListenTokens.captureButtonHeight)
                        .background(ListenTokens.well, in: Capsule(style: .continuous))
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(TactileButtonStyle(compact: true))
                .accessibilityLabel("Open active meeting: \(recording.title)")
                .help("Go to recording: \(recording.title)")
                .transition(heroTransition)
            }
            pillDivider
            Button {
                Task { await model.toggleRecordingPause() }
            } label: {
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .animation(ListenMotion.animation(ListenMotion.hero, reduceMotion: reduceMotion), value: paused)
                    .frame(width: ListenTokens.captureButtonHeight, height: ListenTokens.captureButtonHeight)
                    .background(ListenTokens.well, in: Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(TactileButtonStyle(compact: true))
            .disabled(!model.canToggleRecordingPause)
            .accessibilityLabel(pauseLabel)
            .help(model.changingRecording ? "Wait for the recording change to finish"
                  : paused ? "Resume recording in this meeting" : "Pause capture without ending the meeting")

            Button {
                Task { await model.toggleRecording() }
            } label: {
                captureActionLabel("Stop") { Image(systemName: "stop.fill") }
            }
            .buttonStyle(TactileButtonStyle(compact: true))
            .disabled(!model.canToggleRecording)
            .help(model.stopRecordingHelp)
        }
        .padding(.leading, 8)
        .animation(ListenMotion.animation(ListenMotion.hero, reduceMotion: reduceMotion), value: model.selectedID)
    }

    private func captureActionLabel<Icon: View>(_ title: LocalizedStringKey, @ViewBuilder icon: () -> Icon) -> some View {
        Label(title: { Text(title) }, icon: icon)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 14)
            .frame(height: ListenTokens.captureButtonHeight)
            .background(ListenTokens.recordCoral, in: Capsule(style: .continuous))
            .contentShape(Capsule(style: .continuous))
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
                Button {
                    Task { await model.startMeeting(from: prompt.event) }
                } label: {
                    if model.privacyMode {
                        Label("Record", systemImage: "lock.fill")
                            .accessibilityLabel("Record Private Meeting")
                    } else {
                        Text("Record")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStartRecording)
                .help(model.startRecordingHelp)
                Button("Dismiss") { Task { await model.dismissPrompt() } }
                    .disabled(model.changingRecording)
                    .help("Dismiss this recording suggestion")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
    }

    private func editor(_ document: MeetingDocument) -> some View {
        @Bindable var document = document
        return VStack(alignment: .leading, spacing: 14) {
            meetingHeader(document)
            SpeakerStatusBanner(model: model, document: document)
            if !document.screenshotURLs.isEmpty || (model.canControlScreenCapture(for: document)
                && (model.screenShareDetected || model.manualShareOverride)) {
                screenshots(document)
            }
            if let brief = document.previousBrief {
                previousMeetingBrief(brief, document: document)
            }

            Rectangle().fill(ListenTokens.hairline).frame(height: 0.5).accessibilityHidden(true)
            meetingNotes(document)
                .layoutPriority(1)
        }
        .frame(maxWidth: ListenTokens.notesMeasure, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, ListenTokens.notesPadding)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ListenTokens.canvas)
        .sheet(isPresented: Binding(
            get: { document.audioSampleDraft != nil },
            set: { if !$0 { model.closeAudioSamples(in: document) } }
        ), onDismiss: {
            model.navigateAfterAudioDismissal(from: document.manifest.meetingID)
        }) {
            if let draft = document.audioSampleDraft {
                AudioSamplesSheet(model: model, document: document, draft: draft)
            }
        }
        .alert("New Person", isPresented: Binding(
            get: { document.newPersonAction != nil },
            set: { if !$0 { document.newPersonAction = nil } }
        ), presenting: document.newPersonAction) { action in
            TextField("Name", text: $document.newPersonName)
                .help("Enter the name for the new People profile")
            Button("Cancel", role: .cancel) {}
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

    private func meetingHeader(_ document: MeetingDocument) -> some View {
        let participants = MeetingParticipants.summarize(
            paragraphs: document.paragraphs,
            manifestParticipants: document.manifest.participants,
            calendarAttendees: document.attendeeNames
        )
        let start = document.manifest.startedAt
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField("Meeting Title", text: Binding(
                    get: { document.titleDraft ?? document.manifest.title },
                    set: { model.editTitle($0, in: document) }
                ))
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.45)
                .foregroundStyle(ListenTokens.inkPrimary)
                .textFieldStyle(.plain)
                .focused($focusedTitle, equals: document.manifest.meetingID)
                .disabled(!model.canEditTitle(for: document))
                .help("Edit the title of this meeting")
                .onSubmit { model.submitTitle(for: document.manifest.meetingID) }
                if document.suggestingTitle {
                    Text("Suggesting title…")
                        .font(.caption)
                        .foregroundStyle(ListenTokens.inkSecondary)
                        .fixedSize()
                }
            }
            ParticipantFlowLayout {
                HStack(spacing: 5) {
                    Text(start.formatted(date: .abbreviated, time: .shortened))
                    if let end = document.manifest.endedAt, end >= start {
                        Text("·")
                        Text((end.timeIntervalSince(start) / 60).formatted(.number.precision(.fractionLength(0))) + "m")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(ListenTokens.inkSecondary)
                .frame(minHeight: 24)

                if document.manifest.privacyMode {
                    Label("Private", systemImage: "lock.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ListenTokens.privacyIndigo)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(ListenTokens.privacyFill, in: Capsule(style: .continuous))
                        .help("This meeting uses on-device transcription and local-only storage")
                }
                if model.recordingMeetingID == document.manifest.meetingID
                    || document.manifest.captureMode.isSharedMicrophone {
                    let isShared = document.manifest.captureMode.isSharedMicrophone
                    Button {
                        Task { await model.toggleSharedMicrophone(for: document) }
                    } label: {
                        Label(isShared ? "Shared mic" : "Mic: Me only",
                              systemImage: isShared ? "person.2.fill" : "person.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(isShared ? ListenTokens.inkPrimary : ListenTokens.inkSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(ListenTokens.well, in: Capsule(style: .continuous))
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(TactileButtonStyle(compact: true))
                    .disabled(!model.canToggleSharedMicrophone(for: document))
                    .help(model.sharedMicrophoneHelp(for: document))
                }
                ForEach(participants) { participant in
                    participantChip(participant, in: document)
                }
            }
            if model.isFinalizing(document.manifest.meetingID) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Finishing transcript…")
                        .font(.caption)
                        .foregroundStyle(ListenTokens.inkSecondary)
                }
            }
            if document.manifest.status == .failed { transcriptionIncompleteBadge }
        }
    }

    private func meetingNotes(_ document: MeetingDocument) -> some View {
        let canEdit = model.canEditNotes(in: document) && !document.enhancing
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Notes").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if document.previousNotesBeforeEnhance != nil {
                    Button("Restore Original") { model.restoreOriginalNotes(in: document) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(!canEdit)
                        .help("Restore your notes from before AI enhancement")
                }
                copyButton(copied: document.copiedNotes, contentName: "notes") { model.copyNotes(in: document) }
                    .disabled(document.notes.isEmpty)
            }
            if document.enhancing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Enhancing notes from transcript…")
                    Spacer(minLength: 4)
                    Button("Cancel") { model.cancelEnhancement(in: document) }
                        .help("Cancel note enhancement")
                }
                .font(.callout)
                .controlSize(.small)
                .foregroundStyle(ListenTokens.aiIris)
                .padding(8)
                .background(ListenTokens.aiWash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            ZStack(alignment: .topLeading) {
                if document.editingNotes && canEdit {
                    NotesTextEditor(
                        text: Binding(get: { document.notes }, set: { model.editNotes($0, in: document) }),
                        onFinish: { document.editingNotes = false }
                    )
                    .transition(.opacity)
                } else {
                    NotesMarkdownView(
                        markdown: document.notes,
                        paragraphs: document.paragraphs,
                        document: document,
                        canEdit: canEdit,
                        onToggleTask: { line in model.toggleNoteTask(atLine: line, in: document) },
                        onStartEditing: { document.editingNotes = true },
                        onShowTranscriptParagraph: { id in
                            document.dismissCitationPopover()
                            document.followLiveTranscript = false
                            if document.ui.transcriptSpeakerMode == .only,
                               let activeSpeaker = document.ui.transcriptSpeakerID,
                               let target = document.paragraphs.first(where: { $0.id == id }),
                               VoiceprintStore.nameKey(target.speaker) != activeSpeaker {
                                document.ui.transcriptSpeakerMode = .highlight
                            }
                            withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                model.showTranscriptInspector()
                            }
                            document.requestedTranscriptParagraphID = id
                        }
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 70, maxHeight: .infinity, alignment: .topLeading)
            .animation(ListenMotion.animation(ListenMotion.notesCrossfade, reduceMotion: reduceMotion),
                       value: document.editingNotes)
            .onChange(of: canEdit) { if !canEdit { document.editingNotes = false } }
            .onDisappear { document.editingNotes = false }
        }
        .id(document.manifest.meetingID)
    }

    private func openPeople(profileID: String? = nil) {
        model.ui.peopleProfileID = profileID
        model.ui.showingPeopleSheet = true
    }

    private func participantChip(_ participant: MeetingParticipant, in document: MeetingDocument) -> some View {
        let ui = document.ui
        let hovered = ui.hoveredParticipantChip == participant.id
        let focusedInTranscript = ui.transcriptSpeakerID == participant.id
        return Button {
            withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                ui.activeParticipantChip = participant.id
            }
        } label: {
            HStack(spacing: 4) {
                PersonMonogram(name: participant.name, isSelf: participant.isSelf, size: 16)
                Text(participant.name)
                    .font(.caption.weight(participant.isSelf ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(participant.isSelf ? ListenTokens.privacyIndigo : ListenTokens.inkPrimary)
            .padding(.leading, 3)
            .padding(.trailing, 8)
            .frame(height: 24)
            .background(
                focusedInTranscript && !participant.isSelf ? ListenTokens.speakerHighlightFill
                    : (participant.isSelf ? ListenTokens.privacyFill : ListenTokens.well),
                in: Capsule(style: .continuous)
            )
            .overlay {
                Capsule(style: .continuous)
                    .fill(ListenTokens.inkPrimary.opacity(hovered ? 0.06 : 0))
                    .overlay {
                        Capsule(style: .continuous).strokeBorder(
                            focusedInTranscript
                                ? (participant.isSelf ? ListenTokens.privacyRim : ListenTokens.citationEdge)
                                : ListenTokens.hairline,
                            lineWidth: focusedInTranscript ? 1 : 0.5
                        )
                    }
                    .allowsHitTesting(false)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(compact: true))
        .onHover {
            if $0 { ui.hoveredParticipantChip = participant.id }
            else if ui.hoveredParticipantChip == participant.id { ui.hoveredParticipantChip = nil }
        }
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion), value: hovered)
        .popover(isPresented: Binding(
            get: { ui.activeParticipantChip == participant.id },
            set: { if !$0, ui.activeParticipantChip == participant.id { ui.activeParticipantChip = nil } }
        )) {
            participantPopover(participant, in: document)
                .transaction {
                    if reduceMotion {
                        $0.animation = nil
                        $0.disablesAnimations = true
                    }
                }
        }
    }

    private func participantPopover(_ participant: MeetingParticipant, in document: MeetingDocument) -> some View {
        let paragraphs = document.paragraphs.filter {
            VoiceprintStore.nameKey($0.speaker) == participant.id
        }
        var seenGroups: Set<String> = []
        let groups = paragraphs.filter { seenGroups.insert($0.speakerGroup).inserted }
        let clips = document.sampleClips(from: paragraphs)
        let profile = model.people.first {
            (participant.isSelf && $0.isSelf) || $0.displayName.caseInsensitiveCompare(participant.name) == .orderedSame
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PersonMonogram(name: participant.name, isSelf: participant.isSelf, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(participant.name).font(.callout.weight(.semibold))
                    let turns = participant.turnCount == 1 ? "turn" : "turns"
                    Text("\(participant.turnCount) \(turns) · \(elapsedTimestamp(participant.speakingDurationSec))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ListenTokens.inkSecondary)
                }
            }
            Divider()
            if participant.spoke {
                Button("Find & Highlight in Transcript", systemImage: "magnifyingglass") {
                    focusTranscriptSpeaker(participant.name, mode: .highlight, in: document)
                }
                Button("Show Only in Transcript", systemImage: "line.3.horizontal.decrease.circle") {
                    focusTranscriptSpeaker(participant.name, mode: .only, in: document)
                }
                if document.ui.transcriptSpeakerID == participant.id {
                    Button("Clear Transcript Filter", systemImage: "xmark.circle") {
                        document.ui.activeParticipantChip = nil
                        clearTranscriptSpeakerFocus(in: document)
                    }
                }
                Divider()
            }
            Menu("Rename / Assign Profile", systemImage: "person.crop.circle") {
                if groups.count == 1, let group = groups.first {
                    speakerAssignments(for: group, in: document)
                } else {
                    ForEach(groups, id: \.speakerGroup) { group in
                        let track = group.track == .mic ? "Microphone" : "System Audio"
                        Menu("\(track) · \(elapsedTimestamp(group.startSec, tenths: true))") {
                            speakerAssignments(for: group, in: document)
                        }
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(groups.isEmpty || !canAssignSpeaker(in: document))

            if !clips.isEmpty {
                Button("Add Voice Sample…", systemImage: "waveform") {
                    document.ui.activeParticipantChip = nil
                    let target: VoiceSampleTarget = if participant.isSelf || profile?.isSelf == true {
                        .me
                    } else if let profile {
                        .person(profile.id)
                    } else {
                        .newPerson
                    }
                    model.openParticipantAudioSamples(clips, target: target, in: document)
                }
                .disabled(!model.canUseMeetingAudio(in: document))
            }
            Button("Open in People", systemImage: "person.2") {
                document.ui.activeParticipantChip = nil
                openPeople(profileID: profile?.id)
            }
        }
        .buttonStyle(.borderless)
        .padding(12)
        .frame(width: 240, alignment: .leading)
    }

    private func previousMeetingBrief(_ brief: PreviousMeetingBrief, document: MeetingDocument) -> some View {
        @Bindable var ui = document.ui
        let date = brief.startedAt.formatted(date: .abbreviated, time: .omitted)
        return DisclosureGroup("Last Time We Met · \(date)", isExpanded: $ui.previousMeetingExpanded) {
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
        .padding(10)
        .modifier(ListenPaperSurface(radius: 12))
        .transaction { if reduceMotion { $0.animation = nil } }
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
            if model.recordingMeetingID == document.manifest.meetingID || document.manifest.endedAt != nil {
                let isShared = document.manifest.captureMode.isSharedMicrophone
                Button {
                    Task { await model.toggleSharedMicrophone(for: document) }
                } label: {
                    Label("Multiple Speakers on Mic",
                          systemImage: isShared ? "checkmark" : "person.2")
                }
                .disabled(!model.canToggleSharedMicrophone(for: document))
                .help(model.sharedMicrophoneHelp(for: document))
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

    @ViewBuilder
    private func revealInFinderButton(for meeting: MeetingManifest) -> some View {
        if !meeting.privacyMode {
            Button("Reveal in Finder", systemImage: "folder") {
                guard let url = model.directory(for: meeting) else { return }
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .help("Show this meeting’s folder in Finder")
        }
    }

    private func enhanceMenu(for document: MeetingDocument) -> some View {
        @Bindable var settings = model.settings
        let blocked = model.aiBlocked(for: document)
        return Menu {
            if blocked {
                Button(action: openLocalAISettings) {
                    Label("Cloud AI blocked · Enable Local AI…", systemImage: "lock")
                        .foregroundStyle(ListenTokens.aiIris)
                }
                Divider()
            }
            Picker("Enhance Template", selection: $settings.defaultEnhanceTemplate) {
                ForEach(EnhanceTemplate.allCases) { Text($0.displayName).tag($0) }
            }
        } label: {
            Label("Enhance", systemImage: "sparkles")
                .foregroundStyle(ListenTokens.aiIris)
        } primaryAction: {
            if blocked {
                openLocalAISettings()
            } else {
                Task { await model.enhance(document) }
            }
        }
        .disabled(!blocked && !model.canEnhance(document))
        .accessibilityValue(settings.defaultEnhanceTemplate.displayName)
        .help(enhanceHelp(for: document))
    }

    private func openLocalAISettings() {
        model.settingsDraft.selectedTab = .engines
        openSettings()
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
        @Bindable var ui = document.ui
        let count = document.screenshotURLs.count
        return DisclosureGroup(isExpanded: $ui.screenshotsExpanded) {
            if count == 0 {
                Text(model.screenShareDetected ? "Screen sharing detected" : "Display capture enabled")
                    .font(.caption)
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .padding(.top, 6)
            }
            if model.canControlScreenCapture(for: document), let error = model.screenshotError {
                Text(error).font(.caption).foregroundStyle(ListenTokens.inkSecondary)
            }
            if count > 0 {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(document.screenshotURLs, id: \.self) { url in
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                let shape = RoundedRectangle(cornerRadius: ListenTokens.cardRowRadius, style: .continuous)
                                ZStack {
                                    shape.fill(ListenTokens.well)
                                    if let image = model.screenshotThumbnails.image(for: url) {
                                        Image(nsImage: image)
                                            .resizable()
                                            .scaledToFit()
                                    }
                                }
                                .frame(width: 104, height: 58)
                                .clipShape(shape)
                                .overlay { shape.strokeBorder(ListenTokens.cardHairline, lineWidth: 0.5) }
                                .contentShape(shape)
                            }
                            .buttonStyle(TactileButtonStyle())
                            .accessibilityLabel("Screenshot")
                            .help("Open screenshot in Preview")
                            .task { await model.screenshotThumbnails.load(url) }
                        }
                    }
                }
                .frame(height: 58)
                .padding(.top, 6)
            }
        } label: {
            Label(count > 0 ? (count == 1 ? "1 screenshot" : "\(count) screenshots") : "Screenshots",
                  systemImage: "photo.on.rectangle").font(.callout)
        }
        .controlSize(.small)
        .padding(10)
        .modifier(ListenPaperSurface())
        .transaction { if reduceMotion { $0.animation = nil } }
    }

    private func focusTranscriptSpeaker(
        _ speakerName: String,
        mode: TranscriptSpeakerMode,
        in document: MeetingDocument,
        preferredParagraphID: TranscriptParagraph.ID? = nil
    ) {
        let key = VoiceprintStore.nameKey(speakerName)
        let ui = document.ui
        ui.activeParticipantChip = nil
        ui.transcriptSpeakerID = key
        ui.transcriptSpeakerMode = mode
        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: document.paragraphs,
            selectedSpeakerID: key,
            mode: mode,
            focusedParagraphID: preferredParagraphID
        )
        ui.focusedSpeakerParagraphID = selection.focusedParagraphID
        document.followLiveTranscript = false
        withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
            model.showTranscriptInspector()
        }
        ui.speakerScrollRequest = UUID()
    }

    private func clearTranscriptSpeakerFocus(in document: MeetingDocument) {
        let ui = document.ui
        ui.transcriptSpeakerID = nil
        ui.focusedSpeakerParagraphID = nil
        ui.speakerScrollRequest = nil
    }

    private func stepTranscriptSpeakerMatch(
        _ delta: Int,
        selection: TranscriptSpeakerSelection,
        in document: MeetingDocument
    ) {
        guard let nextID = TranscriptSpeakerFilter.steppedMatchID(
            in: selection.matchingParagraphIDs,
            current: selection.focusedParagraphID,
            delta: delta
        ) else { return }
        document.followLiveTranscript = false
        document.ui.focusedSpeakerParagraphID = nextID
        document.ui.speakerScrollRequest = UUID()
    }

    private func transcriptSpeakerChip(
        title: String,
        isSelf: Bool = false,
        count: Int? = nil,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if count != nil {
                    PersonMonogram(name: title, isSelf: isSelf, size: 15)
                }
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(selected ? ListenTokens.inkPrimary.opacity(0.75) : ListenTokens.inkTertiary)
                }
            }
            .foregroundStyle(selected && isSelf ? ListenTokens.privacyIndigo : ListenTokens.inkPrimary)
            .padding(.leading, count != nil ? 3 : 9)
            .padding(.trailing, 8)
            .frame(height: 24)
            .background(
                selected ? (isSelf ? ListenTokens.privacyFill : ListenTokens.citationPulse) : ListenTokens.well,
                in: Capsule(style: .continuous)
            )
            .overlay {
                Capsule(style: .continuous).strokeBorder(
                    selected ? (isSelf ? ListenTokens.privacyRim : ListenTokens.citationEdge) : ListenTokens.hairline,
                    lineWidth: selected ? 1 : 0.5
                )
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(compact: true))
    }

    private func transcriptSpeakerModeButton(
        _ title: String,
        mode: TranscriptSpeakerMode,
        selection: TranscriptSpeakerSelection,
        in document: MeetingDocument
    ) -> some View {
        let selected = document.ui.transcriptSpeakerMode == mode
        return Button {
            guard document.ui.transcriptSpeakerMode != mode else { return }
            withAnimation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion)) {
                document.ui.transcriptSpeakerMode = mode
            }
            if selection.focusedParagraphID != nil {
                document.followLiveTranscript = false
                document.ui.speakerScrollRequest = UUID()
            }
        } label: {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? ListenTokens.inkPrimary : ListenTokens.inkSecondary)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(selected ? ListenTokens.filterSelection : .clear, in: Capsule(style: .continuous))
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func transcript(_ document: MeetingDocument) -> some View {
        let ui = document.ui
        let isActiveMeeting = model.recordingMeetingID == document.manifest.meetingID
        let paragraphs = document.paragraphs
        let selection = TranscriptSpeakerFilter.resolve(
            paragraphs: paragraphs,
            selectedSpeakerID: ui.transcriptSpeakerID,
            mode: ui.transcriptSpeakerMode,
            focusedParagraphID: ui.focusedSpeakerParagraphID
        )
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 10) {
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
                            document.transcriptScrollStart = nil
                            performScrollToBottom(in: document, proxy: proxy)
                            document.ui.transcriptScrollToken &+= 1
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Jump to the latest transcript text")
                    }
                }
                if selection.speakers.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            transcriptSpeakerChip(title: "All", selected: !selection.isActive) {
                                clearTranscriptSpeakerFocus(in: document)
                            }
                            .help("Show all speakers")
                            ForEach(selection.speakers) { speaker in
                                let isSelected = selection.activeSpeakerID == speaker.id
                                transcriptSpeakerChip(
                                    title: speaker.name,
                                    isSelf: speaker.isSelf,
                                    count: speaker.turnCount,
                                    selected: isSelected
                                ) {
                                    if isSelected {
                                        clearTranscriptSpeakerFocus(in: document)
                                    } else {
                                        focusTranscriptSpeaker(speaker.name, mode: ui.transcriptSpeakerMode,
                                                               in: document)
                                    }
                                }
                                .help(isSelected ? "Clear speaker focus" : "Find, highlight, or filter \(speaker.name)")
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
                if selection.isActive {
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            transcriptSpeakerModeButton("Highlight", mode: .highlight, selection: selection,
                                                        in: document)
                                .help("Keep full transcript and highlight this speaker")
                            transcriptSpeakerModeButton("Only", mode: .only, selection: selection, in: document)
                                .help("Show only this speaker's turns")
                        }
                        .padding(2)
                        .background(ListenTokens.well, in: Capsule(style: .continuous))
                        Spacer(minLength: 4)
                        if selection.matchCount > 0 {
                            Text("\((selection.focusedMatchIndex ?? 0) + 1) / \(selection.matchCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(ListenTokens.inkSecondary)
                            HStack(spacing: 2) {
                                Button {
                                    stepTranscriptSpeakerMatch(-1, selection: selection, in: document)
                                } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(selection.matchCount < 2)
                                .help("Previous turn by this speaker")
                                .accessibilityLabel("Previous speaker turn")

                                Button {
                                    stepTranscriptSpeakerMatch(1, selection: selection, in: document)
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(selection.matchCount < 2)
                                .help("Next turn by this speaker")
                                .accessibilityLabel("Next speaker turn")
                            }
                        }
                        Button {
                            clearTranscriptSpeakerFocus(in: document)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(ListenTokens.inkSecondary)
                                .frame(width: 20, height: 20)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.borderless)
                        .help("Clear speaker filter")
                        .accessibilityLabel("Clear speaker filter")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(ListenTokens.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .transition(.opacity)
                }
                if document.turns.isEmpty {
                    Text("Transcript will appear here.").foregroundStyle(.secondary).font(.callout)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(selection.displayedParagraphs) { paragraph in
                                let isCitationHighlight = ui.highlightedParagraphID == paragraph.id
                                let isFocusedMatch = selection.isActive
                                    && selection.focusedParagraphID == paragraph.id
                                let isSpeakerMatch = selection.isActive
                                    && selection.mode == .highlight
                                    && selection.isMatching(paragraph)
                                let dimmed = selection.isActive
                                    && selection.mode == .highlight
                                    && !selection.isMatching(paragraph)
                                    && !isCitationHighlight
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
                                    Text(paragraph.text)
                                        .font(.system(size: 13.5))
                                        .lineSpacing(4.5)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .opacity(dimmed ? 0.55 : 1)
                                .background {
                                    if isCitationHighlight || isFocusedMatch {
                                        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        shape.fill(ListenTokens.citationPulse)
                                            .overlay(alignment: .leading) {
                                                Rectangle().fill(ListenTokens.citationEdge).frame(width: 2.5)
                                            }
                                            .clipShape(shape)
                                            .transition(.opacity)
                                    } else if isSpeakerMatch {
                                        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        shape.fill(ListenTokens.speakerHighlightFill)
                                            .overlay(alignment: .leading) {
                                                Rectangle().fill(ListenTokens.speakerHighlightEdge).frame(width: 2)
                                            }
                                            .clipShape(shape)
                                            .transition(.opacity)
                                    }
                                }
                                .id(paragraph.id)
                            }
                            Color.clear.frame(height: 1).id("transcript-bottom")
                        }
                        .padding(.top, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    .scrollPosition(Binding(
                        get: { ui.transcriptScrollPosition },
                        set: { ui.transcriptScrollPosition = $0 }
                    ))
                    .scrollIndicators(.visible)
                    .clipped()
                    .modifier(TranscriptScrollTracking(document: document))
                    .onChange(of: TranscriptTail(paragraphs: selection.displayedParagraphs), initial: true) {
                        guard isActiveMeeting, document.followLiveTranscript,
                              document.transcriptScrollStart == nil else { return }
                        document.ui.transcriptScrollToken &+= 1
                    }
                    .onChange(of: isActiveMeeting) {
                        if isActiveMeeting, document.followLiveTranscript {
                            document.ui.transcriptScrollToken &+= 1
                        }
                    }
                    .task(id: ui.transcriptScrollToken) {
                        guard ui.transcriptScrollToken > 0, isActiveMeeting,
                              document.followLiveTranscript else { return }
                        await Task.yield()
                        guard !Task.isCancelled, document.followLiveTranscript,
                              document.transcriptScrollStart == nil else { return }
                        performScrollToBottom(in: document, proxy: proxy)
                        try? await Task.sleep(for: .milliseconds(80))
                        guard !Task.isCancelled, document.followLiveTranscript,
                              document.transcriptScrollStart == nil else { return }
                        performScrollToBottom(in: document, proxy: proxy, animated: false)
                    }
                    .onChange(of: selection.activeSpeakerID, initial: true) { _, activeID in
                        if activeID == nil, ui.transcriptSpeakerID != nil {
                            clearTranscriptSpeakerFocus(in: document)
                        }
                    }
                    .onChange(of: ui.speakerScrollRequest, initial: true) { _, request in
                        guard request != nil else { return }
                        ui.speakerScrollRequest = nil
                        guard let targetID = selection.focusedParagraphID else { return }
                        ui.focusedSpeakerParagraphID = targetID
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(targetID, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: document.requestedTranscriptParagraphID, initial: true) { _, id in
                        guard let id else { return }
                        document.requestedTranscriptParagraphID = nil
                        guard paragraphs.contains(where: { $0.id == id }) else { return }
                        var revealedFromFilter = false
                        if ui.transcriptSpeakerMode == .only,
                           !selection.displayedParagraphs.contains(where: { $0.id == id }) {
                            ui.transcriptSpeakerMode = .highlight
                            revealedFromFilter = true
                        }
                        document.followLiveTranscript = false
                        if revealedFromFilter {
                            Task { @MainActor in
                                await Task.yield()
                                withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                    proxy.scrollTo(id, anchor: .center)
                                }
                            }
                        } else {
                            withAnimation(ListenMotion.animation(ListenMotion.popover, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                        withAnimation(ListenMotion.animation(ListenMotion.citationEntrance, reduceMotion: reduceMotion)) {
                            ui.highlightedParagraphID = id
                        }
                        ui.citationPulseID = UUID()
                    }
                    .task(id: ui.citationPulseID) {
                        guard let pulse = ui.citationPulseID else { return }
                        do {
                            try await Task.sleep(for: .milliseconds(reduceMotion ? 1_200 : 340))
                        } catch { return }
                        guard !Task.isCancelled, ui.citationPulseID == pulse else { return }
                        withAnimation(ListenMotion.animation(ListenMotion.citationFade, reduceMotion: reduceMotion)) {
                            ui.highlightedParagraphID = nil
                        }
                    }
                    .onDisappear {
                        document.transcriptScrollStart = nil
                        ui.highlightedParagraphID = nil
                        ui.citationPulseID = nil
                    }
                }
            }
        }
        .id(document.manifest.meetingID)
        .padding(18)
        .frame(maxHeight: .infinity, alignment: .topLeading)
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
        Button(action: action) {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .foregroundStyle(copied ? ListenTokens.statusSuccess : ListenTokens.inkSecondary)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion), value: copied)
        .help(copied ? "Copied to the clipboard" : "Copy \(contentName) to the clipboard")
    }

    private func performScrollToBottom(in document: MeetingDocument, proxy: ScrollViewProxy,
                                       animated: Bool = true) {
        let scroll = {
            document.ui.transcriptScrollPosition.scrollTo(edge: .bottom)
            proxy.scrollTo("transcript-bottom", anchor: .bottom)
        }
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: 0.22), scroll)
        } else {
            scroll()
        }
    }

    private struct TranscriptTail: Equatable {
        let count: Int
        let lastID: String?
        let lastTextCount: Int
        let lastText: String?

        init(paragraphs: [TranscriptParagraph]) {
            count = paragraphs.count
            lastID = paragraphs.last?.id
            lastTextCount = paragraphs.last?.text.count ?? 0
            lastText = paragraphs.last?.text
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

    private func canAssignSpeaker(in document: MeetingDocument) -> Bool {
        model.canLabelSpeakers && !document.editingSpeaker && !document.reanalyzing
            && !document.savingVoiceSample && !model.isFinalizing(document.manifest.meetingID)
            && !(document.manifest.endedAt == nil && model.changingRecording)
    }

    private func speakerAssignments(for paragraph: TranscriptParagraph, in document: MeetingDocument) -> some View {
        let selfName = model.people.first(where: \.isSelf)?.displayName
        return Group {
            if paragraph.speaker != "Me" && paragraph.speaker != selfName {
                Button("This is Me") {
                    document.ui.activeParticipantChip = nil
                    Task { await model.labelSpeaker(paragraph.speakerGroup, in: document) }
                }
                .help("Assign this speaker to your Me profile")
            }
            ForEach(model.people.filter { !$0.isSelf && $0.displayName != paragraph.speaker }) { person in
                Button(person.displayName) {
                    document.ui.activeParticipantChip = nil
                    Task { await model.labelSpeaker(paragraph.speakerGroup, in: document, person: person) }
                }
                .help("Assign this speaker to \(person.displayName)")
            }
            Button("New Person…") {
                document.ui.activeParticipantChip = nil
                document.newPersonName = ""
                document.newPersonAction = .assignSpeaker(paragraph.speakerGroup)
            }
            .help("Create a People profile and assign this speaker to it")
        }
    }

    private func speakerMenu(for paragraph: TranscriptParagraph, in document: MeetingDocument) -> some View {
        let others = model.people.filter { !$0.isSelf }
        let hasAudio = document.manifest.endedAt != nil && document.availableAudioTracks.contains(paragraph.track)
        let canAssign = canAssignSpeaker(in: document)
        let speakerKey = VoiceprintStore.nameKey(paragraph.speaker)
        let isFocusedSpeaker = document.ui.transcriptSpeakerID == speakerKey
        return Menu {
            if isFocusedSpeaker {
                if document.ui.transcriptSpeakerMode == .only {
                    Button("Highlight in Full Transcript", systemImage: "magnifyingglass") {
                        focusTranscriptSpeaker(paragraph.speaker, mode: .highlight, in: document,
                                               preferredParagraphID: paragraph.id)
                    }
                } else {
                    Button("Show Only \(paragraph.speaker)", systemImage: "line.3.horizontal.decrease.circle") {
                        focusTranscriptSpeaker(paragraph.speaker, mode: .only, in: document,
                                               preferredParagraphID: paragraph.id)
                    }
                }
                Button("Clear Speaker Filter", systemImage: "xmark.circle") {
                    clearTranscriptSpeakerFocus(in: document)
                }
            } else {
                Button("Highlight All by \(paragraph.speaker)", systemImage: "magnifyingglass") {
                    focusTranscriptSpeaker(paragraph.speaker, mode: .highlight, in: document,
                                           preferredParagraphID: paragraph.id)
                }
                Button("Show Only \(paragraph.speaker)", systemImage: "line.3.horizontal.decrease.circle") {
                    focusTranscriptSpeaker(paragraph.speaker, mode: .only, in: document,
                                           preferredParagraphID: paragraph.id)
                }
            }
            Divider()
            speakerAssignments(for: paragraph, in: document)
                .disabled(!canAssign)
            if hasAudio {
                Divider()
                let selection = MeetingAudioSelection(track: paragraph.track, startSec: paragraph.startSec,
                                                      endSec: paragraph.endSec)
                Button("Open in Audio & Voice Samples…", systemImage: "waveform") {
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
        .help("Click to filter, highlight, assign a speaker name, or save a voice sample")
    }
}

private struct WorkspaceToolbarBackground: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content.toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}

private struct TranscriptScrollTracking: ViewModifier {
    let document: MeetingDocument

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.onScrollPhaseChange { _, phase, context in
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
        } else {
            content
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

private struct GlassPillContainer<Content: View>: View {
    let isPrivate: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(height: ListenTokens.captureButtonHeight)
            .padding(ListenTokens.capturePillInset)
            .modifier(ListenGlassSurface(shape: Capsule(style: .continuous), isPrivate: isPrivate))
    }
}

private struct HomeRowHover: ViewModifier {
    let isHovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ListenTokens.cardRowRadius, style: .continuous)
        return content
            .background(ListenTokens.well.opacity(isHovered ? 1 : 0), in: shape)
            .contentShape(shape)
            .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                              opacityOnly: true), value: isHovered)
    }
}

private struct TranscriptChat: View {
    let model: AppModel
    @Bindable var document: MeetingDocument
    @FocusState private var composerFocused: Bool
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
                VStack(alignment: .leading, spacing: 8) {
                    Label(chatBlocked ? "Private meeting · Cloud AI blocked" : "Choose an AI engine to use chat.",
                          systemImage: chatBlocked ? "lock" : "sparkles")
                        .font(.callout)
                    Button(chatBlocked ? "Enable Local AI…" : "Choose Engine…") {
                        model.settingsDraft.selectedTab = .engines
                        openSettings()
                    }
                    .buttonStyle(.borderless)
                }
                .foregroundStyle(ListenTokens.aiIris)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ListenTokens.aiWash, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Spacer(minLength: 0)
            } else {
                thread
                if !document.asking, document.chatQuestion.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") {
                    recipePopup(matchingRecipes)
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
        return VStack(alignment: .leading, spacing: 0) {
            if !recipes.isEmpty {
                ScrollView {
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
                Divider()
            }
            Button("Manage Recipes…") {
                model.settingsDraft.selectedTab = .engines
                openSettings()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
        }
        .padding(4)
        .background { panelBackground(cornerRadius: 10, opacity: 0.32) }
    }

    private var composer: some View {
        let canSend = !document.asking && !document.chatQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Ask about this meeting", text: $document.chatQuestion,
                      prompt: Text("Ask anything or type / for recipes…"), axis: .vertical)
                .textFieldStyle(.plain)
                .focused($composerFocused)
                .onChange(of: document.ui.chatFocusRequest, initial: true) { _, _ in composerFocused = true }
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
