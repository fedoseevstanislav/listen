import AppKit
import CoreGraphics
import Foundation
import ListenCore
import ListenLocalANE
import Observation
import SwiftUI

enum SettingsTab: Hashable {
    case general, engines, dictation, calendars, dictionary
}

enum InspectorTab: Hashable {
    case transcript, chat
}

@MainActor @Observable
final class SettingsDraft {
    var selectedTab: SettingsTab = .general
    var showAdvancedGoogleOAuth: Bool
    var assemblyKey = ""
    var openAIKey = ""
    var googleSecret = ""
    var googleLabel = ""
    var credentialMessage: String?
    var showingPeopleSheet = false
    var vocabularyTerm = ""
    var replacementSpoken = ""
    var replacementWritten = ""
    var recipeSlash = ""
    var recipeTitle = ""
    var recipePrompt = ""
    var dictionaryMessage: String?
    var recipeMessage: String?

    init(showAdvancedGoogleOAuth: Bool) {
        self.showAdvancedGoogleOAuth = showAdvancedGoogleOAuth
    }
}

enum NewMeetingPersonAction {
    case assignSpeaker(String)
    case saveSample(MeetingAudioSelection)
}

@MainActor @Observable
final class MeetingDocument {
    let ui = MeetingUIState()

    struct ChatActionFeedback: Equatable {
        let index: Int
        let id = UUID()
    }

    var manifest: MeetingManifest
    var titleDraft: String?
    var notes: String
    var editingNotes = false {
        didSet { if editingNotes, !oldValue { dismissCitationPopover() } }
    }
    var hasUnsavedNotes = false
    @ObservationIgnored var notesRevision = 0
    @ObservationIgnored var recordingGeneration = 0
    private(set) var turns: [TranscriptTurn]
    private(set) var paragraphs: [TranscriptParagraph]
    @ObservationIgnored private var coalescingTask: Task<Void, Never>?
    @ObservationIgnored private(set) var coalescingGeneration: UInt64 = 0
    var followLiveTranscript = true
    private(set) var activeCitationKey: String?
    private var citationPopoverPinned = false
    private var hoveringCitationTriggerKey: String?
    private var hoveringCitationPopoverKey: String?
    @ObservationIgnored private var citationHoverTask: Task<Void, Never>?
    var requestedTranscriptParagraphID: TranscriptParagraph.ID?
    var screenshotURLs: [URL]
    var copiedNotes = false
    var copiedTranscript = false
    var sharingTranscriptToTelegram = false
    var sharedTranscriptToTelegram = false
    var chat: [ChatMessage] = []
    var chatQuestion = ""
    var asking = false
    var copiedChatMessage: ChatActionFeedback?
    var addedChatMessage: ChatActionFeedback?
    var enhancementTask: Task<String, any Error>?
    @ObservationIgnored var activeEnhancementRunID: UUID?
    @ObservationIgnored var canRestartEnhancement = false
    @ObservationIgnored var restartEnhancementForTranscriptUpdate = false
    var enhancing: Bool { enhancementTask != nil }
    var suggestingTitle = false
    var previousNotesBeforeEnhance: String?
    var previousBrief: PreviousMeetingBrief?
    var editingSpeaker = false
    var captureModePinnedByUser = false
    var availableAudioTracks: Set<AudioTrack> = []
    var hasAudioArchive: Bool { !availableAudioTracks.isEmpty }
    var audioSampleDraft: AudioSampleDraft?
    var savingVoiceSample = false
    var speakerStatusMessage: String? {
        didSet { speakerStatusOffersReidentify = false }
    }
    var speakerStatusOffersReidentify = false
    var reanalyzing = false
    var newPersonAction: NewMeetingPersonAction?
    var newPersonName = ""
    var attendeeNames: [String] { manifest.calendarAttendeeNames ?? [] }
    var clusterEmbeddings: [String: DiarizationResult.Embedding] = [:]
    @ObservationIgnored var transcriptRevision: Int
    @ObservationIgnored var liveTranscriptSequence = 0
    @ObservationIgnored var transcriptScrollStart: CGFloat?

    init(manifest: MeetingManifest, notes: String = "", turns: [TranscriptTurn] = [],
         paragraphs: [TranscriptParagraph]? = nil, screenshotURLs: [URL] = []) {
        self.manifest = manifest
        self.notes = notes
        self.turns = turns
        self.paragraphs = paragraphs ?? []
        self.screenshotURLs = screenshotURLs
        transcriptRevision = manifest.revision
        if paragraphs == nil && !turns.isEmpty {
            scheduleCoalescing(for: turns)
        }
    }

    func applyTurns(_ newTurns: [TranscriptTurn], precomputedParagraphs: [TranscriptParagraph]? = nil) {
        turns = newTurns
        coalescingGeneration &+= 1
        coalescingTask?.cancel()
        coalescingTask = nil
        if let precomputedParagraphs {
            paragraphs = precomputedParagraphs
        } else if newTurns.isEmpty {
            paragraphs = []
        } else {
            scheduleCoalescing(for: newTurns)
        }
    }

    func cancelCoalescing() {
        coalescingGeneration &+= 1
        coalescingTask?.cancel()
        coalescingTask = nil
    }

    func latestParagraphs() async -> [TranscriptParagraph] {
        while let pending = coalescingTask {
            await pending.value
        }
        return paragraphs
    }

    private func scheduleCoalescing(for snapshot: [TranscriptTurn]) {
        let generation = coalescingGeneration
        coalescingTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let next = TranscriptParagraph.coalescing(snapshot)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.coalescingGeneration == generation else { return }
                self.paragraphs = next
                self.coalescingTask = nil
            }
        }
    }

    func sampleClips(from paragraphs: [TranscriptParagraph]) -> [TranscriptParagraph] {
        paragraphs.filter {
            availableAudioTracks.contains($0.track) && $0.startSec.isFinite && $0.endSec.isFinite
                && $0.endSec - max(0, $0.startSec) >= VoiceprintStore.minSpeechDuration
        }
    }

    var transcript: String {
        turns.filter(\.isFinal).sorted { $0.startSec < $1.startSec }
            .map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
    }

    var transcriptForClipboard: String {
        paragraphs.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n\n")
    }

    func clearChat() {
        chat.removeAll()
        copiedChatMessage = nil
        addedChatMessage = nil
    }

    func showChatFeedback(at index: Int, in keyPath: ReferenceWritableKeyPath<MeetingDocument, ChatActionFeedback?>) {
        let feedback = ChatActionFeedback(index: index)
        self[keyPath: keyPath] = feedback
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard let self, self[keyPath: keyPath] == feedback else { return }
            self[keyPath: keyPath] = nil
        }
    }

    func setCitationTriggerHover(key: String, hovering: Bool) {
        if hovering {
            hoveringCitationTriggerKey = key
            guard !citationPopoverPinned else { return }
            citationHoverTask?.cancel()
            guard activeCitationKey != key else { return }
            citationHoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, !citationPopoverPinned,
                      hoveringCitationTriggerKey == key else { return }
                hoveringCitationPopoverKey = nil
                activeCitationKey = key
            }
        } else if hoveringCitationTriggerKey == key {
            hoveringCitationTriggerKey = nil
            if let activeCitationKey { scheduleCitationClose(key: activeCitationKey, delay: .milliseconds(250)) }
            else { citationHoverTask?.cancel() }
        }
    }

    func setCitationPopoverHover(key: String, hovering: Bool) {
        if hovering, activeCitationKey == key {
            hoveringCitationPopoverKey = key
            if hoveringCitationTriggerKey == nil || hoveringCitationTriggerKey == key {
                citationHoverTask?.cancel()
            }
        } else if !hovering, hoveringCitationPopoverKey == key {
            hoveringCitationPopoverKey = nil
            if hoveringCitationTriggerKey == nil, activeCitationKey == key {
                scheduleCitationClose(key: key, delay: .milliseconds(200))
            }
        }
    }

    func toggleCitationPin(key: String) {
        if activeCitationKey == key, citationPopoverPinned {
            dismissCitationPopover()
        } else {
            citationHoverTask?.cancel()
            if activeCitationKey != key { hoveringCitationPopoverKey = nil }
            activeCitationKey = key
            citationPopoverPinned = true
        }
    }

    func dismissCitationPopover() {
        citationHoverTask?.cancel()
        citationHoverTask = nil
        activeCitationKey = nil
        citationPopoverPinned = false
        hoveringCitationTriggerKey = nil
        hoveringCitationPopoverKey = nil
    }

    private func scheduleCitationClose(key: String, delay: Duration) {
        citationHoverTask?.cancel()
        guard !citationPopoverPinned else { return }
        citationHoverTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, activeCitationKey == key, !citationPopoverPinned,
                  hoveringCitationTriggerKey != key, hoveringCitationPopoverKey != key else { return }
            dismissCitationPopover()
        }
    }
}

struct MeetingSearchRequest: Equatable {
    let query: String
    fileprivate let revisions: [MeetingID: Int]
}

@MainActor @Observable
final class AppModel: ObservableObject {
    let settings: AppSettings
    let settingsDraft: SettingsDraft
    let peopleDraft = PeopleLibraryDraft()
    let ui = WorkspaceUIState()
    let calendar: CalendarController
    let audioPlayer = MeetingAudioPlayer()
    let screenshotThumbnails = ScreenshotThumbnailCache()
    var showInspector = false
    var inspectorTab: InspectorTab = .transcript
    private(set) var meetings: [MeetingManifest] = [] {
        didSet {
            if historyFilter == .privateOnly, !showsHistoryFilter { historyFilter = .all }
        }
    }
    var historyFilter: HistoryFilter = .all
    var meetingSearchQuery = ""
    private var searchedMeetings: (request: MeetingSearchRequest, ids: Set<MeetingID>)?
    var pendingDeleteMeeting: MeetingManifest?
    private(set) var prompt: MeetingPrompt? { didSet { syncMeetingOverlay() } }
    private(set) var captureState: CaptureStateMachine.State = .idle { didSet { syncMeetingOverlay() } }
    var selectedID: MeetingID? {
        didSet {
            guard oldValue != selectedID else { return }
            cancelPeopleNavigation()
            pendingAfterAudioDismiss = nil
            selectedMeetingLoad?.cancel()
            selectedMeetingLoad = nil
            if let id = oldValue, let document = documents[id] {
                closeAudioSamples(in: document)
                document.editingNotes = false
                document.ui.activeParticipantChip = nil
                document.dismissCitationPopover()
            }
            if let id = selectedID, documents[id] != nil {
                touchDocument(id)
            }
            evictStaleDocuments()
            audioPlayer.unload()
        }
    }
    var captureMode: CaptureMode {
        CaptureMode.defaultForRecording(
            sharedMicrophoneRoom: settings.sharedMicrophoneRoom,
            hasActiveCall: activeCall != nil
        )
    }
    var privacyMode: Bool {
        didSet {
            if privacyMode != oldValue { ui.privacyBounceToken &+= 1 }
            if privacyMode, !oldValue {
                cancelDictationLearning()
                dictationPolishTask?.cancel()
                dictationParakeet.requireCachedModels()
                Task { await dictation?.privacyModeEnabled() }
                if dictationState == .listening {
                    dictationParakeet.warm(cachedModelsOnly: true)
                    dictationHUDPrivacy = true
                    dictationHUD.setPrivacyMode(true)
                }
            }
        }
    }
    var error: String?
    var availableLocalModels: [String] = []
    var localModelsStatus: String?
    private(set) var loadingLocalModels = false
    private(set) var exportError: String?
    private var configuringStorage = true
    var storageReady: Bool { !configuringStorage && store != nil }
    private(set) var isQuitting = false
    var canStartRecording: Bool { storageReady && !isQuitting && !isRecording && !changingRecording }
    private(set) var changingRecording = false
    private(set) var finalizingMeetingIDs: Set<MeetingID> = []
    private(set) var isPaused = false { didSet { syncMeetingOverlay() } }
    private(set) var activeCall: ActiveConferenceCall?
    private(set) var callEndCountdown: (appName: String, secondsRemaining: Int)? {
        didSet { syncMeetingOverlay() }
    }
    private(set) var recordingWaveformLevels: [Double] = Array(repeating: 0, count: 7)
    private(set) var recordingWaveLevel: Double = 0
    private(set) var recordingElapsedSec: Double = 0

    private(set) var manualShareOverride = false
    private(set) var screenShareDetected = false
    private(set) var screenshotAccess = false
    private(set) var screenshotError: String?
    private(set) var dictationState: DictationController.State = .idle
    private(set) var dictationError: String?
    private(set) var hotkeyError: String?
    private(set) var dictationAccessibility = false
    private(set) var dictionary = PersonalDictionary()
    private(set) var dictionarySuggestions: [DictionarySuggestion] = []
    private(set) var chatRecipes = ChatRecipe.builtIns

    @ObservationIgnored private var screenshotMonitor: ScreenShareMonitor?
    private let hotkey = GlobalHotkeyManager()
    @ObservationIgnored private var shortcutRecording = false
    @ObservationIgnored private var dictationAudio: AudioEngineDictationCapturer?
    @ObservationIgnored private var dictation: DictationController?
    @ObservationIgnored private var dictationUpdates: Task<Void, Never>?
    @ObservationIgnored private var dictationLevels: Task<Void, Never>?
    @ObservationIgnored private var dictationHUDPrivacy = false
    private let dictationHUD = DictationHUDController()
    private let meetingOverlay = MeetingOverlayController()
    @ObservationIgnored var openWorkspaceAction: (@MainActor () -> Void)?
    @ObservationIgnored weak var workspaceWindow: NSWindow?
    @ObservationIgnored private var dictationCommand: Task<Void, Never>?
    @ObservationIgnored private var dictationPolishTask: Task<String, Never>?
    @ObservationIgnored private let dictationEditObserver = DictationEditObserver()
    @ObservationIgnored private var dictationLearningWrite: Task<Void, Never>?
    @ObservationIgnored private var dictionarySuggestionStore: DictionarySuggestionStore?
    @ObservationIgnored private var dictionarySuggestionUpdate: Task<Void, Never>?
    private let dictationParakeet = DictationParakeetCache { cachedModelsOnly in
        try await FluidAudioParakeetProvider(diarizeChunks: false, cachedModelsOnly: cachedModelsOnly)
    }

    private(set) var people: [SpeakerProfile] = []
    private(set) var voiceSamples: [String: [VoiceEmbeddingSample]] = [:]
    private(set) var enrollingProfileID: String?
    private(set) var enrollmentCountdown = 0
    private(set) var enrollmentLevel = 0.0
    private var recordingVoiceSample = false
    @ObservationIgnored private var diarizer: FluidAudioDiarizer?
    @ObservationIgnored private var cachedDiarizer: FluidAudioDiarizer?
    @ObservationIgnored private var attributionLog: SpeakerAttributionLog?
    @ObservationIgnored private var peopleReloadRevision = 0
    private var voiceprints: VoiceprintStore?
    private var sweeper: AudioArchiveSweeper?
    private var speakerResolver: HybridSpeakerResolver?
    private let zoom = ZoomAccessibilityHintProvider()
    private var paths: StoragePaths?
    private var store: MeetingStore?
    private var engine: AudioCaptureEngine?
    private var documents: [MeetingID: MeetingDocument] = [:]
    @ObservationIgnored private var documentAccessOrder: [MeetingID] = []
    @ObservationIgnored private var selectedMeetingLoad: Task<Void, Never>?
    @ObservationIgnored private var peopleNavigationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingAfterAudioDismiss: (meetingID: MeetingID, intent: PeopleNavigationIntent?)?
    private var deletingMeetingIDs: Set<MeetingID> = []
    private var activeID: MeetingID? { didSet { syncMeetingOverlay() } }
    @ObservationIgnored private var detector: CallDetector?
    @ObservationIgnored private var callEndMonitor = CallEndMonitor()
    @ObservationIgnored private var callEndTask: Task<Void, Never>?
    @ObservationIgnored private var pipeline: Task<Void, Never>?
    @ObservationIgnored private var liveSpeakers: Task<Void, Never>?
    @ObservationIgnored private var recordingLevels: Task<Void, Never>?
    @ObservationIgnored private var recordingWaveMeter = VoiceWaveMeter(barCount: 7)
    @ObservationIgnored private var accumulatedElapsedSec: Double = 0
    @ObservationIgnored private var activeSegmentStart: ContinuousClock.Instant?
    @ObservationIgnored private var continuationStartSec: Double?
    @ObservationIgnored private var recordingSpeakerResolver: HybridSpeakerResolver?
    @ObservationIgnored private var liveSpeakerSequence = 0
    @ObservationIgnored private var transcriber: Task<ArchiveTranscriber, any Error>?
    @ObservationIgnored private var finalizingTasks: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var triggerDeadline: Task<Void, Never>?
    @ObservationIgnored private var retentionTask: Task<Void, Never>?
    @ObservationIgnored private var noteWrites: [MeetingID: Task<Void, any Error>] = [:]
    @ObservationIgnored private var titleWrites: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var triggerRevision = 0
    @ObservationIgnored private var meetingListRevision = 0

    init() {
        let settings = AppSettings()
        self.settings = settings
        settingsDraft = SettingsDraft(
            showAdvancedGoogleOAuth: !settings.googleAccounts.isEmpty || !settings.googleClientID.isEmpty
        )
        calendar = CalendarController(settings: settings)
        privacyMode = settings.defaultPrivacy
        settings.onAutoStopDisabled = { [weak self] in self?.clearCallEndCountdown() }
        settings.onOverlayPreferenceChanged = { [weak self] in self?.syncMeetingOverlay() }
        settings.onAutoStartEnabled = { [weak self] in self?.scheduleTriggers() }
        settings.onDictationLearningDisabled = { [weak self] in self?.cancelDictationLearning() }
    }

    deinit {
        callEndTask?.cancel()
        dictationUpdates?.cancel()
        dictationLevels?.cancel()
        dictationPolishTask?.cancel()
        dictationLearningWrite?.cancel()
    }

    var currentDocument: MeetingDocument? { selectedID.flatMap { documents[$0] } }
    var isRecording: Bool { activeID != nil }
    var recordingMeetingID: MeetingID? { captureState == .finalizing ? nil : activeID }
    var recordingMeeting: MeetingManifest? { recordingMeetingID.flatMap { documents[$0]?.manifest } }
    var recordingPrivacyMode: Bool { activeID.flatMap { documents[$0]?.manifest.privacyMode } ?? false }
    var canToggleRecording: Bool { isRecording ? !changingRecording : canStartRecording }
    var canToggleRecordingPause: Bool { recordingMeetingID != nil && !changingRecording }
    var canTogglePrivacyMode: Bool { !isRecording && !changingRecording && !isQuitting }
    var hasAssemblyAIKey: Bool { settings.hasAssemblyAIKey }
    var transcriptionReady: Bool { settings.speechEngine == .parakeet || hasAssemblyAIKey }
    var setupNeedsAttention: Bool { !transcriptionReady || dictationHotkeyWarning != nil }
    var nextEvent: CalendarEvent? { calendar.events.first { !$0.isAllDay && $0.startsAt >= Date() } }
    var meetingsFolder: URL { paths?.exportRoot ?? URL(fileURLWithPath: settings.exportFolder, isDirectory: true) }
    var promptTitle: String? {
        guard let prompt else { return nil }
        if let event = prompt.event { return event.title }
        if let appName = activeCall?.appName { return "\(appName) call detected" }
        return "Call detected — microphone in use"
    }

    private func syncMeetingOverlay() {
        meetingOverlay.sync(with: self)
    }

    func isFinalizing(_ id: MeetingID) -> Bool { finalizingMeetingIDs.contains(id) }

    func toggleInspector() {
        showInspector.toggle()
    }

    func showChatInspector() {
        guard let document = currentDocument else { return }
        inspectorTab = .chat
        showInspector = true
        document.ui.chatFocusRequest &+= 1
    }

    func showTranscriptInspector() {
        inspectorTab = .transcript
        showInspector = true
    }

    func togglePrivacyMode() {
        guard canTogglePrivacyMode else { return }
        privacyMode.toggle()
    }

    static let privacyModeHelp = "Use on-device transcription and local-only storage for new recordings and dictation"

    var privacyModeHelp: String {
        if changingRecording { return "Wait for the recording change to finish" }
        if isRecording { return "Stop the current recording before changing Privacy Mode" }
        return Self.privacyModeHelp
    }

    var startRecordingHelp: String {
        if !storageReady { return "Listen is opening meeting storage" }
        if changingRecording { return "Wait for the recording change to finish" }
        if isRecording { return "Stop the current recording before starting another" }
        return "Start recording a new meeting"
    }

    var stopRecordingHelp: String {
        if captureState == .finalizing { return "Listen is finishing the recording" }
        if changingRecording { return "Wait for the recording change to finish" }
        return "Stop recording and finalize the meeting"
    }

    private static let missingAssemblyAIKey = "Add an AssemblyAI key or choose Parakeet Ultra (On-Device) in Settings."
    private static let unreadableAssemblyAIKey = "The AssemblyAI credential could not be read from Keychain."

    func useLocalParakeet() {
        settings.speechEngine = .parakeet
        if error == Self.missingAssemblyAIKey || error == Self.unreadableAssemblyAIKey { error = nil }
    }

    var dictationStatus: String? {
        switch dictationState {
        case .idle: return nil
        case .listening: return "Listening for dictation"
        case .transcribing: return "Transcribing dictation…"
        case .error(let message): return message
        }
    }

    var dictationHotkeyWarning: String? {
        guard settings.dictationHotkeyEnabled else { return nil }
        return hotkeyError ?? (dictationAccessibility ? nil : "Accessibility permission needed")
    }

    var dictationReady: Bool {
        settings.dictationHotkeyEnabled && dictationAccessibility && hotkeyError == nil
    }

    func dismissDictationError() {
        guard let message = dictationError else { return }
        dictationError = nil
        Task { await dictation?.dismissError(message) }
    }

    func canControlScreenCapture(for document: MeetingDocument) -> Bool {
        recordingMeetingID == document.manifest.meetingID && !isPaused
    }

    func setManualShareOverride(_ enabled: Bool) {
        guard !isPaused, let screenshotMonitor else { return }
        manualShareOverride = enabled
        Task { await screenshotMonitor.setManualShareOverride(enabled) }
    }

    func requestScreenshotAccess() {
        screenshotAccess = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        if screenshotAccess { screenshotError = nil }
    }

    func refreshDictationAccessibility() {
        dictationAccessibility = PasteboardTextInserter.hasAccessibilityAccess
        if dictationAccessibility { hotkey.retryKeyboardTap() }
    }

    func setShortcutRecording(_ recording: Bool) {
        guard shortcutRecording != recording else { return }
        shortcutRecording = recording
        configureDictationHotkey()
    }

    func configureDictationHotkey() {
        hotkeyError = nil
        guard settings.dictationHotkeyEnabled else {
            hotkey.unregister()
            if let dictation {
                let previous = dictationCommand
                dictationCommand = Task {
                    await previous?.value
                    await dictation.cancelHotkeySession()
                }
            }
            return
        }
        guard !shortcutRecording, dictation != nil else {
            hotkey.unregister()
            return
        }
        do {
            try hotkey.register(settings.dictationShortcut) { [weak self] down in
                guard let self, settings.dictationHotkeyEnabled else { return }
                sendDictation(down ? .hotkeyPressed : .hotkeyReleased)
            }
        } catch {
            hotkeyError = "This shortcut is unavailable. Choose another shortcut."
        }
    }

    func sendDictation(_ action: DictationController.Action) {
        guard !isQuitting, !recordingVoiceSample, let dictation else { return }
        let previous = dictationCommand
        let mode = settings.dictationMode
        let privacy = privacyMode
        let timestamp = ProcessInfo.processInfo.systemUptime
        dictationCommand = Task {
            await previous?.value
            await dictation.handle(action, mode: mode, privacyMode: privacy || privacyMode, timestamp: timestamp)
        }
    }

    var canToggleDictationFromMenu: Bool {
        dictation != nil && !isQuitting && !recordingVoiceSample && dictationState != .transcribing
    }

    func toggleDictationFromMenu() {
        guard canToggleDictationFromMenu else { return }
        sendDictation(.menuToggle)
    }

    private func configureDictationStorage(_ paths: StoragePaths) async {
        if let dictationAudio {
            await dictationAudio.configureStorage(paths)
            return
        }
        let audio = AudioEngineDictationCapturer(paths: paths)
        let inserter = PasteboardTextInserter()
        inserter.shouldCaptureInsertionAnchor = { [weak self] in self?.allowsDictationLearning == true }
        inserter.onInserted = { [weak self] anchor in self?.observeDictationEdits(anchor) }
        let controller = DictationController(audio: audio, textInserter: inserter,
                                             isPrivacyEnabled: { [weak self] in
            await self?.privacyMode ?? true
        }, dictionary: { [weak self] in
            await self?.dictionary ?? PersonalDictionary()
        }, cleanFillers: { [weak self] in
            await self?.settings.dictationCleanFillers ?? false
        }, polishText: { [weak self] text, vocabulary, privateSession in
            await self?.polishDictation(text, vocabulary: vocabulary, privateSession: privateSession) ?? text
        }, onListening: { [weak self] privateSession in
            await self?.dictationDidStart(privateSession: privateSession)
        }) { [weak self] privacy in
            guard let self else { throw CancellationError() }
            return try await self.dictationDispatcher(privateSession: privacy)
        }
        dictationAudio = audio
        dictation = controller
        hotkey.monitorKeyboard(onEscape: { [weak self] in
            guard let self else { return false }
            sendDictation(.escapeCancel)
            return dictationState == .listening
        }, onChordCancel: { [weak self] in
            self?.sendDictation(.chordCancel)
        })
        dictationUpdates = Task { [weak self, states = controller.states] in
            for await state in states {
                guard let self else { return }
                updateDictationState(state, controller: controller, audio: audio)
                refreshDictationAccessibility()
            }
        }
        refreshDictationAccessibility()
        configureDictationHotkey()
    }

    private func updateDictationState(_ state: DictationController.State, controller: DictationController,
                                      audio: AudioEngineDictationCapturer) {
        let wasDictating = isDictating
        dictationState = state
        if wasDictating, !isDictating, settings.autoStartOnCall, detector?.isActive == true {
            scheduleTriggers()
        }
        dictationLevels?.cancel()
        dictationLevels = nil
        if case .error(let message) = state { dictationError = message }
        if state == .listening {
            dictationError = nil
            dictationHUDPrivacy = privacyMode
        }
        dictationHUD.update(state: state, level: 0, privacyMode: dictationHUDPrivacy) { message in
            Task { await controller.dismissError(message) }
        }
        guard state == .listening else { return }
        dictationLevels = Task { [weak self] in
            while !Task.isCancelled {
                let level = await audio.takeLevel()
                guard !Task.isCancelled, let self, dictationState == .listening else { return }
                dictationHUD.update(state: .listening, level: level, privacyMode: dictationHUDPrivacy)
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            }
        }
    }

    private func polishDictation(_ text: String, vocabulary: [String], privateSession: Bool) async -> String {
        let privacyMode = privateSession || self.privacyMode
        guard !Task.isCancelled, !isQuitting, settings.dictationLLMPolish, !aiBlocked(forPrivacyMode: privacyMode),
              let llm = try? self.llm(forPrivacyMode: privacyMode), llm.supportsGeneration else { return text }
        let task = Task {
            await DictationCleanup.polish(text) {
                try await llm.polishDictation(text: text, vocabulary: vocabulary, privacyMode: privacyMode)
            }
        }
        dictationPolishTask = task
        defer { dictationPolishTask = nil }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return task.isCancelled ? text : result
    }

    private var allowsDictationLearning: Bool {
        !privacyMode && settings.dictationLearnFromEdits && storageReady && !isQuitting
    }

    private func observeDictationEdits(_ anchor: DictationInsertionAnchor) {
        dictationEditObserver.observe(anchor: anchor, isAllowed: { [weak self] in
            self?.allowsDictationLearning == true
        }, onCorrections: { [weak self] pairs in
            guard let self, allowsDictationLearning else { return }
            dictationLearningWrite = updateDictionarySuggestions { [weak self] store in
                guard let self, allowsDictationLearning else { throw CancellationError() }
                return try await store.record(pairs, existingDictionary: dictionary)
            }
        })
    }

    private func cancelDictationLearning() {
        dictationEditObserver.cancel()
        dictationLearningWrite?.cancel()
        dictationLearningWrite = nil
    }

    private func dictationSpeechRoute(privateSession: Bool) -> DictationSpeechRoute {
        DictationSpeechRoute(engine: settings.dictationSpeechEngine, privateSession: privateSession, privacyMode: privacyMode)
    }

    private func dictationDidStart(privateSession: Bool) {
        cancelDictationLearning()
        if case .parakeet(let cachedModelsOnly) = dictationSpeechRoute(privateSession: privateSession) {
            dictationParakeet.warm(cachedModelsOnly: cachedModelsOnly)
        }
    }

    private func speechKeyterms(attendees: [String] = []) -> [String] {
        dictionary.assemblyAIKeyterms(attendees: attendees, people: people.lazy.map(\.displayName))
    }

    private func dictationDispatcher(privateSession: Bool) async throws -> STTDispatcher {
        switch dictationSpeechRoute(privateSession: privateSession) {
        case .parakeet(let cachedModelsOnly):
            do {
                let provider = try await dictationParakeet.provider(cachedModelsOnly: cachedModelsOnly)
                return STTDispatcher(provider: provider)
            } catch where cachedModelsOnly && !(error is CancellationError) {
                throw DictationController.ConfigurationError.privateModelsUnavailable
            }
        case .assemblyAI:
            guard let key = try settings.assemblyAIKey(), !key.isEmpty else {
                throw DictationController.ConfigurationError.missingSpeechCredential
            }
            let keyterms = settings.cloudKeytermsPrompting ? speechKeyterms() : []
            return STTDispatcher(provider: AssemblyAIProvider(apiKey: key, maxPollAttempts: 90,
                                                               keytermsPrompt: keyterms,
                                                               languageCodes: settings.resolvedSpeechLanguageCodes,
                                                               enableCloudDiarization: false))
        }
    }

    func startup() async {
        guard !started else { return }
        started = true
        do {
            let initial: StoragePaths
            do {
                initial = try validatedExport(settings.exportFolder)
            } catch {
                exportError = exportMessage(error)
                initial = try StoragePaths(exportRoot: AppSettings.defaultExport)
            }
            do { try AudioArchiveSweeper.sweepOrphanedTempAudio(in: initial) }
            catch { self.error = "Listen could not remove leftover dictation audio." }
            Task.detached(priority: .utility) { _ = TranscriptShareExport.pruneAndScheduleRemaining() }
            await configureStorage(initial)
        } catch {
            self.error = "Listen could not open its meeting storage."
        }
        configuringStorage = false
        let detector = CallDetector(
            onCallChange: { [weak self] in self?.handleActiveCallChanged($0) },
            onChange: { [weak self] _ in self?.scheduleTriggers() }
        )
        self.detector = detector
        do { try detector.start() } catch { self.error = "Microphone activity monitoring is unavailable." }
        calendar.start { [weak self] in self?.scheduleTriggers() }
        retentionTask = Task(priority: .background) { [weak self] in
            while !Task.isCancelled {
                await self?.sweepArchives()
                do { try await Task.sleep(for: .seconds(21_600)) } catch { break }
            }
        }
    }

    func changeExport(_ value: String) async {
        guard finalizingMeetingIDs.isEmpty else {
            exportError = "Wait for meetings to finish transcribing before changing the Meetings Folder."
            return
        }
        guard !configuringStorage, !isRecording, !changingRecording, !isQuitting else { return }
        if recordingVoiceSample {
            exportError = "Finish recording the voice sample before changing the Meetings Folder."
            return
        }
        do {
            let updated = try validatedExport(value)
            if updated.exportRoot == paths?.exportRoot {
                settings.exportFolder = updated.exportRoot.path
                exportError = nil
                return
            }
            configuringStorage = true
            changingRecording = true
            defer {
                configuringStorage = false
                changingRecording = false
                scheduleTriggers()
            }
            do { try await flushDirtyNotes() }
            catch {
                exportError = "The Meetings Folder could not be changed because unsaved notes could not be saved."
                return
            }
            await configureStorage(updated)
            settings.exportFolder = updated.exportRoot.path
            exportError = nil
            await sweepArchives()
        } catch {
            exportError = exportMessage(error)
        }
    }

    private func validatedExport(_ value: String) throws -> StoragePaths {
        let path = (value.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw StoragePathError.invalidFileURL }
        return try StoragePaths(exportRoot: URL(fileURLWithPath: path, isDirectory: true))
    }

    private func exportMessage(_ error: any Error) -> String {
        if error is PathOverlapError { return "Choose a folder outside the private Listen store and its parent folders." }
        return "Choose a valid, accessible Meetings Folder."
    }

    private func configureStorage(_ paths: StoragePaths) async {
        guard activeID == nil else { return }
        cancelPeopleNavigation()
        pendingAfterAudioDismiss = nil
        closeAudioSamples(in: currentDocument)
        for document in documents.values {
            document.cancelCoalescing()
            cancelEnhancement(in: document)
        }
        searchedMeetings = nil
        self.paths = paths
        await loadLanguageSettings(paths)
        let store = MeetingStore(paths: paths, onLifecycleEvent: DistributedMeetingEventPublisher.publish)
        self.store = store
        if let engine { await engine.configureStorage(paths) }
        else { engine = AudioCaptureEngine(paths: paths) }
        await configureDictationStorage(paths)
        voiceprints = nil
        sweeper = nil
        diarizer = nil
        cachedDiarizer = nil
        attributionLog = nil
        speakerResolver = nil
        people = []
        voiceSamples = [:]
        peopleDraft.message = nil
        do {
            let voiceprints = try VoiceprintStore(paths: paths)
            let diarizer = FluidAudioDiarizer()
            let cachedDiarizer = FluidAudioDiarizer(cachedModelsOnly: true)
            let attributionLog = SpeakerAttributionLog(paths: paths)
            self.voiceprints = voiceprints
            self.diarizer = diarizer
            self.cachedDiarizer = cachedDiarizer
            self.attributionLog = attributionLog
            sweeper = AudioArchiveSweeper(paths: paths, store: voiceprints)
            speakerResolver = HybridSpeakerResolver(diarizer: diarizer, voiceprints: voiceprints,
                                                    meetings: store, zoom: zoom,
                                                    attributionLog: attributionLog)
            if let pruned = try? await voiceprints.pruneContaminatedSamples(), !pruned.isEmpty {
                await attributionLog.logPrunedSamples(pruned)
            }
            try await reloadPeople()
        } catch {
            peopleDraft.message = "The voiceprint store could not be opened."
        }
        for document in documents.values { document.cancelCoalescing() }
        documents.removeAll()
        documentAccessOrder.removeAll()
        meetings.removeAll()
        selectedID = nil
        pendingDeleteMeeting = nil
        do { try await store.recoverInterruptedMeetings() }
        catch { self.error = "An interrupted meeting could not be recovered." }
        await refreshMeetings()
        if let sweeper {
            for meeting in meetings {
                guard let endedAt = meeting.endedAt, meeting.status == .final || meeting.status == .failed else { continue }
                do {
                    try await sweeper.registerExistingArchive(meetingID: meeting.meetingID, retention: settings.retention,
                                                             createdAt: endedAt)
                } catch {
                    self.error = "Listen could not register a raw audio archive."
                }
            }
            do { try await sweeper.updateRetention(settings.retention) }
            catch { self.error = "Listen could not update audio retention." }
        }
    }

    private func loadLanguageSettings(_ paths: StoragePaths) async {
        cancelDictationLearning()
        await dictionarySuggestionUpdate?.value
        dictionarySuggestionUpdate = nil
        settingsDraft.dictionaryMessage = nil
        do { dictionary = try PersonalDictionaryStore(paths: paths).load() }
        catch { settingsDraft.dictionaryMessage = "The personal dictionary could not be opened." }
        let suggestions = DictionarySuggestionStore(paths: paths)
        dictionarySuggestionStore = suggestions
        do { dictionarySuggestions = try await suggestions.load() }
        catch {
            dictionarySuggestions = []
            settingsDraft.dictionaryMessage = "Dictionary suggestions could not be opened."
        }
        settingsDraft.recipeMessage = nil
        do { chatRecipes = try ChatRecipeStore(paths: paths).load() }
        catch { settingsDraft.recipeMessage = "Chat recipes could not be opened." }
    }

    func saveDictionary(_ updated: PersonalDictionary) -> Bool {
        guard storageReady, let paths else { return false }
        do {
            let store = PersonalDictionaryStore(paths: paths)
            _ = try store.load()
            try store.save(updated)
            dictionary = updated
            settingsDraft.dictionaryMessage = nil
            return true
        } catch {
            settingsDraft.dictionaryMessage = "The personal dictionary could not be saved."
            return false
        }
    }

    func approveSuggestionAsReplacement(_ suggestion: DictionarySuggestion) {
        var updated = dictionary
        if let index = updated.replacements.firstIndex(where: {
            $0.spoken.caseInsensitiveCompare(suggestion.spoken) == .orderedSame
        }) {
            let id = updated.replacements[index].id
            updated.replacements[index] = ReplacementRule(id: id, spoken: suggestion.spoken, written: suggestion.written)
        } else {
            updated.replacements.append(ReplacementRule(spoken: suggestion.spoken, written: suggestion.written))
        }
        approveSuggestion(suggestion, in: updated)
    }

    func approveSuggestionAsWord(_ suggestion: DictionarySuggestion) {
        approveSuggestion(suggestion, in: dictionary)
    }

    private func approveSuggestion(_ suggestion: DictionarySuggestion, in dictionary: PersonalDictionary) {
        var updated = dictionary
        if let index = updated.terms.firstIndex(where: { $0.caseInsensitiveCompare(suggestion.written) == .orderedSame }) {
            updated.terms[index] = suggestion.written
        } else {
            updated.terms.append(suggestion.written)
        }
        if saveDictionary(updated) { dismissSuggestion(suggestion) }
    }

    func dismissSuggestion(_ suggestion: DictionarySuggestion) {
        _ = updateDictionarySuggestions { store in try await store.dismiss(id: suggestion.id) }
    }

    private func updateDictionarySuggestions(
        _ update: @escaping @MainActor (DictionarySuggestionStore) async throws -> [DictionarySuggestion]
    ) -> Task<Void, Never>? {
        guard storageReady, let store = dictionarySuggestionStore else { return nil }
        let previous = dictionarySuggestionUpdate
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                self?.dictionarySuggestions = try await update(store)
            } catch is CancellationError {
                return
            } catch {
                self?.settingsDraft.dictionaryMessage = "Dictionary suggestions could not be saved."
            }
        }
        dictionarySuggestionUpdate = task
        return task
    }

    func saveChatRecipes(_ updated: [ChatRecipe]) -> Bool {
        guard storageReady, let paths else { return false }
        do {
            let store = ChatRecipeStore(paths: paths)
            _ = try store.load()
            try store.save(updated)
            chatRecipes = updated
            settingsDraft.recipeMessage = nil
            return true
        } catch {
            settingsDraft.recipeMessage = "Chat recipes could not be saved."
            return false
        }
    }

    func returnToMeetings() {
        selectedID = nil
    }

    func loadSelectedMeeting(_ id: MeetingID?) async {
        guard let id, selectedID == id, !Task.isCancelled, !deletingMeetingIDs.contains(id) else { return }
        if let selectedMeetingLoad {
            await selectedMeetingLoad.value
            return
        }
        // Workspace and People can request the same selection before its document is ready.
        let load = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { selectedMeetingLoad = nil } }
            await loadMeetingDocument(for: id)
        }
        selectedMeetingLoad = load
        await load.value
    }

    private static func coalesceParagraphsOffMain(_ turns: [TranscriptTurn]) async -> [TranscriptParagraph] {
        guard !turns.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            TranscriptParagraph.coalescing(turns)
        }.value
    }

    private static func formatTranscriptOffMain(
        paragraphs: [TranscriptParagraph],
        turns: [TranscriptTurn]
    ) async -> String {
        await Task.detached(priority: .userInitiated) {
            if !paragraphs.isEmpty {
                return TranscriptParagraph.numberedTranscript(from: paragraphs)
            }
            return turns.filter(\.isFinal).sorted { $0.startSec < $1.startSec }
                .map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        }.value
    }

    private func touchDocument(_ id: MeetingID) {
        DocumentCachePolicy.touch(id, in: &documentAccessOrder)
    }

    private func evictStaleDocuments(pinning extraPinned: Set<MeetingID> = []) {
        var pinned = extraPinned
        if let selectedID { pinned.insert(selectedID) }
        if let activeID { pinned.insert(activeID) }
        pinned.formUnion(finalizingMeetingIDs)
        pinned.formUnion(deletingMeetingIDs)
        for (id, doc) in documents where doc.hasUnsavedNotes || doc.enhancing || doc.reanalyzing
            || doc.audioSampleDraft != nil || doc.titleDraft != nil {
            pinned.insert(id)
        }
        let evictable = DocumentCachePolicy.evictableIDs(
            accessOrder: documentAccessOrder,
            cachedIDs: Set(documents.keys),
            pinnedIDs: pinned
        )
        guard !evictable.isEmpty else { return }
        let evictedSet = Set(evictable)
        for id in evictable {
            documents.removeValue(forKey: id)?.cancelCoalescing()
        }
        documentAccessOrder.removeAll { evictedSet.contains($0) }
    }

    private func loadMeetingDocument(for id: MeetingID) async {
        if let document = documents[id] {
            touchDocument(id)
            await refreshAudioArchive(for: document)
            if let store { await refreshPreviousBrief(for: document, store: store) }
            return
        }
        guard let store,
              let manifest = meetings.first(where: { $0.meetingID == id }) else {
            returnToMeetings()
            return
        }
        do {
            let details = try await store.details(for: id, privacyMode: manifest.privacyMode)
            guard selectedID == id, !Task.isCancelled, self.store === store, !deletingMeetingIDs.contains(id),
                  meetings.contains(where: { $0.meetingID == id }) else { return }
            guard let details else {
                returnToMeetings()
                return
            }
            let paragraphs = await Self.coalesceParagraphsOffMain(details.turns)
            guard selectedID == id, !Task.isCancelled, self.store === store, !deletingMeetingIDs.contains(id),
                  meetings.contains(where: { $0.meetingID == id }) else { return }
            let document = documents[id] ?? MeetingDocument(manifest: details.manifest, notes: details.notes,
                turns: details.turns, paragraphs: paragraphs, screenshotURLs: details.screenshotURLs)
            documents[id] = document
            touchDocument(id)
            evictStaleDocuments(pinning: [id])
            await refreshAudioArchive(for: document)
            await refreshPreviousBrief(for: document, store: store)
        } catch {
            guard selectedID == id, !Task.isCancelled, self.store === store, !deletingMeetingIDs.contains(id) else { return }
            returnToMeetings()
            self.error = "The meeting could not be opened."
        }
    }

    private func refreshPreviousBrief(for document: MeetingDocument, store: MeetingStore) async {
        let manifest = document.manifest
        let brief = try? await store.previousBrief(for: manifest, among: meetings)
        guard self.store === store, documents[manifest.meetingID] === document,
              document.manifest.title == manifest.title else { return }
        document.previousBrief = brief.flatMap { brief in
            meetings.contains(where: { $0.meetingID == brief.meetingID }) ? brief : nil
        }
    }

    func openPreviousMeeting(_ id: MeetingID) {
        guard meetings.contains(where: { $0.meetingID == id }), !deletingMeetingIDs.contains(id) else { return }
        if !visibleMeetings.contains(where: { $0.meetingID == id }) { meetingSearchQuery = "" }
        selectedID = id
    }

    func meetings(for person: SpeakerProfile?, isSelf: Bool) -> [MeetingManifest] {
        let samples = person.flatMap { voiceSamples[$0.id] } ?? []
        return PeopleMeetings.meetingsForPerson(profile: person, isSelf: isSelf, samples: samples, meetings: meetings)
    }

    func queuePeopleNavigation(_ intent: PeopleNavigationIntent, from source: PeopleLibrarySource) {
        if case .audio(let id) = source {
            guard selectedID == id, currentDocument?.audioSampleDraft != nil else { return }
        }
        cancelPeopleNavigation()
        peopleDraft.pendingNavigation = (source, intent)
    }

    func navigateAfterPeopleDismissal(from source: PeopleLibrarySource, showWorkspace: (() -> Void)? = nil) {
        guard let pending = peopleDraft.pendingNavigation, pending.source == source else { return }
        peopleDraft.pendingNavigation = nil
        if case .audio(let id) = source {
            guard selectedID == id, currentDocument?.audioSampleDraft != nil else { return }
        }
        showWorkspace?()
        if pendingAfterAudioDismiss != nil {
            pendingAfterAudioDismiss?.intent = pending.intent
            return
        }
        if let document = currentDocument, document.audioSampleDraft != nil {
            // The People sheet has closed, but AppKit is still presenting its parent audio sheet.
            pendingAfterAudioDismiss = (document.manifest.meetingID, pending.intent)
            closeAudioSamples(in: document)
            return
        }
        startPeopleNavigation(pending.intent)
    }

    func navigateAfterAudioDismissal(from id: MeetingID) {
        guard let pending = pendingAfterAudioDismiss, pending.meetingID == id else { return }
        pendingAfterAudioDismiss = nil
        if let intent = pending.intent { startPeopleNavigation(intent) }
    }

    private func cancelPeopleNavigation() {
        peopleNavigationTask?.cancel()
        peopleNavigationTask = nil
        peopleDraft.pendingNavigation = nil
        pendingAfterAudioDismiss?.intent = nil
    }

    private func startPeopleNavigation(_ intent: PeopleNavigationIntent) {
        cancelPeopleNavigation()
        let manifest = intent.manifest
        let id = manifest.meetingID
        guard storageReady, meetings.first(where: { $0.meetingID == id })?.privacyMode == manifest.privacyMode,
              !deletingMeetingIDs.contains(id) else { return }

        // Changing the selection cancels older work; register this task once the selection is set.
        openPreviousMeeting(id)
        peopleNavigationTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.peopleNavigationTask = nil } }
            switch intent {
            case .openMeeting:
                await self.loadSelectedMeeting(id)
            case .addSamples(let manifest, let profileID, let isSelf):
                await self.openMeetingForSamples(manifest, profileID: profileID, isSelf: isSelf)
            }
        }
    }

    private func openMeetingForSamples(_ manifest: MeetingManifest, profileID: String?, isSelf: Bool) async {
        let id = manifest.meetingID
        guard !deletingMeetingIDs.contains(id) else { return }
        await loadSelectedMeeting(id)
        guard !Task.isCancelled, selectedID == id, let document = documents[id],
              document.manifest.privacyMode == manifest.privacyMode,
              canUseMeetingAudio(in: document) else { return }

        let person: SpeakerProfile?
        let target: VoiceSampleTarget
        if isSelf {
            person = people.first(where: \.isSelf)
            target = .me
        } else {
            guard let profileID, let profile = people.first(where: { $0.id == profileID && !$0.isSelf }) else { return }
            person = profile
            target = .person(profileID)
        }
        let names = PeopleMeetings.participantNameKeys(profile: person, isSelf: isSelf)
        let paragraphs = document.paragraphs.filter { names.contains(VoiceprintStore.nameKey($0.speaker)) }
        let clips = document.sampleClips(from: paragraphs)
        if !clips.isEmpty { openParticipantAudioSamples(clips, target: target, in: document) }
        if document.audioSampleDraft == nil {
            document.speakerStatusMessage = nil
            openAudioSamples(in: document, initialTarget: target)
        }
    }

    func carryForward(_ item: String, in document: MeetingDocument) {
        let line = "- [ ] " + item
        let notes = document.notes
        guard !notes.split(whereSeparator: \.isNewline).contains(where: { $0 == line }) else { return }
        let separator = notes.isEmpty || notes.hasSuffix("\n\n") ? "" : notes.hasSuffix("\n") ? "\n" : "\n\n"
        editNotes(notes + separator + line + "\n", in: document)
    }

    func selectRecordingMeeting() {
        guard let activeID else { return }
        if !visibleMeetings.contains(where: { $0.meetingID == activeID }) { meetingSearchQuery = "" }
        selectedID = activeID
    }

    func openActiveRecordingInWorkspace() {
        selectRecordingMeeting()
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        openWorkspaceAction?()
        if let window = workspaceWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            guard let window = self?.workspaceWindow else { return }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    var meetingSearchRequest: MeetingSearchRequest? {
        let query = meetingSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        var revisions: [MeetingID: Int] = [:]
        for meeting in meetings where meeting.endedAt != nil && documents[meeting.meetingID] == nil {
            revisions[meeting.meetingID] = meeting.revision
        }
        return MeetingSearchRequest(query: query, revisions: revisions)
    }

    var searchingMeetingContent: Bool {
        guard let request = meetingSearchRequest else { return false }
        return !request.revisions.isEmpty && searchedMeetings?.request != request
    }

    var visibleMeetings: [MeetingManifest] {
        guard let request = meetingSearchRequest else { return meetings }
        let archivedMatches = searchedMeetings?.request == request ? searchedMeetings?.ids : nil
        return meetings.filter { meeting in
            if meeting.title.localizedStandardContains(request.query) { return true }
            guard let document = documents[meeting.meetingID] else {
                return archivedMatches?.contains(meeting.meetingID) == true
            }
            return document.notes.localizedStandardContains(request.query) || document.paragraphs.contains {
                $0.speaker.localizedStandardContains(request.query) || $0.text.localizedStandardContains(request.query)
            }
        }
    }

    var showsHistoryFilter: Bool { HistoryFilter.isVisible(for: meetings) }
    var historyMeetings: [MeetingManifest] { historyFilter.apply(to: visibleMeetings) }

    func searchMeetingContent(_ request: MeetingSearchRequest?) async {
        guard let request, let store else { return }
        var matches: Set<MeetingID> = []
        for meeting in meetings where request.revisions[meeting.meetingID] == meeting.revision {
            guard !Task.isCancelled else { return }
            if await store.meetingContentMatches(request.query, in: meeting) {
                matches.insert(meeting.meetingID)
            }
        }
        guard !Task.isCancelled, self.store === store else { return }
        searchedMeetings = (request, matches)
    }

    func directory(for manifest: MeetingManifest) -> URL? {
        guard let paths else { return nil }
        let url = paths.meetingDirectory(id: manifest.meetingID, privacyMode: manifest.privacyMode)
        return try? paths.validatedDirectory(url)
    }

    func canDeleteMeeting(_ manifest: MeetingManifest) -> Bool {
        activeID != manifest.meetingID && !changingRecording && !isFinalizing(manifest.meetingID)
            && !deletingMeetingIDs.contains(manifest.meetingID)
    }

    func deleteMeeting(_ manifest: MeetingManifest) async {
        guard canDeleteMeeting(manifest), let store else { return }
        let id = manifest.meetingID
        let voiceprints = voiceprints
        closeAudioSamples(in: currentDocument)
        deletingMeetingIDs.insert(id)
        defer { deletingMeetingIDs.remove(id) }
        do {
            try await store.deleteMeeting(id: id, privacyMode: manifest.privacyMode)
        } catch {
            self.error = "The meeting could not be deleted."
            return
        }
        if self.store === store {
            if let document = documents[id] {
                document.cancelCoalescing()
                cancelEnhancement(in: document)
            }
            noteWrites.removeValue(forKey: id)?.cancel()
            titleWrites.removeValue(forKey: id)?.cancel()
            documents.removeValue(forKey: id)
            documentAccessOrder.removeAll { $0 == id }
            meetings.removeAll { $0.meetingID == id }
            for document in documents.values where document.previousBrief?.meetingID == id {
                document.previousBrief = nil
            }
            if selectedID == id { returnToMeetings() }
            await refreshMeetings()
        }
        do { try await voiceprints?.removeArchiveRecord(for: id) }
        catch { self.error = "The meeting was deleted. Its audio retention record could not be removed." }
    }

    func start() async {
        await startMeeting(from: nil)
    }

    func toggleRecording() async {
        guard canToggleRecording else { return }
        if isRecording { await stop() }
        else { await start() }
    }

    func toggleRecordingPause() async {
        guard canToggleRecordingPause else { return }
        if isPaused { await resumeRecording() }
        else { await pauseRecording() }
    }

    func startMeeting(from calendarEvent: CalendarEvent?) async {
        await beginRecording(privacy: privacyMode, calendarEvent: calendarEvent)
    }

    func continueMeeting(_ document: MeetingDocument) async {
        let id = document.manifest.meetingID
        guard canStartRecording, !isFinalizing(id), document.manifest.endedAt != nil,
              !document.reanalyzing, !document.editingSpeaker, !document.savingVoiceSample,
              !deletingMeetingIDs.contains(id), documents[id] === document else { return }
        await beginRecording(privacy: document.manifest.privacyMode, continuing: document)
    }

    private func beginRecording(privacy: Bool, continuing existing: MeetingDocument? = nil,
                                calendarEvent: CalendarEvent? = nil) async {
        guard canStartRecording, let paths, let store, let engine else { return }
        if recordingVoiceSample {
            error = "Finish recording the voice sample before starting a meeting."
            return
        }
        closeAudioSamples(in: currentDocument)
        changingRecording = true
        defer { changingRecording = false }
        error = nil
        let local = privacy || settings.speechEngine == .parakeet
        let key: String?
        do {
            key = local ? nil : try settings.assemblyAIKey()
        } catch {
            self.error = Self.unreadableAssemblyAIKey
            return
        }
        if !local, key?.isEmpty != false {
            self.error = Self.missingAssemblyAIKey
            return
        }

        do {
            let manifest: MeetingManifest
            if let existing {
                existing.recordingGeneration += 1
                let id = existing.manifest.meetingID
                let pendingTitle = titleWrites.removeValue(forKey: id)
                pendingTitle?.cancel()
                await pendingTitle?.value
                await persistTitle(existing, submitting: true, store: store)
                try await flushNotes(in: existing)
                manifest = try await store.reopenMeeting(id: id, privacyMode: existing.manifest.privacyMode)
            } else {
                let now = Date()
                let event = calendarEvent ?? prompt?.event
                    ?? calendar.events.first { !$0.isAllDay && $0.startsAt <= now && $0.endsAt > now }
                let title = event?.title ?? "Meeting · \(now.formatted(date: .abbreviated, time: .shortened))"
                let engineID = local ? "fluidaudio-parakeet-ultra" : "assemblyai-stt-3-7"
                let currentCall = activeCall ?? detector?.probeActiveCall()
                let initialCaptureMode = CaptureMode.defaultForRecording(
                    sharedMicrophoneRoom: settings.sharedMicrophoneRoom,
                    hasActiveCall: currentCall != nil
                )
                manifest = try await store.startMeeting(title: title, captureMode: initialCaptureMode,
                    sttEngine: engineID, privacyMode: privacy, participants: event?.attendeeNames ?? [],
                    titleSource: event == nil ? .placeholder : .calendar, calendarEventID: event?.id)
            }

            let id = manifest.meetingID
            let capture: (initialOffsets: [AudioTrack: Int], startedAt: ContinuousClock.Instant)
            let previous: MeetingDetails?
            do {
                previous = if existing != nil { try await store.details(for: id, privacyMode: manifest.privacyMode) }
                           else { nil }
                let minimumStartSec = previous?.turns.map(\.endSec).max() ?? 0
                capture = try await engine.start(id: id, mode: manifest.captureMode,
                    appending: existing != nil, minimumStartSec: minimumStartSec)
            } catch {
                if let stopped = try? await store.finalizeMeeting(id, status: .failed), let existing {
                    updateManifest(stopped, in: existing)
                }
                await refreshMeetings()
                throw error
            }

            let document = existing ?? MeetingDocument(manifest: manifest)
            if existing == nil { document.recordingGeneration += 1 }
            documents[id] = document
            activeID = id
            touchDocument(id)
            evictStaleDocuments(pinning: [id])
            startCallEndMonitoring(for: id)
            if let previous {
                updateTranscript(previous, in: document)
                document.screenshotURLs = previous.screenshotURLs
            } else {
                updateManifest(manifest, in: document)
            }
            selectedID = id
            showTranscriptInspector()
            document.followLiveTranscript = true
            prompt = nil
            captureState = await engine.machine.state
            let initialOffsets = capture.initialOffsets
            let priorAudioSec = Double(initialOffsets[.mic, default: 0]) / Double(WavChunkWriter.sampleRate * 2)
            continuationStartSec = existing == nil ? nil : priorAudioSec
            let cachedModelsOnly = manifest.privacyMode
            recordingSpeakerResolver = speakerResolverForMeeting(document)
            accumulatedElapsedSec = priorAudioSec
            activeSegmentStart = capture.startedAt
            recordingElapsedSec = elapsedRecordingTime()
            liveSpeakerSequence = document.liveTranscriptSequence
            manualShareOverride = false
            startRecordingLevels(for: id, engine: engine)
            await startScreenshots(for: document, store: store)
            let dictionary = self.dictionary
            let keyterms = (key != nil && settings.cloudKeytermsPrompting)
                ? speechKeyterms(attendees: document.attendeeNames) : []
            let languageCodes = settings.resolvedSpeechLanguageCodes
            let transcriber = Task<ArchiveTranscriber, any Error> {
                let provider: any STTProvider
                if let key {
                    provider = AssemblyAIProvider(apiKey: key, maxPollAttempts: 90,
                                                  keytermsPrompt: keyterms,
                                                  languageCodes: languageCodes,
                                                  enableCloudDiarization: false)
                } else {
                    provider = try await FluidAudioParakeetProvider(diarizeChunks: false,
                                                                   cachedModelsOnly: cachedModelsOnly,
                                                                   skipVAD: true)
                }
                return ArchiveTranscriber(paths: paths, meeting: manifest,
                    dispatcher: STTDispatcher(provider: provider), store: store, initialOffsets: initialOffsets,
                    dictionary: dictionary)
            }
            self.transcriber = transcriber
            pipeline = Task { [weak self] in
                await self?.transcribeWhileRecording(document, engine: engine, transcriber: transcriber, store: store)
            }
            startLiveSpeakers(for: document, paths: paths)
            await refreshMeetings()
            await refreshPreviousBrief(for: document, store: store)
        } catch AudioCaptureError.microphoneDenied {
            stopCallEndMonitoring()
            self.error = "Allow microphone access in System Settings to record."
        } catch {
            stopCallEndMonitoring()
            self.error = existing == nil ? "Recording could not start. Check the microphone and storage folder."
                : "Recording could not continue. Check the microphone and audio archive."
        }
    }

    private func startCallEndMonitoring(for id: MeetingID) {
        stopCallEndMonitoring()
        callEndTask = Task { [weak self] in
            if let detector = self?.detector {
                let probed = await detector.probeActiveCallAsync()
                if !Task.isCancelled, let self, self.recordingMeetingID == id {
                    self.handleActiveCallChanged(probed)
                    _ = self.callEndMonitor.update(activeCall: probed, at: Date())
                }
            } else if let self, self.recordingMeetingID == id {
                self.handleActiveCallChanged(nil)
                _ = self.callEndMonitor.update(activeCall: nil, at: Date())
            }
            while !Task.isCancelled {
                let fastPoll = self.map { $0.callEndCountdown != nil || $0.callEndMonitor.isAwaitingEnd } ?? false
                let interval: Duration = fastPoll ? .seconds(1) : .seconds(3)
                let tolerance: Duration = fastPoll ? .milliseconds(100) : .milliseconds(500)
                do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
                guard !Task.isCancelled else { return }
                guard let detector = self?.detector else {
                    guard let self else { return }
                    if self.recordingMeetingID != id { self.stopCallEndMonitoring(); return }
                    continue
                }
                if let self {
                    guard self.recordingMeetingID == id else {
                        self.stopCallEndMonitoring()
                        return
                    }
                    guard !self.isPaused, self.settings.autoStopOnCallEnd else {
                        self.clearCallEndCountdown()
                        continue
                    }
                } else {
                    return
                }
                let call = await detector.probeActiveCallAsync()
                guard !Task.isCancelled, let self, self.recordingMeetingID == id else { return }
                guard !self.isPaused, self.settings.autoStopOnCallEnd else {
                    self.clearCallEndCountdown()
                    continue
                }
                self.handleActiveCallChanged(call)
                switch self.callEndMonitor.update(activeCall: call, at: Date()) {
                case .none:
                    self.callEndCountdown = nil
                case let .countdown(appName, secondsRemaining):
                    self.callEndCountdown = (appName, secondsRemaining)
                case .shouldStop:
                    guard !self.changingRecording else {
                        self.clearCallEndCountdown()
                        continue
                    }
                    self.callEndCountdown = nil
                    // Clear the handle before Stop so finalization runs in an uncancelled task.
                    self.callEndTask = nil
                    await self.stop()
                    return
                }
            }
        }
    }

    private func clearCallEndCountdown() {
        callEndMonitor.suspendObservation()
        callEndCountdown = nil
    }

    private func stopCallEndMonitoring() {
        callEndTask?.cancel()
        callEndTask = nil
        callEndCountdown = nil
        callEndMonitor.reset()
    }

    func keepRecordingAfterCallEnd() {
        callEndMonitor.suppressForCurrentRecording()
        callEndCountdown = nil
    }

    func stopNowAfterCallEnd() {
        guard let id = recordingMeetingID, callEndCountdown != nil, !changingRecording else { return }
        callEndCountdown = nil
        Task { [weak self] in
            guard let self, self.recordingMeetingID == id else { return }
            await self.stop()
        }
    }

    private func elapsedRecordingTime(at instant: ContinuousClock.Instant = .now) -> Double {
        guard let activeSegmentStart else { return accumulatedElapsedSec }
        let elapsed = activeSegmentStart.duration(to: instant).components
        return accumulatedElapsedSec + Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    private func startRecordingLevels(for id: MeetingID, engine: AudioCaptureEngine) {
        resetRecordingWaveform()
        recordingLevels = Task { [weak self] in
            while !Task.isCancelled {
                let levels = await engine.takeRecordingLevels(for: id)
                let state = await engine.machine.state
                guard !Task.isCancelled, let self, self.recordingMeetingID == id else { return }
                guard let levels else {
                    self.stopCallEndMonitoring()
                    self.resetRecordingWaveform()
                    return
                }
                if self.captureState != state { self.captureState = state }
                let showingWaveform = (self.workspaceWindow?.isVisible == true) || self.meetingOverlay.isVisible
                if !self.isPaused {
                    if showingWaveform {
                        let nextBars = self.recordingWaveMeter.push(meterLevel: max(levels.mic, levels.system))
                        let nextLevel = self.recordingWaveMeter.currentLevel
                        if Self.waveformChanged(self.recordingWaveformLevels, nextBars) {
                            self.recordingWaveformLevels = nextBars
                        }
                        if abs(self.recordingWaveLevel - nextLevel) >= 0.005 || (nextLevel == 0 && self.recordingWaveLevel != 0) {
                            self.recordingWaveLevel = nextLevel
                        }
                    }
                    let elapsed = self.elapsedRecordingTime().rounded(.down)
                    if self.recordingElapsedSec != elapsed { self.recordingElapsedSec = elapsed }
                }
                let sleepDuration: Duration = showingWaveform ? .milliseconds(200) : .seconds(1)
                let sleepTolerance: Duration = showingWaveform ? .milliseconds(30) : .milliseconds(100)
                do { try await Task.sleep(for: sleepDuration, tolerance: sleepTolerance) } catch { return }
            }
        }
    }

    private static func waveformChanged(_ old: [Double], _ new: [Double]) -> Bool {
        guard old.count == new.count else { return true }
        for (a, b) in zip(old, new) {
            if abs(a - b) >= 0.005 || (b == 0 && a != 0) { return true }
        }
        return false
    }

    private func resetRecordingWaveform() {
        recordingWaveMeter.reset()
        recordingWaveformLevels = recordingWaveMeter.bars
        recordingWaveLevel = 0
    }

    func pauseRecording() async {
        guard !changingRecording, !isPaused, let id = recordingMeetingID, let engine else { return }
        changingRecording = true
        defer { changingRecording = false }
        guard let pausedAt = await engine.setPaused(true, for: id) else { return }
        accumulatedElapsedSec = elapsedRecordingTime(at: pausedAt)
        activeSegmentStart = nil
        recordingElapsedSec = accumulatedElapsedSec
        isPaused = true
        clearCallEndCountdown()
        resetRecordingWaveform()
        liveSpeakers?.cancel()
        let monitor = screenshotMonitor
        screenshotMonitor = nil
        screenShareDetected = false
        await monitor?.stop()
    }

    func resumeRecording() async {
        guard !changingRecording, isPaused, let id = recordingMeetingID, let document = documents[id],
              let engine, let store, let paths else { return }
        changingRecording = true
        defer { changingRecording = false }
        guard let resumedAt = await engine.setPaused(false, for: id) else { return }
        activeSegmentStart = resumedAt
        isPaused = false
        await startScreenshots(for: document, store: store)
        startLiveSpeakers(for: document, paths: paths)
    }

    private func startScreenshots(for document: MeetingDocument, store: MeetingStore) async {
        let id = document.manifest.meetingID
        screenShareDetected = false
        screenshotAccess = CGPreflightScreenCaptureAccess()
        screenshotError = nil
        let monitor = ScreenShareMonitor(meetingID: id, store: store, interval: settings.screenshotInterval,
                                         threshold: settings.screenshotThreshold)
        screenshotMonitor = monitor
        await monitor.setManualShareOverride(manualShareOverride)
        await monitor.start { [weak self, weak document] in
            guard let self, let document else { return }
            await self.refreshScreenshots(for: document, store: store)
        } onError: { [weak self] error in
            await self?.reportScreenshotError(error, meetingID: id)
        } onShareChanged: { [weak self] detected in
            await self?.updateScreenShareDetection(detected, meetingID: id)
        }
    }

    private func updateScreenShareDetection(_ detected: Bool, meetingID: MeetingID) {
        guard recordingMeetingID == meetingID, !isPaused else { return }
        screenShareDetected = detected
    }

    private func refreshScreenshots(for document: MeetingDocument, store: MeetingStore) async {
        let manifest = document.manifest
        guard let details = try? await store.details(for: manifest.meetingID, privacyMode: manifest.privacyMode)
        else { return }
        document.screenshotURLs = details.screenshotURLs
        if recordingMeetingID == manifest.meetingID {
            screenshotAccess = true
            screenshotError = nil
        }
    }

    private func reportScreenshotError(_ error: any Error, meetingID: MeetingID) {
        guard recordingMeetingID == meetingID, !isPaused else { return }
        screenshotAccess = CGPreflightScreenCaptureAccess()
        if screenshotAccess {
            // A share window can disappear between detection and capture.
            if (error as? ScreenCaptureKitFrameCapturer.CaptureError) != .unavailable {
                screenshotError = "Listen could not save the screenshot."
            }
        } else {
            screenshotError = nil
        }
    }

    func stop() async {
        guard !changingRecording, let id = activeID, let document = documents[id],
              let engine, let store, let paths else { return }
        changingRecording = true
        captureState = .finalizing
        stopCallEndMonitoring()

        let stoppedPipeline = pipeline
        pipeline = nil
        let stoppedLiveSpeakers = liveSpeakers
        liveSpeakers = nil
        let stoppedTranscriber = transcriber
        transcriber = nil
        let stoppedResolver = recordingSpeakerResolver
        recordingSpeakerResolver = nil
        let stoppedContinuationStartSec = continuationStartSec
        continuationStartSec = nil
        let monitor = screenshotMonitor
        screenshotMonitor = nil
        recordingLevels?.cancel()
        recordingLevels = nil
        resetRecordingWaveform()
        accumulatedElapsedSec = 0
        activeSegmentStart = nil
        isPaused = false
        manualShareOverride = false
        screenShareDetected = false
        screenshotError = nil
        audioPlayer.stop()

        stoppedPipeline?.cancel()
        stoppedLiveSpeakers?.cancel()
        let stoppedAt = Date()
        let captureMode = document.manifest.captureMode
        let zoom = self.zoom
        // Start the lookup at Stop and carry its task into the meeting's finalizer.
        let zoomHints = Task<[String], Never> { captureMode == .offlineRoom ? [] : await zoom.hints() }
        async let stoppedScreenshots: Void = monitor?.stop() ?? ()
        async let flushedNotes: Void = flushNotes(in: document)
        let initialStatus: MeetingStatus
        do { initialStatus = try await engine.stop() }
        catch {
            initialStatus = .failed
            self.error = "Audio capture stopped unexpectedly. Listen saved the available audio."
        }
        do { try await flushedNotes }
        catch { self.error = "The notes could not be saved before finalizing the meeting." }
        await stoppedScreenshots
        if let sweeper {
            do {
                try await sweeper.registerExistingArchive(meetingID: id, retention: settings.retention, createdAt: stoppedAt,
                                                         replace: stoppedContinuationStartSec != nil)
            } catch {
                self.error = "Listen could not register the raw audio archive."
            }
        }
        let stoppedNotes = document.notes
        let privacyMode = document.manifest.privacyMode
        let speakerThreshold = settings.voiceprintMatchThreshold
        finalizingMeetingIDs.insert(id)
        activeID = nil
        captureState = .idle
        recordingElapsedSec = 0
        changingRecording = false
        scheduleTriggers()

        finalizingTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            var didFinalize = false
            defer {
                finalizingTasks.removeValue(forKey: id)
                finalizingMeetingIDs.remove(id)
                if didFinalize, settings.autoEnhanceNotes, !document.transcript.isEmpty, canEnhance(document) {
                    Task { [weak self] in
                        guard let self, documents[id] === document, document.manifest.endedAt != nil,
                              activeID != id, !isFinalizing(id), !deletingMeetingIDs.contains(id) else { return }
                        await enhance(document)
                    }
                }
            }
            await stoppedPipeline?.value
            await stoppedLiveSpeakers?.value
            await stoppedResolver?.endLiveSession(for: id)
            var status = initialStatus
            do {
                if let stoppedTranscriber {
                    let worker = try await stoppedTranscriber.value
                    _ = try await worker.transcribeAvailable(final: true)
                }
            } catch {
                status = .failed
                self.error = privacyMode
                    ? "On-device transcription could not finish. Listen kept the private audio and notes."
                    : "Transcription could not finish. The available audio and notes were kept."
            }
            let hints = await zoomHints.value
            await resolveSpeakers(in: document, zoomHints: hints, paths: paths, threshold: speakerThreshold,
                                  resolver: stoppedResolver, startingAt: stoppedContinuationStartSec)
            let pendingTitle = titleWrites.removeValue(forKey: id)
            pendingTitle?.cancel()
            await pendingTitle?.value
            await persistTitle(document, submitting: true, store: store)
            do {
                updateManifest(try await store.finalizeMeeting(id, notes: stoppedNotes, status: status), in: document)
                document.hasUnsavedNotes = false
                didFinalize = true
                await refreshTranscript(document, store: store)
                await refreshAudioArchive(for: document)
                if stoppedContinuationStartSec == nil { await applyAutomaticTitle(to: document, store: store) }
            } catch {
                self.error = "The meeting could not be finalized."
            }
            await refreshMeetings()
        }
    }

    func dismissPrompt() async {
        guard !isRecording, !changingRecording else { return }
        await engine?.dismissPrompt()
        prompt = nil
        captureState = .idle
        scheduleTriggers()
    }

    func canEditTitle(for document: MeetingDocument) -> Bool {
        let id = document.manifest.meetingID
        return !isFinalizing(id) && !(captureState == .finalizing && activeID == id)
    }

    func editTitle(_ title: String, in document: MeetingDocument) {
        guard canEditTitle(for: document) else { return }
        if document.titleDraft == nil, title == document.manifest.title { return }
        document.titleDraft = title
        scheduleTitleSave(document, submitting: false)
    }

    func submitTitle(for id: MeetingID) {
        guard let document = documents[id], canEditTitle(for: document), document.titleDraft != nil else { return }
        scheduleTitleSave(document, submitting: true)
    }

    private func scheduleTitleSave(_ document: MeetingDocument, submitting: Bool) {
        guard let store else { return }
        let id = document.manifest.meetingID
        let previous = titleWrites[id]
        previous?.cancel()
        titleWrites[id] = Task { [weak self] in
            await previous?.value
            if !submitting {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.persistTitle(document, submitting: submitting, store: store)
            if !Task.isCancelled { self.titleWrites.removeValue(forKey: id) }
        }
    }

    private func persistTitle(_ document: MeetingDocument, submitting: Bool, store: MeetingStore) async {
        let manifest = document.manifest
        guard let title = document.titleDraft, documents[manifest.meetingID] === document, self.store === store else { return }
        do {
            let updated = try await store.renameMeeting(id: manifest.meetingID, privacyMode: manifest.privacyMode,
                                                        title: title)
            updateManifest(updated, in: document)
            if !Task.isCancelled, document.titleDraft == title, submitting || updated.title == title {
                document.titleDraft = nil
            }
        } catch MeetingStoreError.invalidTitle {
            if submitting, !Task.isCancelled, document.titleDraft == title { document.titleDraft = nil }
        } catch {
            self.error = "The meeting title could not be saved."
        }
    }

    private func applyAutomaticTitle(to document: MeetingDocument, store: MeetingStore) async {
        let manifest = document.manifest
        guard document.titleDraft == nil, manifest.titleSource == .placeholder, !aiBlocked(for: document),
              let dispatcher = try? llm(forPrivacyMode: manifest.privacyMode),
              dispatcher.supportsGeneration else { return }
        document.suggestingTitle = true
        defer { document.suggestingTitle = false }
        guard let title = await MeetingTitleGenerator.automaticTitle(for: manifest, turns: document.turns,
            notes: document.notes, dispatcher: dispatcher) else { return }
        do {
            let updated = try await store.applyAutomaticTitle(title, to: manifest.meetingID,
                                                               privacyMode: manifest.privacyMode)
            updateManifest(updated, in: document)
        } catch {
            self.error = "The automatic meeting title could not be saved."
        }
    }

    func editNotes(_ notes: String, in document: MeetingDocument) {
        guard canEditNotes(in: document), !document.enhancing, document.notes != notes else { return }
        document.previousNotesBeforeEnhance = nil
        setNotes(notes, in: document)
        scheduleNoteSave(document, debounced: true)
    }

    @discardableResult
    func appendChatAnswerToNotes(_ content: String, in document: MeetingDocument) -> Bool {
        let answer = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, canEditNotes(in: document), !document.enhancing else { return false }
        let updated = document.notes.isEmpty ? answer : document.notes + "\n\n" + answer
        editNotes(updated, in: document)
        return true
    }

    func toggleNoteTask(atLine lineIndex: Int, in document: MeetingDocument) {
        guard canEditNotes(in: document), !document.enhancing else { return }
        let updated = NotesMarkdown.togglingTask(atLine: lineIndex, in: document.notes)
        if updated != document.notes { editNotes(updated, in: document) }
    }

    func canEditNotes(in document: MeetingDocument) -> Bool {
        let id = document.manifest.meetingID
        return storageReady && !isQuitting && !isFinalizing(id) && !(captureState == .finalizing && activeID == id)
            && documents[id] === document && !deletingMeetingIDs.contains(id)
    }

    private func setNotes(_ notes: String, in document: MeetingDocument) {
        document.notes = notes
        document.notesRevision += 1
        document.hasUnsavedNotes = true
    }

    @discardableResult
    private func scheduleNoteSave(_ document: MeetingDocument, debounced: Bool) -> Task<Void, any Error> {
        let id = document.manifest.meetingID
        let previous = noteWrites[id]
        previous?.cancel()
        let write = Task { [weak self] in
            _ = await previous?.result
            if debounced {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard let self else { return }
            defer { if !Task.isCancelled { self.noteWrites.removeValue(forKey: id) } }
            do { try await self.persistNotes(document) }
            catch {
                if debounced { self.error = "The notes could not be saved." }
                throw error
            }
        }
        noteWrites[id] = write
        return write
    }

    private func flushNotes(in document: MeetingDocument) async throws {
        guard document.hasUnsavedNotes else { return }
        try await scheduleNoteSave(document, debounced: false).value
    }

    func flushDirtyNotes() async throws {
        for document in documents.values where document.hasUnsavedNotes {
            try await flushNotes(in: document)
        }
    }

    var needsQuitPreparation: Bool {
        changingRecording || isRecording || !finalizingMeetingIDs.isEmpty
            || documents.values.contains(where: \.hasUnsavedNotes)
    }

    func beginQuitting() {
        isQuitting = true
        meetingOverlay.hide()
        cancelDictationLearning()
        dictationPolishTask?.cancel()
        for document in documents.values {
            document.cancelCoalescing()
            cancelEnhancement(in: document)
        }
        audioPlayer.stop()
    }

    func prepareToQuit() async throws {
        meetingOverlay.hide()
        // A capture transition may already be in progress when Quit is requested.
        while changingRecording { try await Task.sleep(for: .milliseconds(25)) }
        if isRecording { await stop() }
        for task in Array(finalizingTasks.values) { await task.value }
    }

    func cancelQuitting(message: String) {
        isQuitting = false
        error = message
        scheduleTriggers()
        syncMeetingOverlay()
    }

    func refreshLocalModels() async {
        guard !loadingLocalModels else { return }
        let configuredEndpoint = settings.localLLMEndpoint
        availableLocalModels = []
        localModelsStatus = nil
        guard let endpoint = URL(string: configuredEndpoint), LoopbackEndpointValidator.isLoopback(endpoint) else {
            localModelsStatus = "Endpoint must use 127.0.0.1 or [::1]."
            return
        }

        loadingLocalModels = true
        defer { loadingLocalModels = false }
        do {
            let models = try await LocalLoopbackLLMProvider.listInstalledModels(endpoint: endpoint)
            guard settings.localLLMEndpoint == configuredEndpoint else { return }
            availableLocalModels = models
            switch models.count {
            case 0: localModelsStatus = "No local models found."
            case 1: localModelsStatus = "1 local model found."
            default: localModelsStatus = "\(models.count) local models found."
            }
        } catch {
            guard settings.localLLMEndpoint == configuredEndpoint else { return }
            localModelsStatus = error is URLError
                ? "Could not reach the local LLM endpoint."
                : "Could not list models at the local LLM endpoint."
        }
    }

    private func aiRoute(forPrivacyMode privacyMode: Bool) -> PrivacyAIRoute {
        resolveAIRoute(primaryIsLocalOnly: settings.notesEngine == .local,
                       primaryIsLocalLLM: settings.notesEngine == .localLLM,
                       privacyMode: privacyMode, privacyModeUsesLocalLLM: settings.privacyModeUsesLocalLLM)
    }

    func usesLocalLLM(forPrivacyMode privacyMode: Bool) -> Bool {
        aiRoute(forPrivacyMode: privacyMode) == .localLoopback
    }

    func aiBlocked(for document: MeetingDocument) -> Bool {
        aiBlocked(forPrivacyMode: document.manifest.privacyMode)
    }

    private func aiBlocked(forPrivacyMode privacyMode: Bool) -> Bool {
        aiRoute(forPrivacyMode: privacyMode) == .blockedCloud
    }

    func aiDisabledLocalOnly(for document: MeetingDocument) -> Bool {
        aiRoute(forPrivacyMode: document.manifest.privacyMode) == .localNotesOnly
    }

    var notesEngineConfigured: Bool {
        switch settings.notesEngine {
        case .local:
            return false
        case .codex:
            let path = (settings.codexPath as NSString).expandingTildeInPath
            if path.isEmpty { return CodexCLIProvider.discoverExecutable() != nil }
            return FileManager.default.isExecutableFile(atPath: path)
        case .compatible:
            let hasEnvironmentKey = ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.isEmpty == false
            return (settings.hasOpenAIKey || hasEnvironmentKey)
                && !settings.compatibleModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && URL(string: settings.compatibleEndpoint)?.scheme?.lowercased() == "https"
        case .localLLM:
            guard let endpoint = URL(string: settings.localLLMEndpoint),
                  (try? LoopbackEndpointValidator.validated(endpoint)) != nil else { return false }
            return !settings.localLLMModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func canEnhance(_ document: MeetingDocument) -> Bool {
        canEditNotes(in: document) && !document.enhancing
            && !aiBlocked(for: document) && !aiDisabledLocalOnly(for: document)
            && (!document.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !document.turns.isEmpty)
    }

    func enhance(_ document: MeetingDocument) async {
        guard canEnhance(document) else { return }
        let original = document.notes
        let notesRevision = document.notesRevision
        let liveTranscriptSequence = document.liveTranscriptSequence
        let recordingGeneration = document.recordingGeneration
        let privacyMode = document.manifest.privacyMode
        let localEndpoint = usesLocalLLM(forPrivacyMode: privacyMode) ? settings.localLLMEndpoint : nil
        let template = settings.defaultEnhanceTemplate
        let maxTranscriptRestarts = 2
        let runID = UUID()
        document.activeEnhancementRunID = runID
        defer {
            if document.activeEnhancementRunID == runID {
                document.enhancementTask = nil
                document.activeEnhancementRunID = nil
                document.canRestartEnhancement = false
                document.restartEnhancementForTranscriptUpdate = false
            }
        }

        for attempt in 0...maxTranscriptRestarts {
            let currentParagraphs = await document.latestParagraphs()
            let contentGenerationAtStart = document.coalescingGeneration
            let currentTurns = document.turns
            let transcript = await Self.formatTranscriptOffMain(paragraphs: currentParagraphs, turns: currentTurns)
            guard canEditNotes(in: document), document.recordingGeneration == recordingGeneration,
                  document.liveTranscriptSequence == liveTranscriptSequence else { return }
            if document.coalescingGeneration != contentGenerationAtStart {
                if attempt < maxTranscriptRestarts {
                    continue
                }
                error = "Transcript speakers changed during enhancement. Run it again to use the latest names."
                return
            }
            let title = document.manifest.title
            document.restartEnhancementForTranscriptUpdate = false
            document.canRestartEnhancement = attempt < maxTranscriptRestarts
            let generation = Task {
                try await llm(forPrivacyMode: privacyMode, enhanceTemplate: template).enhanceNotes(
                    rawNotes: original, transcript: transcript, title: title,
                    privacyMode: privacyMode
                )
            }
            document.enhancementTask = generation
            let result = await withTaskCancellationHandler {
                await generation.result
            } onCancel: {
                generation.cancel()
            }
            if document.activeEnhancementRunID == runID {
                document.canRestartEnhancement = false
            }

            if generation.isCancelled {
                if document.activeEnhancementRunID == runID,
                   document.restartEnhancementForTranscriptUpdate,
                   !Task.isCancelled,
                   attempt < maxTranscriptRestarts,
                   canEditNotes(in: document),
                   document.recordingGeneration == recordingGeneration,
                   document.liveTranscriptSequence == liveTranscriptSequence {
                    guard document.notesRevision == notesRevision, document.notes == original else {
                        error = "Notes changed during enhancement. Run it again to include your edits."
                        return
                    }
                    continue
                }
                return
            }

            do {
                let updated = try result.get()
                guard canEditNotes(in: document), document.recordingGeneration == recordingGeneration,
                      document.liveTranscriptSequence == liveTranscriptSequence else { return }
                guard document.notesRevision == notesRevision, document.notes == original else {
                    error = "Notes changed during enhancement. Run it again to include your edits."
                    return
                }
                let latestParagraphs = await document.latestParagraphs()
                let contentGenerationAtCheck = document.coalescingGeneration
                let latestTurns = document.turns
                let latestTranscript = await Self.formatTranscriptOffMain(
                    paragraphs: latestParagraphs, turns: latestTurns
                )
                guard canEditNotes(in: document), document.recordingGeneration == recordingGeneration,
                      document.liveTranscriptSequence == liveTranscriptSequence else { return }
                guard document.notesRevision == notesRevision, document.notes == original else {
                    error = "Notes changed during enhancement. Run it again to include your edits."
                    return
                }
                switch EnhancementTranscriptFreshness.evaluate(
                    startedTranscript: transcript,
                    latestTranscript: latestTranscript,
                    generationBeforeFormat: contentGenerationAtCheck,
                    generationAfterFormat: document.coalescingGeneration,
                    attempt: attempt,
                    maxRestarts: maxTranscriptRestarts
                ) {
                case .accept:
                    break
                case .restart:
                    continue
                case .rejectStale:
                    error = "Transcript speakers changed during enhancement. Run it again to use the latest names."
                    return
                }
                if document.activeEnhancementRunID == runID {
                    document.enhancementTask = nil
                    document.activeEnhancementRunID = nil
                    document.canRestartEnhancement = false
                    document.restartEnhancementForTranscriptUpdate = false
                }
                document.previousNotesBeforeEnhance = original
                document.dismissCitationPopover()
                setNotes(updated, in: document)
                document.editingNotes = false
                do {
                    try await flushNotes(in: document)
                    if let store, !Task.isCancelled, documents[document.manifest.meetingID] === document,
                       document.manifest.titleSource == .placeholder {
                        await applyAutomaticTitle(to: document, store: store)
                    }
                } catch {
                    self.error = "The notes could not be saved."
                }
                return
            } catch {
                self.error = aiFailure(error, localEndpoint: localEndpoint)
                return
            }
        }
    }

    func cancelEnhancement(in document: MeetingDocument) {
        document.canRestartEnhancement = false
        document.restartEnhancementForTranscriptUpdate = false
        document.enhancementTask?.cancel()
    }

    func copyNotes(in document: MeetingDocument) {
        guard !document.notes.isEmpty else { return }
        let notes = NotesMarkdown.strippingCitations(from: document.notes, maxIndex: document.paragraphs.count)
        copyToPasteboard(notes, confirmed: \.copiedNotes, in: document)
    }

    func copyTranscript(in document: MeetingDocument) {
        guard !document.paragraphs.isEmpty else { return }
        copyToPasteboard(document.transcriptForClipboard, confirmed: \.copiedTranscript, in: document)
    }

    func shareTranscriptToTelegram(in document: MeetingDocument) {
        guard !document.paragraphs.isEmpty, !document.sharingTranscriptToTelegram,
              !document.sharedTranscriptToTelegram else { return }
        guard let telegramURL = TranscriptShareExport.telegramBundleIdentifiers
            .compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) })
            .first else {
            error = "Telegram is not installed."
            return
        }

        let title = document.manifest.title
        let startedAt = document.manifest.startedAt
        let endedAt = document.manifest.endedAt
        let manifestParticipants = document.manifest.participants
        let calendarAttendees = document.attendeeNames
        let paragraphs = document.paragraphs
        document.sharingTranscriptToTelegram = true

        Task { @MainActor [weak self] in
            defer { document.sharingTranscriptToTelegram = false }
            let fileURL: URL
            do {
                fileURL = try await Task.detached(priority: .userInitiated) {
                    let participants = MeetingParticipants.summarize(
                        paragraphs: paragraphs,
                        manifestParticipants: manifestParticipants,
                        calendarAttendees: calendarAttendees
                    ).map(\.name)
                    return try TranscriptShareExport.writeTemporaryFile(
                        title: title,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        participants: participants,
                        paragraphs: paragraphs
                    )
                }.value
            } catch {
                self?.error = "Could not prepare the transcript for Telegram."
                return
            }

            let scheduledCleanup = TranscriptShareExport.scheduleTemporaryRemoval(for: fileURL)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                _ = try await NSWorkspace.shared.open([fileURL], withApplicationAt: telegramURL, configuration: config)
                document.sharedTranscriptToTelegram = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1_500))
                    document.sharedTranscriptToTelegram = false
                }
            } catch {
                scheduledCleanup.cancel()
                Task.detached(priority: .utility) {
                    TranscriptShareExport.removeTemporaryEntry(for: fileURL)
                }
                self?.error = "Could not open Telegram to share the transcript."
            }
        }
    }

    @discardableResult
    func copyChatMessage(_ content: String) -> Bool {
        let message = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !message.isEmpty && writeToPasteboard(message)
    }

    private func copyToPasteboard(_ text: String, confirmed: ReferenceWritableKeyPath<MeetingDocument, Bool>,
                                  in document: MeetingDocument) {
        guard !document[keyPath: confirmed], writeToPasteboard(text) else { return }
        document[keyPath: confirmed] = true
        Task {
            try? await Task.sleep(for: .milliseconds(1_500))
            document[keyPath: confirmed] = false
        }
    }

    private func writeToPasteboard(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    func restoreOriginalNotes(in document: MeetingDocument) {
        guard canEditNotes(in: document), !document.enhancing,
              let original = document.previousNotesBeforeEnhance else { return }
        document.previousNotesBeforeEnhance = nil
        editNotes(original, in: document)
        document.editingNotes = false
    }

    func askChat(_ question: String, in document: MeetingDocument) async {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !document.asking, !aiBlocked(for: document),
              !aiDisabledLocalOnly(for: document) else { return }
        let privacyMode = document.manifest.privacyMode
        let localEndpoint = usesLocalLLM(forPrivacyMode: privacyMode) ? settings.localLLMEndpoint : nil
        let history = document.chat
        document.asking = true
        defer { document.asking = false }
        do {
            let answer = try await llm(forPrivacyMode: privacyMode).chat(
                question: question, history: history, transcript: document.transcript,
                notes: document.notes, privacyMode: privacyMode
            )
            guard document.chat == history else { return }
            document.chat += [ChatMessage(role: .user, content: question),
                              ChatMessage(role: .assistant, content: answer)]
        } catch {
            guard document.chat == history else { return }
            self.error = aiFailure(error, localEndpoint: localEndpoint)
        }
    }

    var canLabelSpeakers: Bool { speakerResolver != nil }

    func applyRetention() async {
        guard let sweeper else { return }
        do {
            try await sweeper.updateRetention(settings.retention)
            await sweepArchives()
        } catch {
            self.error = "Listen could not update audio retention."
        }
    }

    private func sweepArchives() async {
        guard let sweeper else { return }
        do {
            try await sweeper.sweepExpired()
            if let currentDocument { await refreshAudioArchive(for: currentDocument) }
        }
        catch { self.error = "Listen could not remove an expired audio archive." }
    }

    private func refreshAudioArchive(for document: MeetingDocument) async {
        guard let store else { return }
        let manifest = document.manifest
        let tracks = await store.availableAudioTracks(for: manifest)
        guard !Task.isCancelled, self.store === store, documents[manifest.meetingID] === document,
              document.manifest.endedAt == manifest.endedAt else { return }
        let previous = document.availableAudioTracks
        document.availableAudioTracks = tracks
        if currentDocument === document, !previous.isSubset(of: tracks) {
            closeAudioSamples(in: document)
        }
    }

    private func archivedTracks(for document: MeetingDocument) throws -> [AudioTrack: URL] {
        guard document.manifest.endedAt != nil, let paths else { return [:] }
        return try paths.archiveTracks(for: document.manifest.meetingID)
    }

    func canOpenMeetingAudio(for manifest: MeetingManifest) -> Bool {
        let id = manifest.meetingID
        return manifest.endedAt != nil && (manifest.status == .final || manifest.status == .failed)
            && !isRecording && !changingRecording && documents[id]?.reanalyzing != true
            && !isFinalizing(id) && !deletingMeetingIDs.contains(id)
    }

    func canUseMeetingAudio(in document: MeetingDocument) -> Bool {
        currentDocument === document && document.hasAudioArchive && canOpenMeetingAudio(for: document.manifest)
    }

    func availableAudioArchives(for manifests: [MeetingManifest]) async -> Set<MeetingID> {
        guard let store, !Task.isCancelled else { return [] }
        let candidates = manifests.filter { canOpenMeetingAudio(for: $0) }
        let available = await store.availableAudioArchives(for: candidates)
        guard !Task.isCancelled, self.store === store else { return [] }
        return Set(candidates.compactMap { manifest in
            canOpenMeetingAudio(for: manifest) && available.contains(manifest.meetingID) ? manifest.meetingID : nil
        })
    }

    func openAudioSamples(in document: MeetingDocument, selection: MeetingAudioSelection? = nil,
                          initialTarget: VoiceSampleTarget = .me) {
        guard canUseMeetingAudio(in: document),
              let track = selection?.track ?? AudioTrack.allCases.first(where: { document.availableAudioTracks.contains($0) }),
              document.availableAudioTracks.contains(track) else { return }
        if selection == nil, let tracks = try? archivedTracks(for: document) {
            for candidate in AudioTrack.allCases where document.availableAudioTracks.contains(candidate) {
                guard let url = tracks[candidate] else { continue }
                do { try audioPlayer.load(url: url) }
                catch { continue }
                guard audioPlayer.duration > 0 else { continue }
                audioPlayer.stop()
                document.audioSampleDraft = AudioSampleDraft(track: candidate, target: initialTarget)
                return
            }
        }
        let draft = AudioSampleDraft(track: track, target: initialTarget)
        document.audioSampleDraft = draft
        loadSampleTrack(track, in: document)
        if let selection, audioPlayer.duration > 0 {
            draft.startSec = min(max(0, selection.startSec), audioPlayer.duration)
            draft.endSec = min(max(0, selection.endSec), audioPlayer.duration)
            audioPlayer.seek(to: draft.startSec)
        }
    }

    func openParticipantAudioSamples(_ paragraphs: [TranscriptParagraph], target: VoiceSampleTarget,
                                     in document: MeetingDocument) {
        guard canUseMeetingAudio(in: document) else { return }
        let tracks = (try? archivedTracks(for: document)) ?? [:]
        var unreadableTracks: Set<AudioTrack> = []
        for paragraph in paragraphs {
            guard let url = tracks[paragraph.track], !unreadableTracks.contains(paragraph.track) else { continue }
            do { try audioPlayer.load(url: url) }
            catch {
                unreadableTracks.insert(paragraph.track)
                continue
            }
            guard let range = try? AudioClipRange(startSec: paragraph.startSec, endSec: paragraph.endSec,
                                                  totalDurationSec: audioPlayer.duration) else { continue }
            audioPlayer.stop()
            audioPlayer.seek(to: range.startSec)
            let draft = AudioSampleDraft(track: paragraph.track, target: target)
            draft.startSec = range.startSec
            draft.endSec = range.embeddingEndSec
            document.audioSampleDraft = draft
            return
        }
        audioPlayer.unload()
        document.speakerStatusMessage = "No saved clip has at least 2 seconds for this participant."
    }

    func closeAudioSamples(in document: MeetingDocument?) {
        document?.ui.showingPeopleFromAudio = false
        document?.audioSampleDraft = nil
        if document === currentDocument { audioPlayer.unload() }
    }

    func loadSampleTrack(_ track: AudioTrack, in document: MeetingDocument) {
        guard let draft = document.audioSampleDraft, canUseMeetingAudio(in: document) else { return }
        draft.track = track
        draft.startSec = 0
        draft.endSec = 0
        audioPlayer.unload()
        do {
            guard let url = try archivedTracks(for: document)[track] else { throw CocoaError(.fileNoSuchFile) }
            try audioPlayer.load(url: url)
        } catch {
            document.speakerStatusMessage = "This audio track could not be opened."
            Task { await refreshAudioArchive(for: document) }
        }
    }

    func playMeetingClip(_ selection: MeetingAudioSelection, in document: MeetingDocument, paragraphID: String? = nil) {
        guard canUseMeetingAudio(in: document) else { return }
        if let paragraphID, audioPlayer.activeParagraphID == paragraphID {
            audioPlayer.stop()
            return
        }
        do {
            guard let url = try archivedTracks(for: document)[selection.track] else { throw CocoaError(.fileNoSuchFile) }
            try audioPlayer.playClip(url: url, startSec: selection.startSec, endSec: selection.endSec,
                                     paragraphID: paragraphID)
        } catch {
            document.speakerStatusMessage = "This audio clip could not be played."
            Task { await refreshAudioArchive(for: document) }
        }
    }

    func canSaveMeetingSample(in document: MeetingDocument) -> Bool {
        canUseMeetingAudio(in: document) && voiceprints != nil && !document.savingVoiceSample && !document.editingSpeaker
    }

    func canReanalyzeSpeakers(for document: MeetingDocument) -> Bool {
        canUseMeetingAudio(in: document) && canLabelSpeakers && !document.editingSpeaker && !document.savingVoiceSample
    }

    func reidentifyHelp(for document: MeetingDocument) -> String {
        if isFinalizing(document.manifest.meetingID) { return "Wait for this meeting to finish transcribing" }
        if isRecording || changingRecording { return "Finish the current recording to re-identify speakers" }
        if !document.hasAudioArchive { return "Re-identification requires saved meeting audio" }
        if document.reanalyzing { return "Listen is re-identifying speakers" }
        if document.editingSpeaker || document.savingVoiceSample { return "Wait for the current speaker change to finish" }
        if !canLabelSpeakers { return "Speaker identification is unavailable" }
        return "Match speakers in this meeting using current voice samples"
    }

    func reanalyzeSpeakers(for document: MeetingDocument) async {
        guard canReanalyzeSpeakers(for: document), let paths else { return }
        audioPlayer.stop()
        document.speakerStatusOffersReidentify = false
        document.reanalyzing = true
        defer { document.reanalyzing = false }
        await resolveSpeakers(in: document, zoomHints: [], paths: paths, threshold: settings.voiceprintMatchThreshold,
                              resolver: speakerResolverForMeeting(document), requiresArchive: true)
        await refreshAudioArchive(for: document)
    }

    func canToggleSharedMicrophone(for document: MeetingDocument) -> Bool {
        let id = document.manifest.meetingID
        if recordingMeetingID == id {
            return !changingRecording && !document.editingSpeaker && !document.reanalyzing
                && !document.savingVoiceSample && !deletingMeetingIDs.contains(id)
        }
        if document.manifest.captureMode.isSharedMicrophone {
            return !isFinalizing(id) && !isRecording && !changingRecording
                && !document.reanalyzing && !document.editingSpeaker
                && !document.savingVoiceSample && !deletingMeetingIDs.contains(id)
        }
        return canReanalyzeSpeakers(for: document)
    }

    func sharedMicrophoneHelp(for document: MeetingDocument) -> String {
        let isShared = document.manifest.captureMode.isSharedMicrophone
        if recordingMeetingID == document.manifest.meetingID {
            return isShared
                ? "Separating multiple voices on this Mac’s microphone. Click to label your microphone as Me only."
                : "Microphone is labeled Me only. Click to separate multiple voices sharing this Mac’s microphone."
        }
        if !canToggleSharedMicrophone(for: document) {
            return reidentifyHelp(for: document)
        }
        return isShared
            ? "Switch microphone to Me only"
            : "Separate multiple voices on this Mac’s microphone and re-identify speakers"
    }

    private func handleActiveCallChanged(_ call: ActiveConferenceCall?) {
        activeCall = call
        guard call != nil,
              !settings.sharedMicrophoneRoom,
              !changingRecording,
              let id = recordingMeetingID,
              let document = documents[id],
              !document.captureModePinnedByUser,
              !document.editingSpeaker,
              document.manifest.captureMode == .onlineSharedMic else { return }
        Task { [weak self, weak document] in
            guard let self, let document else { return }
            await self.autoSwitchRecordingToSoloMic(for: document)
        }
    }

    private func autoSwitchRecordingToSoloMic(for document: MeetingDocument) async {
        let id = document.manifest.meetingID
        guard recordingMeetingID == id,
              documents[id] === document,
              !changingRecording,
              !settings.sharedMicrophoneRoom,
              !document.captureModePinnedByUser,
              !document.editingSpeaker,
              document.manifest.captureMode == .onlineSharedMic,
              let store, let paths else { return }
        document.editingSpeaker = true
        defer { document.editingSpeaker = false }
        do {
            let updated = try await store.updateCaptureMode(.onlineSolo, in: id,
                                                            privacyMode: document.manifest.privacyMode)
            guard documents[id] === document else { return }
            updateManifest(updated, in: document)
            guard recordingMeetingID == id else { return }
            if let worker = try? await transcriber?.value {
                guard recordingMeetingID == id, documents[id] === document else { return }
                await worker.updateCaptureMode(.onlineSolo)
            }
            guard recordingMeetingID == id, documents[id] === document else { return }
            liveSpeakerSequence = 0
            if !isPaused {
                startLiveSpeakers(for: document, paths: paths, immediateFirstPass: true)
            }
        } catch {
            // Non-fatal: keep recording in its current mode if mode update fails.
        }
    }

    func toggleSharedMicrophone(for document: MeetingDocument) async {
        let id = document.manifest.meetingID
        guard canToggleSharedMicrophone(for: document), documents[id] === document,
              let store, let paths else { return }
        let nextMode: CaptureMode = document.manifest.captureMode.isSharedMicrophone ? .onlineSolo : .onlineSharedMic
        document.captureModePinnedByUser = true
        if recordingMeetingID == id {
            document.editingSpeaker = true
            defer { document.editingSpeaker = false }
            do {
                let updated = try await store.updateCaptureMode(nextMode, in: id,
                                                                privacyMode: document.manifest.privacyMode)
                guard documents[id] === document else { return }
                updateManifest(updated, in: document)
                guard recordingMeetingID == id else { return }
                if let worker = try? await transcriber?.value {
                    guard recordingMeetingID == id, documents[id] === document else { return }
                    await worker.updateCaptureMode(nextMode)
                }
                guard recordingMeetingID == id, documents[id] === document else { return }
                liveSpeakerSequence = 0
                if !isPaused {
                    startLiveSpeakers(for: document, paths: paths, immediateFirstPass: true)
                }
            } catch {
                self.error = "Listen could not update microphone speaker mode."
            }
            return
        }
        audioPlayer.stop()
        document.speakerStatusOffersReidentify = false
        document.reanalyzing = true
        defer { document.reanalyzing = false }
        if nextMode == .onlineSolo {
            do {
                let collapsed = try await store.collapseMicToSolo(in: id,
                                                                  privacyMode: document.manifest.privacyMode)
                if documents[id] === document {
                    updateManifest(collapsed.manifest, in: document)
                    updateTranscript(collapsed, in: document)
                    document.clusterEmbeddings = document.clusterEmbeddings.filter { !$0.key.hasPrefix("mic:") }
                }
            } catch {
                self.error = "Listen could not switch microphone speakers to Me only."
            }
            await refreshAudioArchive(for: document)
            return
        }
        do {
            let updated = try await store.updateCaptureMode(nextMode, in: id,
                                                            privacyMode: document.manifest.privacyMode)
            updateManifest(updated, in: document)
        } catch {
            self.error = "Listen could not update microphone speaker mode."
            return
        }
        await resolveSpeakers(in: document, zoomHints: [], paths: paths, threshold: settings.voiceprintMatchThreshold,
                              resolver: speakerResolverForMeeting(document), requiresArchive: true)
        await refreshAudioArchive(for: document)
    }

    private func resolveSpeakers(in document: MeetingDocument, zoomHints: [String], paths: StoragePaths,
                                 threshold: Double, resolver: HybridSpeakerResolver? = nil,
                                 startingAt: Double? = nil, requiresArchive: Bool = false) async {
        guard let resolver else { return }
        let manifest = document.manifest
        do {
            let tracks = try paths.archiveTracks(for: manifest.meetingID)
            if requiresArchive, tracks.isEmpty { return }
            guard let result = try await resolver.resolveAndApply(to: manifest.meetingID,
                privacyMode: manifest.privacyMode, tracks: tracks, attendeeHints: document.attendeeNames, zoomHints: zoomHints,
                threshold: threshold, startingAt: startingAt
            ), documents[manifest.meetingID] === document else { return }
            updateTranscript(result.meeting, in: document)
            document.clusterEmbeddings = result.resolution.clusterEmbeddings
            if !result.resolution.failedTracks.isEmpty {
                self.error = "Speaker identification could not finish for all audio tracks. Listen kept the available transcript."
            }
        } catch {
            self.error = "Speaker identification could not finish. Listen kept the available transcript."
        }
    }

    private func speakerResolverForMeeting(_ document: MeetingDocument) -> HybridSpeakerResolver? {
        guard document.manifest.privacyMode else { return speakerResolver }
        guard let voiceprints, let store else { return nil }
        let offlineDiarizer = cachedDiarizer ?? FluidAudioDiarizer(cachedModelsOnly: true)
        cachedDiarizer = offlineDiarizer
        return HybridSpeakerResolver(diarizer: offlineDiarizer,
                                     voiceprints: voiceprints, meetings: store, zoom: zoom,
                                     attributionLog: attributionLog)
    }

    private static func liveSpeakerPollInterval(elapsedSec: TimeInterval) -> Duration? {
        elapsedSec <= 60 ? .seconds(10) : .seconds(30)
    }

    private func startLiveSpeakers(for document: MeetingDocument, paths: StoragePaths,
                                   immediateFirstPass: Bool = false) {
        guard let speakerResolver = recordingSpeakerResolver else { return }
        let manifest = document.manifest
        let zoomHints: [String]? = manifest.captureMode == .offlineRoom ? [] : nil
        let startingAt = continuationStartSec
        let previous = liveSpeakers
        previous?.cancel()
        liveSpeakers = Task { [weak self, weak document] in
            await previous?.value
            var runImmediately = immediateFirstPass
            while !Task.isCancelled {
                guard let elapsedSec = self?.elapsedRecordingTime() else { return }
                let interval = Self.liveSpeakerPollInterval(elapsedSec: elapsedSec)
                if runImmediately {
                    runImmediately = false
                } else {
                    guard let interval else { return }
                    do { try await Task.sleep(for: interval) } catch { return }
                    guard let currentElapsed = self?.elapsedRecordingTime(),
                          Self.liveSpeakerPollInterval(elapsedSec: currentElapsed) != nil else { return }
                }
                guard let self, let document, self.recordingMeetingID == manifest.meetingID else { return }
                guard !self.isPaused, document.liveTranscriptSequence > self.liveSpeakerSequence else {
                    if interval == nil { return }
                    continue
                }
                // A live pass is opportunistic. The closed archive is analyzed at Stop.
                guard let result = try? await speakerResolver.resolveLiveAndApply(to: manifest.meetingID,
                    privacyMode: manifest.privacyMode, paths: paths, attendeeHints: document.attendeeNames,
                    zoomHints: zoomHints, threshold: self.settings.voiceprintMatchThreshold,
                    startingAt: startingAt),
                    !Task.isCancelled, self.recordingMeetingID == manifest.meetingID,
                    self.documents[manifest.meetingID] === document else {
                    if interval == nil { return }
                    continue
                }
                let isCurrent = result.analyzedSequence == result.meeting.liveTranscriptSequence
                    && result.meeting.manifest.revision >= document.transcriptRevision
                self.updateTranscript(result.meeting, in: document)
                guard isCurrent else {
                    if interval == nil { return }
                    continue
                }
                if !result.resolution.clusterEmbeddings.isEmpty {
                    document.clusterEmbeddings.merge(result.resolution.clusterEmbeddings) { _, updated in updated }
                }
                if result.resolution.failedTracks.isEmpty && result.resolution.skippedTracks.isEmpty {
                    self.liveSpeakerSequence = result.analyzedSequence
                }
                if interval == nil { return }
            }
        }
    }

    func labelSpeaker(_ cluster: String, in document: MeetingDocument, person: SpeakerProfile? = nil,
                      newName: String? = nil) async {
        guard !document.editingSpeaker, !document.reanalyzing, !document.savingVoiceSample,
              !isFinalizing(document.manifest.meetingID),
              !(changingRecording && activeID == document.manifest.meetingID),
              let voiceprints, let speakerResolver, let store else { return }
        document.editingSpeaker = true
        defer { document.editingSpeaker = false }
        let manifest = document.manifest
        do {
            let profile: SpeakerProfile
            if let person { profile = person }
            else if let newName { profile = try await voiceprints.createProfile(displayName: newName) }
            else { profile = try await voiceprints.selfProfile() }
            let current = try await speakerResolver.relabelSpeaker(meetingID: manifest.meetingID, clusterLabel: cluster,
                targetProfile: profile, embedding: document.clusterEmbeddings[cluster]?.vector,
                durationSec: document.clusterEmbeddings[cluster]?.durationSec ?? 0, privacyMode: manifest.privacyMode)
            updateTranscript(current, in: document)
            document.speakerStatusMessage = "Labeled speaker as \(profile.displayName)."
            try await reloadPeople()
            await refreshMeetings()

            // Reopened meetings can recover an embedding while the local archive still exists.
            if document.clusterEmbeddings[cluster] == nil, manifest.endedAt != nil,
               let track = current.turns.first(where: { $0.speakerGroup == cluster })?.track,
               cluster.hasPrefix("\(track.rawValue):cluster:"),
               let archiveResolver = speakerResolverForMeeting(document),
               let url = try archivedTracks(for: document)[track] {
                do {
                    let resolution = try await archiveResolver.resolve(mode: manifest.captureMode, tracks: [track: url],
                        turns: current.turns, zoomHints: [], threshold: settings.voiceprintMatchThreshold)
                    if resolution.failedTracks.contains(track) {
                        self.error = "The speaker label was saved. Its voice sample could not be enrolled."
                    }
                    document.clusterEmbeddings.merge(resolution.clusterEmbeddings) { first, _ in first }
                    if let embedding = document.clusterEmbeddings[cluster] {
                        _ = try await speakerResolver.relabelSpeaker(meetingID: manifest.meetingID, clusterLabel: cluster,
                            targetProfile: profile, embedding: embedding.vector, durationSec: embedding.durationSec,
                            privacyMode: manifest.privacyMode)
                        try await reloadPeople()
                    }
                } catch {
                    self.error = "The speaker label was saved. Its voice sample could not be enrolled."
                }
            }
        } catch VoiceprintStoreError.duplicateProfile {
            self.error = "This name is already in People. Select the existing profile."
        } catch {
            if let updated = try? await store.details(for: manifest.meetingID, privacyMode: manifest.privacyMode) {
                updateTranscript(updated, in: document)
            }
            self.error = "Listen could not complete the speaker assignment."
        }
    }

    func addPersonProfile(named name: String) async {
        do {
            guard let voiceprints else { throw VoiceprintStoreError.profileNotFound }
            try await voiceprints.createProfile(displayName: name)
            try await reloadPeople()
            peopleDraft.message = nil
        } catch {
            peopleDraft.message = Self.personNameError(error, fallback: "The profile could not be added.")
        }
    }

    func renamePersonProfile(_ person: SpeakerProfile, to newName: String) async {
        guard !peopleDraft.busy, enrollingProfileID == nil else { return }
        peopleDraft.busy = true
        defer { peopleDraft.busy = false }
        do {
            guard let voiceprints else { throw VoiceprintStoreError.profileNotFound }
            let renamed = try await voiceprints.renameProfile(id: person.id, displayName: newName)
            try await reloadPeople()
            if person.displayName != renamed.displayName {
                let stats = await renameSpeakerAcrossMeetings(from: person.displayName, to: renamed.displayName)
                peopleDraft.message = Self.speakerRewriteSummary(
                    base: "Renamed to “\(renamed.displayName)”",
                    updated: stats.updated,
                    skipped: stats.skipped,
                    failed: stats.failed
                )
            } else {
                peopleDraft.message = nil
            }
        } catch {
            peopleDraft.message = Self.personNameError(error, fallback: "The profile could not be renamed.")
        }
    }

    func mergePersonProfile(_ source: SpeakerProfile, into target: SpeakerProfile) async {
        guard !peopleDraft.busy, enrollingProfileID == nil else { return }
        peopleDraft.busy = true
        defer { peopleDraft.busy = false }
        do {
            guard let voiceprints else { throw VoiceprintStoreError.profileNotFound }
            let merged = try await voiceprints.mergeProfile(from: source.id, into: target.id)
            try await reloadPeople()
            peopleDraft.selectedProfileID = merged.id
            peopleDraft.expandedMeetingProfileIDs.remove(source.id)
            let stats = await renameSpeakerAcrossMeetings(from: source.displayName, to: merged.displayName)
            peopleDraft.message = Self.speakerRewriteSummary(
                base: "Merged “\(source.displayName)” into “\(merged.displayName)”",
                updated: stats.updated,
                skipped: stats.skipped,
                failed: stats.failed
            )
        } catch {
            peopleDraft.message = Self.personNameError(error, fallback: "The profiles could not be merged.")
        }
    }

    private func renameSpeakerAcrossMeetings(from oldName: String, to newName: String)
        async -> (updated: Int, skipped: Int, failed: Int) {
        guard let store else { return (0, 0, 0) }
        let oldKey = VoiceprintStore.nameKey(oldName)
        guard !oldKey.isEmpty, oldName != newName else { return (0, 0, 0) }

        var candidatesByID: [MeetingID: MeetingManifest] = [:]
        for manifest in meetings {
            let matchesManifest = manifest.participants.contains { VoiceprintStore.nameKey($0) == oldKey }
            let matchesDocument = documents[manifest.meetingID]?.turns.contains {
                VoiceprintStore.nameKey($0.speaker) == oldKey
            } == true
            if matchesManifest || matchesDocument {
                candidatesByID[manifest.meetingID] = manifest
            }
        }
        for (id, doc) in documents where candidatesByID[id] == nil {
            if doc.turns.contains(where: { VoiceprintStore.nameKey($0.speaker) == oldKey }) {
                candidatesByID[id] = doc.manifest
            }
        }

        var updated = 0
        var skipped = 0
        var failed = 0
        for manifest in candidatesByID.values.sorted(by: { $0.startedAt > $1.startedAt }) {
            let id = manifest.meetingID
            let doc = documents[id]
            if isFinalizing(id) || deletingMeetingIDs.contains(id) || (changingRecording && activeID == id)
                || doc?.editingSpeaker == true || doc?.reanalyzing == true || doc?.savingVoiceSample == true {
                skipped += 1
                continue
            }
            doc?.editingSpeaker = true
            defer { doc?.editingSpeaker = false }
            do {
                if let details = try await store.renameSpeaker(in: id, privacyMode: manifest.privacyMode,
                                                               from: oldName, to: newName) {
                    if let doc { updateTranscript(details, in: doc) }
                    updated += 1
                }
            } catch {
                failed += 1
            }
        }
        if updated > 0 { await refreshMeetings() }
        return (updated, skipped, failed)
    }

    private static func speakerRewriteSummary(base: String, updated: Int, skipped: Int, failed: Int) -> String {
        var notes: [String] = []
        if updated > 0 {
            notes.append("updated \(updated) \(updated == 1 ? "meeting" : "meetings")")
        }
        if skipped > 0 {
            notes.append("skipped \(skipped) busy \(skipped == 1 ? "meeting" : "meetings")")
        }
        if failed > 0 {
            notes.append("could not update \(failed) \(failed == 1 ? "meeting" : "meetings")")
        }
        guard !notes.isEmpty else { return "\(base)." }
        return "\(base) — \(notes.joined(separator: ", "))."
    }

    private static func personNameError(_ error: any Error, fallback: String) -> String {
        switch error as? VoiceprintStoreError {
        case .invalidName: return "Enter a name for this person."
        case .duplicateProfile: return "A profile already uses this name."
        case .invalidMerge: return "Choose a different profile to merge into."
        default: return fallback
        }
    }

    func isEnrollingVoiceSample(for person: SpeakerProfile?) -> Bool {
        enrollmentID(for: person) == enrollingProfileID
    }

    private func enrollmentID(for person: SpeakerProfile?) -> String { person?.id ?? "me" }

    func recordVoiceSample(for person: SpeakerProfile?, seconds: Int = 5) async {
        guard activeID == nil, !changingRecording, dictationState == .idle, enrollingProfileID == nil else {
            peopleDraft.message = "Finish the current recording, dictation, or voice sample and try again."
            return
        }
        guard let voiceprints, let audio = dictationAudio, let dictation else {
            peopleDraft.message = "Voice sample recording is unavailable."
            return
        }
        guard Double(seconds) >= VoiceprintStore.minSpeechDuration else {
            peopleDraft.message = "Record at least 2 seconds of speech."
            return
        }

        enrollingProfileID = enrollmentID(for: person)
        recordingVoiceSample = true
        peopleDraft.message = nil
        defer {
            enrollingProfileID = nil
            enrollmentCountdown = 0
            enrollmentLevel = 0
            recordingVoiceSample = false
        }

        // Wait for hotkey actions already queued before reserving the microphone.
        await dictationCommand?.value
        guard await dictation.state == .idle else {
            peopleDraft.message = "Finish dictation before recording a voice sample."
            return
        }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        do {
            try await audio.startVoiceSample(at: tempURL)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let clock = ContinuousClock()
            var tick = clock.now
            do {
                let meter = Task { [weak self] in
                    while !Task.isCancelled {
                        let level = await audio.takeLevel()
                        guard !Task.isCancelled, let self else { return }
                        self.enrollmentLevel = level
                        do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                    }
                }
                defer { meter.cancel() }
                for remaining in stride(from: seconds, through: 1, by: -1) {
                    enrollmentCountdown = remaining
                    tick = tick.advanced(by: .seconds(1))
                    try await clock.sleep(until: tick)
                }
            } catch {
                _ = try? await audio.stop()
                throw error
            }
            _ = try await audio.stop()
            recordingVoiceSample = false
            enrollmentCountdown = 0
            try await enrollVoiceSample(for: person, from: tempURL, in: voiceprints)
        } catch AudioCaptureError.microphoneDenied {
            peopleDraft.message = "Allow microphone access in System Settings to record a voice sample."
        } catch is PathOverlapError {
            peopleDraft.message = "Choose an export folder outside the system temporary folder."
        } catch is CancellationError {
            peopleDraft.message = "Voice sample recording canceled."
        } catch {
            peopleDraft.message = Self.voiceSampleError(error, fallback: "The voice sample could not be recorded.")
        }
    }

    func importVoiceSample(for person: SpeakerProfile?, from url: URL) async {
        guard enrollingProfileID == nil else {
            peopleDraft.message = "Wait for the current voice sample to finish."
            return
        }
        guard let voiceprints else {
            peopleDraft.message = "The voiceprint store could not be opened."
            return
        }
        enrollingProfileID = enrollmentID(for: person)
        peopleDraft.message = nil
        defer { enrollingProfileID = nil }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            try await enrollVoiceSample(for: person, from: url, in: voiceprints)
        } catch {
            peopleDraft.message = Self.voiceSampleError(error, fallback: "The audio file could not be added as a voice sample.")
        }
    }

    func saveMeetingSample(_ selection: MeetingAudioSelection, target: VoiceSampleTarget, name: String = "",
                           in document: MeetingDocument) async {
        guard canSaveMeetingSample(in: document), let voiceprints else { return }
        let manifest = document.manifest
        let id = manifest.meetingID
        document.savingVoiceSample = true
        document.speakerStatusMessage = nil
        defer { document.savingVoiceSample = false }
        do {
            guard let url = try archivedTracks(for: document)[selection.track] else { throw CocoaError(.fileNoSuchFile) }
            let extractor = sampleDiarizer(cachedModelsOnly: manifest.privacyMode)
            let (vector, durationSec) = try await extractor.extractEmbedding(from: url, startSec: selection.startSec,
                                                                             endSec: selection.endSec)
            try Task.checkCancellation()
            guard self.voiceprints === voiceprints, documents[id] === document,
                  !deletingMeetingIDs.contains(id) else { return }
            let profile: SpeakerProfile
            switch target {
            case .me:
                profile = try await voiceprints.selfProfile()
            case .person(let profileID):
                guard let person = people.first(where: { $0.id == profileID }) else {
                    throw VoiceprintStoreError.profileNotFound
                }
                profile = person
            case .newPerson:
                profile = try await voiceprints.createProfile(displayName: name)
            }
            guard self.voiceprints === voiceprints, documents[id] === document,
                  !deletingMeetingIDs.contains(id) else { return }
            try await voiceprints.enrollSample(profileID: profile.id, vector: vector, sourceMeetingID: id,
                                               durationSec: durationSec)
            if let pruned = try? await voiceprints.pruneContaminatedSamples(), !pruned.isEmpty {
                await attributionLog?.logPrunedSamples(pruned)
            }
            let duration = durationSec.formatted(.number.precision(.fractionLength(1)))
            document.speakerStatusMessage = "Saved \(duration) s voice sample for \(profile.displayName)."
            document.speakerStatusOffersReidentify = true
            do { try await reloadPeople() }
            catch { self.error = "The sample was saved. Listen could not refresh People." }
        } catch {
            await refreshAudioArchive(for: document)
            let fallback = manifest.privacyMode
                ? "The voice sample could not be saved. Check the audio and the installed speaker model."
                : "The voice sample could not be saved. Check the audio and try again."
            document.speakerStatusMessage = Self.voiceSampleError(error, fallback: Self.personNameError(error, fallback: fallback))
        }
    }

    private func sampleDiarizer(cachedModelsOnly: Bool = false) -> FluidAudioDiarizer {
        if cachedModelsOnly {
            if let cachedDiarizer { return cachedDiarizer }
            let created = FluidAudioDiarizer(cachedModelsOnly: true)
            cachedDiarizer = created
            return created
        }
        if let diarizer { return diarizer }
        let created = FluidAudioDiarizer()
        diarizer = created
        return created
    }

    private func enrollVoiceSample(for person: SpeakerProfile?, from url: URL, in store: VoiceprintStore) async throws {
        let extractor = sampleDiarizer(cachedModelsOnly: privacyMode)
        let (vector, durationSec) = try await extractor.extractEmbedding(from: url)
        try Task.checkCancellation()
        let profile: SpeakerProfile
        if let person { profile = person }
        else { profile = try await store.selfProfile() }
        try await store.enrollSample(profileID: profile.id, vector: vector, durationSec: durationSec)
        if let pruned = try? await store.pruneContaminatedSamples(), !pruned.isEmpty {
            await attributionLog?.logPrunedSamples(pruned)
        }
        try await reloadPeople()
        let duration = durationSec.formatted(.number.precision(.fractionLength(1)))
        let name = people.first(where: { $0.id == profile.id })?.displayName ?? profile.displayName
        peopleDraft.message = "Added \(duration) s voice sample for \(name)."
    }

    private static func voiceSampleError(_ error: any Error, fallback: String) -> String {
        if error as? VoiceprintStoreError == .insufficientSpeech {
            return "Choose a voice sample with at least 2 seconds of speech."
        }
        return fallback
    }

    func deleteProfile(_ profile: SpeakerProfile) async {
        do {
            try await voiceprints?.deleteProfile(id: profile.id)
            try await reloadPeople()
            peopleDraft.message = nil
        } catch {
            peopleDraft.message = "The profile could not be deleted."
        }
    }

    func deleteSample(_ sample: VoiceEmbeddingSample) async {
        do {
            try await voiceprints?.deleteSample(id: sample.id)
            try await reloadPeople()
            peopleDraft.message = nil
        } catch {
            peopleDraft.message = "The voice sample could not be deleted."
        }
    }

    private func reloadPeople() async throws {
        guard let voiceprints else { return }
        peopleReloadRevision += 1
        let revision = peopleReloadRevision
        let profiles = try await voiceprints.listProfiles()
        var samples: [String: [VoiceEmbeddingSample]] = [:]
        for profile in profiles { samples[profile.id] = try await voiceprints.listSamples(profileID: profile.id) }
        guard self.voiceprints === voiceprints, peopleReloadRevision == revision else { return }
        people = profiles
        voiceSamples = samples
    }

    private func persistNotes(_ document: MeetingDocument) async throws {
        guard document.hasUnsavedNotes else { return }
        let manifest = document.manifest
        guard documents[manifest.meetingID] === document, let store else { throw CancellationError() }
        let revision = document.notesRevision
        let updated = try await store.saveNotes(document.notes, for: manifest.meetingID, privacyMode: manifest.privacyMode)
        updateManifest(updated, in: document)
        if document.notesRevision == revision { document.hasUnsavedNotes = false }
    }

    func llm(forPrivacyMode privacyMode: Bool = false, enhanceTemplate: EnhanceTemplate = .auto) throws -> LLMDispatcher {
        let route = aiRoute(forPrivacyMode: privacyMode)
        try PrivacyGuard.assertCloudAllowed(privacyMode: route == .blockedCloud, operation: "Notes and chat")
        let vocabulary = dictionary.assemblyAIKeyterms()
        switch route {
        case .localLoopback:
            guard let endpoint = URL(string: settings.localLLMEndpoint) else { throw LLMError.insecureEndpoint }
            let url = try LoopbackEndpointValidator.validated(endpoint)
            return LLMDispatcher(provider: LocalLoopbackLLMProvider(model: settings.localLLMModel, endpoint: url,
                requireLocalWeights: privacyMode, enhanceTemplate: enhanceTemplate, vocabularyTerms: vocabulary))
        case .localNotesOnly:
            return LLMDispatcher(provider: LocalNotesOnlyProvider())
        case .cloudPrimary, .blockedCloud:
            if settings.notesEngine == .codex {
                let path = (settings.codexPath as NSString).expandingTildeInPath
                let configured = path.isEmpty ? nil : URL(fileURLWithPath: path)
                return LLMDispatcher(provider: CodexCLIProvider(executable: configured, model: settings.codexModel,
                    reasoningEffort: settings.codexReasoningEffort, enhanceTemplate: enhanceTemplate,
                    vocabularyTerms: vocabulary))
            }
            guard let endpoint = URL(string: settings.compatibleEndpoint),
                  let key = try settings.secret("openai-compatible") ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
                  !key.isEmpty, !settings.compatibleModel.isEmpty else {
                throw AppError.configureCompatibleEngine
            }
            return LLMDispatcher(provider: OpenAICompatibleLLMProvider(apiKey: key, model: settings.compatibleModel,
                endpoint: endpoint, enhanceTemplate: enhanceTemplate, vocabularyTerms: vocabulary))
        }
    }

    private enum AppError: Error { case configureCompatibleEngine }

    private func aiFailure(_ error: any Error, localEndpoint: String?) -> String {
        if error is PrivacyModeBlockedError { return "Cloud AI is blocked for this private meeting." }
        if let error = error as? LocalLoopbackLLMError { return error.localizedDescription }
        if error is AppError { return "Set the API endpoint, model and key in Settings." }
        if let error = error as? LLMError {
            switch error {
            case .executableNotFound: return "Set the Codex executable path in Settings."
            case .localChatUnavailable: return "Transcript chat requires an AI engine."
            case .insecureEndpoint:
                return localEndpoint == nil ? "The API endpoint requires HTTPS."
                    : "Local LLM endpoint must use 127.0.0.1 or [::1]."
            case .processTimedOut: return "The Codex request timed out."
            case .processOutputLimit: return "The Codex response exceeded the output limit."
            default: break
            }
        }
        if let localEndpoint {
            if let error = error as? URLError {
                switch error.code {
                case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                    let host = URL(string: localEndpoint)?.host ?? "127.0.0.1"
                    return "Could not reach local LLM on \(host). Make sure Ollama is running."
                case .timedOut: return "The local LLM request timed out."
                default: break
                }
            }
            return "The local LLM request could not finish. Check the endpoint and model in Settings."
        }
        return "The AI request could not finish. Check the engine configuration and sign-in."
    }

    private func transcribeWhileRecording(_ document: MeetingDocument, engine: AudioCaptureEngine,
                                         transcriber: Task<ArchiveTranscriber, any Error>, store: MeetingStore) async {
        let id = document.manifest.meetingID
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(8)) } catch { break }
            let machine = await engine.machine
            guard !Task.isCancelled, activeID == id else { break }
            if machine.completion == .failed {
                if changingRecording { continue }
                Task { [weak self] in
                    guard let self, activeID == id else { return }
                    await stop()
                }
                break
            }
            guard !isPaused else { continue }
            let livePauseMessage = document.manifest.privacyMode
                ? "On-device transcription is unavailable. Listen is saving the private audio."
                : "Live transcription paused. Listen will retry from the audio archive."
            var addedTurns = false
            do {
                let worker = try await transcriber.value
                if !Task.isCancelled {
                    let turns = try await worker.transcribeAvailable()
                    addedTurns = !turns.isEmpty
                    if self.error == livePauseMessage { self.error = nil }
                }
            } catch {
                if !Task.isCancelled {
                    self.error = livePauseMessage
                }
            }
            if !Task.isCancelled && addedTurns { await refreshTranscript(document, store: store) }
        }
    }

    private func refreshTranscript(_ document: MeetingDocument, store: MeetingStore) async {
        let manifest = document.manifest
        guard let details = try? await store.details(for: manifest.meetingID, privacyMode: manifest.privacyMode),
              !Task.isCancelled else { return }
        updateTranscript(details, in: document)
    }

    private func updateTranscript(_ details: MeetingDetails, in document: MeetingDocument) {
        guard documents[details.manifest.meetingID] === document,
              details.manifest.revision >= document.transcriptRevision else { return }
        let previousLiveSequence = document.liveTranscriptSequence
        document.transcriptRevision = details.manifest.revision
        document.liveTranscriptSequence = details.liveTranscriptSequence
        if details.manifest.revision > document.manifest.revision {
            updateManifest(details.manifest, in: document)
        }
        if document.turns != details.turns {
            document.applyTurns(details.turns)
            if document.enhancing, document.canRestartEnhancement,
               document.manifest.endedAt != nil,
               details.liveTranscriptSequence == previousLiveSequence {
                document.restartEnhancementForTranscriptUpdate = true
                document.enhancementTask?.cancel()
            }
        }
    }

    private func refreshMeetings() async {
        guard let store else { return }
        meetingListRevision += 1
        let revision = meetingListRevision
        do {
            let listed = try await store.listMeetings()
            guard self.store === store, meetingListRevision == revision else { return }
            meetings = listed.map { manifest in
                if let current = documents[manifest.meetingID]?.manifest, current.revision > manifest.revision {
                    return current
                }
                return manifest
            }
        }
        catch {
            guard self.store === store, meetingListRevision == revision else { return }
            self.error = "The meeting list could not be read."
        }
    }

    private func updateManifest(_ manifest: MeetingManifest, in document: MeetingDocument) {
        let current = document.manifest
        guard documents[manifest.meetingID] === document, manifest.revision >= current.revision else { return }
        if current.endedAt != nil, manifest.endedAt == nil {
            guard activeID == manifest.meetingID, changingRecording, manifest.revision > current.revision else { return }
        }
        document.manifest = manifest
        if let index = meetings.firstIndex(where: { $0.meetingID == manifest.meetingID }) {
            meetings[index] = manifest
        }
    }

    private var isDictating: Bool {
        dictationState == .listening || dictationState == .transcribing
    }

    private func scheduleTriggers() {
        guard !isQuitting else { return }
        triggerRevision += 1
        let revision = triggerRevision
        triggerDeadline?.cancel()
        triggerDeadline = Task { [weak self] in
            guard let self, let engine else { return }
            let now = Date()
            let newPrompt = await engine.updateTriggers(events: calendar.events, callActive: detector?.isActive ?? false,
                                                        at: now)
            let handledCall = await engine.hasHandledCall
            guard !Task.isCancelled, revision == triggerRevision, !isQuitting, !isRecording else { return }
            prompt = newPrompt
            if !changingRecording { captureState = newPrompt == nil ? .idle : .armed }

            var deadlines = calendar.events.filter { !$0.isAllDay }.map { $0.startsAt.addingTimeInterval(-60) }
            if let newPrompt, newPrompt.event != nil { deadlines.append(newPrompt.expiresAt) }
            triggerDeadline = nil
            if let next = deadlines.filter({ $0 > now }).min() {
                triggerDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) } catch { return }
                    self?.scheduleTriggers()
                }
            }
            // A different calendar occurrence can prompt during a call we've already handled.
            if settings.autoStartOnCall, detector?.isActive == true, !handledCall, let newPrompt,
               canStartRecording, !isDictating {
                await startMeeting(from: newPrompt.event)
            }
        }
    }
}
