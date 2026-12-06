import CoreGraphics
import Foundation
import ListenCore
import ListenLocalANE
import Observation

@MainActor @Observable
final class SettingsDraft {
    var exportDraft = ""
    var assemblyKey = ""
    var openAIKey = ""
    var googleSecret = ""
    var googleLabel = ""
    var credentialMessage: String?
    var voiceprintMessage: String?
}

@MainActor @Observable
final class MeetingDocument {
    var manifest: MeetingManifest
    var titleDraft: String?
    var notes: String
    var turns: [TranscriptTurn]
    var screenshotURLs: [URL]
    var chat: [ChatMessage] = []
    var chatQuestion = ""
    var asking = false
    var enhancing = false
    var editingSpeaker = false
    var hasAudioArchive = false
    var reanalyzing = false
    var newPersonCluster: String?
    var newPersonName = ""
    var attendeeNames: [String] = []
    var clusterEmbeddings: [String: DiarizationResult.Embedding] = [:]
    @ObservationIgnored var transcriptRevision: Int
    @ObservationIgnored var liveTranscriptSequence = 0

    init(manifest: MeetingManifest, notes: String = "", turns: [TranscriptTurn] = [], screenshotURLs: [URL] = []) {
        self.manifest = manifest
        self.notes = notes
        self.turns = turns
        self.screenshotURLs = screenshotURLs
        transcriptRevision = manifest.revision
    }

    var transcript: String {
        turns.filter(\.isFinal).sorted { $0.startSec < $1.startSec }
            .map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
    }
}

@MainActor @Observable
final class AppModel {
    let settings: AppSettings
    let settingsDraft = SettingsDraft()
    let calendar: CalendarController
    var showTranscript = false
    var showChat = false
    private(set) var meetings: [MeetingManifest] = []
    private(set) var prompt: MeetingPrompt?
    private(set) var captureState: CaptureStateMachine.State = .idle
    var selectedID: MeetingID?
    let captureMode = CaptureMode.onlineSharedMic
    var privacyMode: Bool {
        didSet {
            if privacyMode, !oldValue, let dictation {
                Task { await dictation.privacyModeEnabled() }
            }
        }
    }
    var error: String?
    private(set) var exportError: String?
    private(set) var changingRecording = false
    private(set) var micLevel: Double = 0
    private(set) var systemLevel: Double = 0
    private(set) var recordingElapsedSec: Double = 0

    private(set) var manualShareOverride = false
    private(set) var screenShareDetected = false
    private(set) var screenshotAccess = false
    private(set) var screenshotError: String?
    private(set) var dictationState: DictationController.State = .idle
    private(set) var hotkeyError: String?
    private(set) var dictationAccessibility = false

    @ObservationIgnored private var screenshotMonitor: ScreenShareMonitor?
    private let hotkey = GlobalHotkeyManager()
    @ObservationIgnored private var dictationAudio: AudioEngineDictationCapturer?
    @ObservationIgnored private var dictation: DictationController?
    @ObservationIgnored private var dictationUpdates: Task<Void, Never>?
    @ObservationIgnored private var dictationCommand: Task<Void, Never>?
    @ObservationIgnored private var dictationParakeet: Task<FluidAudioParakeetProvider, any Error>?

    private(set) var people: [SpeakerProfile] = []
    private(set) var voiceSamples: [String: [VoiceEmbeddingSample]] = [:]
    private var voiceprints: VoiceprintStore?
    private var sweeper: AudioArchiveSweeper?
    private var speakerResolver: HybridSpeakerResolver?
    private let zoom = ZoomAccessibilityHintProvider()
    private var paths: StoragePaths?
    private var store: MeetingStore?
    private var engine: AudioCaptureEngine?
    private var documents: [MeetingID: MeetingDocument] = [:]
    private var activeID: MeetingID?
    @ObservationIgnored private var detector: CallDetector?
    @ObservationIgnored private var pipeline: Task<Void, Never>?
    @ObservationIgnored private var liveSpeakers: Task<Void, Never>?
    @ObservationIgnored private var recordingLevels: Task<Void, Never>?
    @ObservationIgnored private var transcriber: Task<ArchiveTranscriber, any Error>?
    @ObservationIgnored private var triggerDeadline: Task<Void, Never>?
    @ObservationIgnored private var retentionTask: Task<Void, Never>?
    @ObservationIgnored private var noteWrites: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var titleWrites: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var triggerRevision = 0

    init() {
        let settings = AppSettings()
        self.settings = settings
        calendar = CalendarController(settings: settings)
        privacyMode = settings.defaultPrivacy
    }

    var currentDocument: MeetingDocument? { selectedID.flatMap { documents[$0] } }
    var isRecording: Bool { activeID != nil }
    var recordingMeetingID: MeetingID? { captureState == .finalizing ? nil : activeID }
    var hasAssemblyAIKey: Bool { settings.hasAssemblyAIKey }
    var nextEvent: CalendarEvent? { calendar.events.first { !$0.isAllDay && $0.startsAt >= Date() } }

    private static let missingAssemblyAIKey = "Add an AssemblyAI key or choose Parakeet Ultra in Settings."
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

    func canControlScreenCapture(for document: MeetingDocument) -> Bool {
        recordingMeetingID == document.manifest.meetingID
    }

    func setManualShareOverride(_ enabled: Bool) {
        guard let screenshotMonitor else { return }
        manualShareOverride = enabled
        Task { await screenshotMonitor.setManualShareOverride(enabled) }
    }

    func requestScreenshotAccess() {
        screenshotAccess = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        if screenshotAccess { screenshotError = nil }
    }

    func refreshDictationAccessibility() {
        dictationAccessibility = PasteboardTextInserter.hasAccessibilityAccess
    }

    func configureDictationHotkey() {
        hotkeyError = nil
        guard settings.dictationHotkeyEnabled, dictation != nil else {
            hotkey.unregister()
            return
        }
        do {
            try hotkey.register(settings.dictationShortcut) { [weak self] down in
                self?.sendDictation(down ? .hotkeyPressed : .hotkeyReleased)
            }
        } catch {
            hotkeyError = "This shortcut is unavailable. Choose another shortcut."
        }
    }

    func sendDictation(_ action: DictationController.Action) {
        guard let dictation else { return }
        let previous = dictationCommand
        let mode = settings.dictationMode
        let privacy = privacyMode
        dictationCommand = Task {
            await previous?.value
            await dictation.handle(action, mode: mode, privacyMode: privacy)
        }
    }

    private func configureDictationStorage(_ paths: StoragePaths) async {
        if let dictationAudio {
            await dictationAudio.configureStorage(paths)
            return
        }
        let audio = AudioEngineDictationCapturer(paths: paths)
        let controller = DictationController(audio: audio, textInserter: PasteboardTextInserter(),
                                             isPrivacyEnabled: { [weak self] in
            await self?.privacyMode ?? true
        }) { [weak self] privacy in
            guard let self else { throw CancellationError() }
            return try await self.dictationDispatcher(privateSession: privacy)
        }
        dictationAudio = audio
        dictation = controller
        dictationUpdates = Task { [weak self, states = controller.states] in
            for await state in states {
                guard let self else { return }
                dictationState = state
                refreshDictationAccessibility()
            }
        }
        refreshDictationAccessibility()
        configureDictationHotkey()
    }

    private func dictationDispatcher(privateSession: Bool) async throws -> STTDispatcher {
        if privateSession || privacyMode || settings.speechEngine == .parakeet {
            if dictationParakeet == nil {
                dictationParakeet = Task { try await FluidAudioParakeetProvider(diarizeChunks: false) }
            }
            do {
                guard let provider = try await dictationParakeet?.value else { throw CancellationError() }
                return STTDispatcher(provider: provider)
            } catch {
                dictationParakeet = nil
                throw error
            }
        }
        guard let key = try settings.assemblyAIKey(),
              !key.isEmpty else { throw DictationController.ConfigurationError.missingSpeechCredential }
        return STTDispatcher(provider: AssemblyAIProvider(apiKey: key))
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
            await setStorage(initial)
        } catch {
            self.error = "Listen could not open its meeting storage."
        }
        let detector = CallDetector { [weak self] _ in self?.scheduleTriggers() }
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

    func validateExport(_ value: String) {
        do {
            _ = try validatedExport(value)
            exportError = nil
        } catch {
            exportError = exportMessage(error)
        }
    }

    func changeExport(_ value: String) async {
        guard !isRecording, !changingRecording else { return }
        do {
            let updated = try validatedExport(value)
            changingRecording = true
            defer { changingRecording = false }
            for document in documents.values { await persistNotes(document) }
            await setStorage(updated)
            settings.exportFolder = updated.exportRoot.path
            if settingsDraft.exportDraft == value {
                settingsDraft.exportDraft = settings.exportFolder
            }
            exportError = nil
            scheduleTriggers()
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
        return "Choose a valid, accessible export folder."
    }

    private func setStorage(_ paths: StoragePaths) async {
        self.paths = paths
        let store = MeetingStore(paths: paths)
        self.store = store
        if let engine { await engine.configureStorage(paths) }
        else { engine = AudioCaptureEngine(paths: paths) }
        await configureDictationStorage(paths)
        voiceprints = nil
        sweeper = nil
        speakerResolver = nil
        people = []
        voiceSamples = [:]
        do {
            let voiceprints = try VoiceprintStore(paths: paths)
            self.voiceprints = voiceprints
            sweeper = AudioArchiveSweeper(paths: paths, store: voiceprints)
            speakerResolver = HybridSpeakerResolver(diarizer: FluidAudioDiarizer(), voiceprints: voiceprints,
                                                    meetings: store, zoom: zoom)
            try await reloadPeople()
        } catch {
            settingsDraft.voiceprintMessage = "The voiceprint store could not be opened."
        }
        documents.removeAll()
        meetings.removeAll()
        selectedID = nil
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

    func select(_ id: MeetingID?) async {
        selectedID = id
        guard let id else { return }
        if let document = documents[id] {
            refreshAudioArchive(for: document)
            return
        }
        guard let store,
              let manifest = meetings.first(where: { $0.meetingID == id }) else { return }
        do {
            guard let details = try await store.details(for: id, privacyMode: manifest.privacyMode) else { return }
            guard self.store === store else { return }
            let document = documents[id] ?? MeetingDocument(manifest: details.manifest, notes: details.notes,
                turns: details.turns, screenshotURLs: details.screenshotURLs)
            documents[id] = document
            refreshAudioArchive(for: document)
        } catch {
            self.error = "The meeting could not be opened."
        }
    }

    func start(privacy: Bool) async {
        guard !changingRecording, !isRecording, let paths, let store, let engine else { return }
        changingRecording = true
        defer { changingRecording = false }
        error = nil
        let now = Date()
        let event = prompt?.event ?? calendar.events.first { !$0.isAllDay && $0.startsAt <= now && $0.endsAt > now }
        let title = event?.title ?? "Meeting · \(now.formatted(date: .omitted, time: .shortened))"
        let mode = captureMode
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
        let engineID = local ? "fluidaudio-parakeet-ultra" : "assemblyai-stt-3-7"
        do {
            let manifest = try await store.startMeeting(title: title, captureMode: mode,
                sttEngine: engineID, privacyMode: privacy, titleSource: event == nil ? .placeholder : .calendar)
            let id = manifest.meetingID
            do { try await engine.start(id: id, mode: mode) }
            catch {
                _ = try? await store.finalizeMeeting(id, status: .failed)
                await refreshMeetings()
                throw error
            }
            let document = MeetingDocument(manifest: manifest)
            document.attendeeNames = event?.attendeeNames ?? []
            activeID = id
            documents[id] = document
            selectedID = id
            showTranscript = true
            prompt = nil
            privacyMode = privacy
            captureState = await engine.machine.state
            startRecordingLevels(for: id, engine: engine)
            await startScreenshots(for: document, store: store)
            await refreshMeetings()
            transcriber = Task {
                let provider: any STTProvider
                if let key { provider = AssemblyAIProvider(apiKey: key) }
                else { provider = try await FluidAudioParakeetProvider(diarizeChunks: false) }
                return ArchiveTranscriber(paths: paths, meeting: manifest,
                                          dispatcher: STTDispatcher(provider: provider), store: store)
            }
            pipeline = Task { [weak self] in
                await self?.transcribeWhileRecording(document, engine: engine)
            }
            startLiveSpeakers(for: document, paths: paths)
        } catch AudioCaptureError.microphoneDenied {
            self.error = "Allow microphone access in System Settings to record."
        } catch {
            self.error = "Recording could not start. Check the microphone and storage folder."
        }
    }

    private func startRecordingLevels(for id: MeetingID, engine: AudioCaptureEngine) {
        recordingLevels = Task { [weak self] in
            while !Task.isCancelled {
                let levels = await engine.takeRecordingLevels(for: id)
                guard !Task.isCancelled, let self, self.recordingMeetingID == id else { return }
                guard let levels else {
                    self.micLevel = 0
                    self.systemLevel = 0
                    return
                }
                self.micLevel = levels.mic
                self.systemLevel = levels.system
                let elapsed = levels.elapsed.components
                self.recordingElapsedSec = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                do { try await Task.sleep(for: .milliseconds(67)) } catch { return }
            }
        }
    }

    private func startScreenshots(for document: MeetingDocument, store: MeetingStore) async {
        let id = document.manifest.meetingID
        manualShareOverride = false
        screenShareDetected = false
        screenshotAccess = CGPreflightScreenCaptureAccess()
        screenshotError = nil
        let monitor = ScreenShareMonitor(meetingID: id, store: store, interval: settings.screenshotInterval,
                                         threshold: settings.screenshotThreshold)
        screenshotMonitor = monitor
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
        guard recordingMeetingID == meetingID else { return }
        screenShareDetected = detected
    }

    private func refreshScreenshots(for document: MeetingDocument, store: MeetingStore) async {
        let manifest = document.manifest
        guard let details = try? await store.details(for: manifest.meetingID, privacyMode: manifest.privacyMode)
        else { return }
        document.screenshotURLs = details.screenshotURLs
        if activeID == manifest.meetingID {
            screenshotAccess = true
            screenshotError = nil
        }
    }

    private func reportScreenshotError(_ error: any Error, meetingID: MeetingID) {
        guard activeID == meetingID, captureState != .finalizing else { return }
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
        guard !changingRecording, let id = activeID, let document = documents[id], let engine, let store else { return }
        changingRecording = true
        captureState = .finalizing
        recordingLevels?.cancel()
        recordingLevels = nil
        micLevel = 0
        systemLevel = 0
        recordingElapsedSec = 0
        defer {
            pipeline = nil
            transcriber = nil
            activeID = nil
            captureState = .idle
            changingRecording = false
            scheduleTriggers()
        }
        pipeline?.cancel()
        liveSpeakers?.cancel()
        let monitor = screenshotMonitor
        screenshotMonitor = nil
        manualShareOverride = false
        screenShareDetected = false
        screenshotError = nil
        async let stoppedScreenshots: Void = monitor?.stop() ?? ()
        let stoppedAt = Date()
        let captureMode = document.manifest.captureMode
        let zoom = self.zoom
        async let zoomHints: [String] = captureMode == .offlineRoom ? [] : zoom.hints()
        var status: MeetingStatus = .final
        do { status = try await engine.stop() }
        catch {
            status = .failed
            self.error = "Audio capture stopped unexpectedly. Listen saved the available audio."
        }
        if let sweeper {
            do {
                try await sweeper.registerExistingArchive(meetingID: id, retention: settings.retention, createdAt: stoppedAt)
            } catch {
                self.error = "Listen could not register the raw audio archive."
            }
        }
        await stoppedScreenshots
        await pipeline?.value
        await liveSpeakers?.value
        liveSpeakers = nil
        do {
            if let transcriber {
                let worker = try await transcriber.value
                _ = try await worker.transcribeAvailable(final: true)
            }
        } catch {
            status = .failed
            self.error = "Transcription could not finish. The available audio and notes were kept."
        }
        let hints = await zoomHints
        await resolveSpeakers(in: document, zoomHints: hints)
        let pendingTitle = titleWrites.removeValue(forKey: id)
        pendingTitle?.cancel()
        await pendingTitle?.value
        await persistTitle(document, submitting: true)
        noteWrites.removeValue(forKey: id)?.cancel()
        do {
            updateManifest(try await store.finalizeMeeting(id, notes: document.notes, status: status), in: document)
            await refreshTranscript(document, store: store)
            refreshAudioArchive(for: document)
            await applyAutomaticTitle(to: document, store: store)
        } catch {
            self.error = "The meeting could not be finalized."
        }
        await refreshMeetings()
    }

    func dismissPrompt() async {
        await engine?.dismissPrompt()
        prompt = nil
        captureState = .idle
        scheduleTriggers()
    }

    func canEditTitle(for document: MeetingDocument) -> Bool {
        captureState != .finalizing || activeID != document.manifest.meetingID
    }

    func editTitle(_ title: String, in document: MeetingDocument) {
        guard canEditTitle(for: document) else { return }
        document.titleDraft = title
        scheduleTitleSave(document, submitting: false)
    }

    func submitTitle(for id: MeetingID) {
        guard let document = documents[id], canEditTitle(for: document), document.titleDraft != nil else { return }
        scheduleTitleSave(document, submitting: true)
    }

    private func scheduleTitleSave(_ document: MeetingDocument, submitting: Bool) {
        let id = document.manifest.meetingID
        let previous = titleWrites[id]
        previous?.cancel()
        titleWrites[id] = Task { [weak self] in
            await previous?.value
            if !submitting {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.persistTitle(document, submitting: submitting)
            if !Task.isCancelled { self.titleWrites.removeValue(forKey: id) }
        }
    }

    private func persistTitle(_ document: MeetingDocument, submitting: Bool) async {
        let manifest = document.manifest
        guard let title = document.titleDraft, documents[manifest.meetingID] === document, let store else { return }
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
        guard document.titleDraft == nil, manifest.titleSource == .placeholder else { return }
        let dispatcher = !manifest.privacyMode && settings.notesEngine != .local ? (try? llm()) : nil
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
        document.notes = notes
        let id = document.manifest.meetingID
        noteWrites[id]?.cancel()
        noteWrites[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.noteWrites.removeValue(forKey: id)
            await self?.persistNotes(document)
        }
    }

    func aiBlocked(for document: MeetingDocument) -> Bool {
        document.manifest.privacyMode && settings.notesEngine != .local
    }

    func enhance(_ document: MeetingDocument) async {
        guard !document.enhancing, !aiBlocked(for: document) else { return }
        let original = document.notes
        document.enhancing = true
        defer { document.enhancing = false }
        do {
            let updated = try await llm().enhanceNotes(
                rawNotes: original, transcript: document.transcript, title: document.manifest.title,
                privacyMode: document.manifest.privacyMode
            )
            if document.notes == original {
                document.notes = updated
                await persistNotes(document)
            } else {
                error = "Notes changed during enhancement. Run it again to include your edits."
            }
        } catch {
            self.error = aiFailure(error)
        }
    }

    func ask(_ question: String, in document: MeetingDocument) async {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !document.asking, !aiBlocked(for: document) else { return }
        document.asking = true
        defer { document.asking = false }
        do {
            let answer = try await llm().chat(question: question, history: document.chat,
                                              transcript: document.transcript, notes: document.notes,
                                              privacyMode: document.manifest.privacyMode)
            document.chat += [ChatMessage(role: .user, content: question),
                              ChatMessage(role: .assistant, content: answer)]
        } catch {
            self.error = aiFailure(error)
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
            if let currentDocument { refreshAudioArchive(for: currentDocument) }
        }
        catch { self.error = "Listen could not remove an expired audio archive." }
    }

    private func refreshAudioArchive(for document: MeetingDocument) {
        guard document.manifest.endedAt != nil, let paths,
              let tracks = try? paths.archiveTracks(for: document.manifest.meetingID) else {
            document.hasAudioArchive = false
            return
        }
        document.hasAudioArchive = !tracks.isEmpty
    }

    func canReanalyzeSpeakers(for document: MeetingDocument) -> Bool {
        document.manifest.endedAt != nil && !isRecording && canLabelSpeakers && document.hasAudioArchive
    }

    func reanalyzeSpeakers(for document: MeetingDocument) async {
        guard canReanalyzeSpeakers(for: document), !document.reanalyzing, !document.editingSpeaker else { return }
        document.reanalyzing = true
        defer {
            document.reanalyzing = false
            refreshAudioArchive(for: document)
        }
        await resolveSpeakers(in: document, zoomHints: [], requiresArchive: true)
    }

    private func resolveSpeakers(in document: MeetingDocument, zoomHints: [String],
                                 requiresArchive: Bool = false) async {
        guard let speakerResolver, let paths else { return }
        let manifest = document.manifest
        do {
            let tracks = try paths.archiveTracks(for: manifest.meetingID)
            if requiresArchive {
                document.hasAudioArchive = !tracks.isEmpty
                guard document.hasAudioArchive else { return }
            }
            guard let result = try await speakerResolver.resolveAndApply(to: manifest.meetingID,
                privacyMode: manifest.privacyMode, tracks: tracks, attendeeHints: document.attendeeNames, zoomHints: zoomHints,
                threshold: settings.voiceprintMatchThreshold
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

    private func startLiveSpeakers(for document: MeetingDocument, paths: StoragePaths) {
        guard let speakerResolver else { return }
        let manifest = document.manifest
        let zoomHints: [String]? = manifest.captureMode == .offlineRoom ? [] : nil
        liveSpeakers = Task { [weak self, weak document] in
            var lastSequence = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, let document, self.recordingMeetingID == manifest.meetingID else { return }
                guard document.liveTranscriptSequence > lastSequence else { continue }
                // A live pass is opportunistic. The closed archive is analyzed at Stop.
                guard let result = try? await speakerResolver.resolveLiveAndApply(to: manifest.meetingID,
                    privacyMode: manifest.privacyMode, paths: paths, attendeeHints: document.attendeeNames,
                    zoomHints: zoomHints, threshold: self.settings.voiceprintMatchThreshold),
                    !Task.isCancelled, self.recordingMeetingID == manifest.meetingID,
                    self.documents[manifest.meetingID] === document else { continue }
                let isCurrent = result.analyzedSequence == result.meeting.liveTranscriptSequence
                    && result.meeting.manifest.revision >= document.transcriptRevision
                self.updateTranscript(result.meeting, in: document)
                guard isCurrent else { continue }
                if !result.resolution.clusterEmbeddings.isEmpty {
                    document.clusterEmbeddings.merge(result.resolution.clusterEmbeddings) { _, updated in updated }
                }
                if result.resolution.failedTracks.isEmpty && result.resolution.skippedTracks.isEmpty {
                    lastSequence = result.analyzedSequence
                }
            }
        }
    }

    func labelSpeaker(_ cluster: String, in document: MeetingDocument, person: SpeakerProfile? = nil,
                      newName: String? = nil) async {
        guard !document.editingSpeaker, !document.reanalyzing,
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
            document.newPersonCluster = nil
            try await reloadPeople()
            await refreshMeetings()

            // Reopened meetings can recover an embedding while the local archive still exists.
            if document.clusterEmbeddings[cluster] == nil, manifest.endedAt != nil,
               let track = current.turns.first(where: { $0.speakerGroup == cluster })?.track,
               cluster.hasPrefix("\(track.rawValue):cluster:"), let paths,
               let url = try paths.archiveTracks(for: manifest.meetingID)[track] {
                do {
                    let resolution = try await speakerResolver.resolve(mode: manifest.captureMode, tracks: [track: url],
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

    func deleteProfile(_ profile: SpeakerProfile) async {
        do {
            try await voiceprints?.deleteProfile(id: profile.id)
            try await reloadPeople()
            settingsDraft.voiceprintMessage = nil
        } catch {
            settingsDraft.voiceprintMessage = "The profile could not be deleted."
        }
    }

    func deleteSample(_ sample: VoiceEmbeddingSample) async {
        do {
            try await voiceprints?.deleteSample(id: sample.id)
            try await reloadPeople()
            settingsDraft.voiceprintMessage = nil
        } catch {
            settingsDraft.voiceprintMessage = "The voice sample could not be deleted."
        }
    }

    private func reloadPeople() async throws {
        guard let voiceprints else { return }
        let profiles = try await voiceprints.listProfiles()
        var samples: [String: [VoiceEmbeddingSample]] = [:]
        for profile in profiles { samples[profile.id] = try await voiceprints.listSamples(profileID: profile.id) }
        guard self.voiceprints === voiceprints else { return }
        people = profiles
        voiceSamples = samples
    }

    private func persistNotes(_ document: MeetingDocument) async {
        let manifest = document.manifest
        guard documents[manifest.meetingID] === document, let store else { return }
        do {
            let updated = try await store.saveNotes(document.notes, for: manifest.meetingID,
                                                    privacyMode: manifest.privacyMode)
            updateManifest(updated, in: document)
        } catch {
            self.error = "The notes could not be saved."
        }
    }

    private func llm() throws -> LLMDispatcher {
        switch settings.notesEngine {
        case .local:
            return LLMDispatcher(provider: LocalNotesOnlyProvider())
        case .codex:
            let path = (settings.codexPath as NSString).expandingTildeInPath
            let configured = path.isEmpty ? nil : URL(fileURLWithPath: path)
            return LLMDispatcher(provider: CodexCLIProvider(executable: configured))
        case .compatible:
            guard let endpoint = URL(string: settings.compatibleEndpoint),
                  let key = try settings.secret("openai-compatible") ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
                  !key.isEmpty, !settings.compatibleModel.isEmpty else {
                throw AppError.configureCompatibleEngine
            }
            return LLMDispatcher(provider: OpenAICompatibleLLMProvider(apiKey: key, model: settings.compatibleModel,
                                                                       endpoint: endpoint))
        }
    }

    private enum AppError: Error { case configureCompatibleEngine }

    private func aiFailure(_ error: any Error) -> String {
        if error is PrivacyModeBlockedError { return "Cloud AI is blocked for this private meeting." }
        if error is AppError { return "Set the API endpoint, model and key in Settings." }
        if let error = error as? LLMError {
            switch error {
            case .executableNotFound: return "Set the Codex executable path in Settings."
            case .localChatUnavailable: return "Transcript chat requires an AI engine."
            case .insecureEndpoint: return "The API endpoint requires HTTPS."
            case .processTimedOut: return "The Codex request timed out."
            case .processOutputLimit: return "The Codex response exceeded the output limit."
            default: break
            }
        }
        return "The AI request could not finish. Check the engine configuration and sign-in."
    }

    private func transcribeWhileRecording(_ document: MeetingDocument, engine: AudioCaptureEngine) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(8)) } catch { break }
            let machine = await engine.machine
            guard !Task.isCancelled else { break }
            if machine.completion == .failed {
                Task { [weak self] in await self?.stop() }
                break
            }
            captureState = machine.state
            do {
                if let worker = try await transcriber?.value, !Task.isCancelled {
                    _ = try await worker.transcribeAvailable()
                }
            } catch {
                if !Task.isCancelled { self.error = "Live transcription paused. Listen will retry from the audio archive." }
            }
            if !Task.isCancelled, let store { await refreshTranscript(document, store: store) }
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
        document.transcriptRevision = details.manifest.revision
        document.liveTranscriptSequence = details.liveTranscriptSequence
        if details.manifest.revision > document.manifest.revision {
            updateManifest(details.manifest, in: document)
        }
        if document.turns != details.turns { document.turns = details.turns }
    }

    private func refreshMeetings() async {
        guard let store else { return }
        do {
            let listed = try await store.listMeetings()
            guard self.store === store else { return }
            meetings = listed.map { manifest in
                if let current = documents[manifest.meetingID]?.manifest, current.revision > manifest.revision {
                    return current
                }
                return manifest
            }
        }
        catch { self.error = "The meeting list could not be read." }
    }

    private func updateManifest(_ manifest: MeetingManifest, in document: MeetingDocument) {
        let current = document.manifest
        guard documents[manifest.meetingID] === document, manifest.revision >= current.revision,
              current.endedAt == nil || manifest.endedAt != nil else { return }
        document.manifest = manifest
        if let index = meetings.firstIndex(where: { $0.meetingID == manifest.meetingID }) {
            meetings[index] = manifest
        }
    }

    private func scheduleTriggers() {
        triggerRevision += 1
        let revision = triggerRevision
        triggerDeadline?.cancel()
        triggerDeadline = Task { [weak self] in
            guard let self, let engine else { return }
            let now = Date()
            let newPrompt = await engine.updateTriggers(events: calendar.events, callActive: detector?.isActive ?? false,
                                                        at: now)
            guard !Task.isCancelled, revision == triggerRevision, !isRecording else { return }
            prompt = newPrompt
            if !changingRecording { captureState = newPrompt == nil ? .idle : .armed }
            let lead = calendar.events.filter { !$0.isAllDay }.map { $0.startsAt.addingTimeInterval(-60) }
            let deadlines = lead + [newPrompt?.expiresAt].compactMap { $0 }
            guard let next = deadlines.filter({ $0 > now }).min() else { return }
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) } catch { return }
            scheduleTriggers()
        }
    }
}
