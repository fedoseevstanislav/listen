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
}

@MainActor @Observable
final class MeetingDocument {
    var manifest: MeetingManifest
    var notes: String
    var turns: [TranscriptTurn]
    var chat: [ChatMessage] = []
    var chatQuestion = ""
    var asking = false
    var enhancing = false

    init(manifest: MeetingManifest, notes: String = "", turns: [TranscriptTurn] = []) {
        self.manifest = manifest
        self.notes = notes
        self.turns = turns
    }

    var transcript: String {
        turns.sorted { $0.startSec < $1.startSec }.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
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
    var captureMode = CaptureMode.onlineSolo
    var privacyMode: Bool
    var error: String?
    private(set) var exportError: String?
    private(set) var changingRecording = false

    private var paths: StoragePaths?
    private var store: MeetingStore?
    private var engine: AudioCaptureEngine?
    private var documents: [MeetingID: MeetingDocument] = [:]
    private var activeID: MeetingID?
    @ObservationIgnored private var detector: CallDetector?
    @ObservationIgnored private var pipeline: Task<Void, Never>?
    @ObservationIgnored private var transcriber: Task<ArchiveTranscriber, any Error>?
    @ObservationIgnored private var triggerDeadline: Task<Void, Never>?
    @ObservationIgnored private var retentionTask: Task<Void, Never>?
    @ObservationIgnored private var noteWrites: [MeetingID: Task<Void, Never>] = [:]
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
    var nextEvent: CalendarEvent? { calendar.events.first { !$0.isAllDay && $0.startsAt >= Date() } }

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
            await setStorage(initial)
        } catch {
            self.error = "Listen could not open its meeting storage."
        }
        let detector = CallDetector { [weak self] _ in self?.scheduleTriggers() }
        self.detector = detector
        do { try detector.start() } catch { self.error = "Microphone activity monitoring is unavailable." }
        calendar.start { [weak self] in self?.scheduleTriggers() }
        retentionTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.applyRetention()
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
            exportError = nil
            scheduleTriggers()
            await applyRetention()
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
        documents.removeAll()
        meetings.removeAll()
        selectedID = nil
        do { try await store.recoverInterruptedMeetings() }
        catch { self.error = "An interrupted meeting could not be recovered." }
        await refreshMeetings()
    }

    func select(_ id: MeetingID?) async {
        selectedID = id
        guard let id, documents[id] == nil, let store,
              let manifest = meetings.first(where: { $0.meetingID == id }) else { return }
        do {
            guard let details = try await store.details(for: id, privacyMode: manifest.privacyMode) else { return }
            guard self.store === store else { return }
            documents[id] = MeetingDocument(manifest: details.manifest, notes: details.notes, turns: details.turns)
        } catch {
            self.error = "The meeting could not be opened."
        }
    }

    func start(privacy: Bool) async {
        guard !changingRecording, !isRecording, let paths, let store, let engine else { return }
        changingRecording = true
        defer { changingRecording = false }
        error = nil
        let title = prompt?.event?.title ?? Date().formatted(date: .abbreviated, time: .shortened)
        let mode = captureMode
        let local = privacy || settings.speechEngine == .parakeet
        let key: String?
        do {
            key = local ? nil : try settings.secret("assemblyai") ?? ProcessInfo.processInfo.environment["ASSEMBLYAI_API_KEY"]
        } catch {
            self.error = "The AssemblyAI credential could not be read from Keychain."
            return
        }
        if !local, key?.isEmpty != false {
            self.error = "Add an AssemblyAI key or choose Parakeet Ultra in Settings."
            return
        }
        let engineID = local ? "fluidaudio-parakeet-ultra" : "assemblyai-stt-3-7"
        do {
            let manifest = try await store.startMeeting(title: title, captureMode: mode,
                                                        sttEngine: engineID, privacyMode: privacy)
            let id = manifest.meetingID
            do { try await engine.start(id: id, mode: mode) }
            catch {
                _ = try? await store.finalizeMeeting(id, status: .failed)
                await refreshMeetings()
                throw error
            }
            let document = MeetingDocument(manifest: manifest)
            activeID = id
            documents[id] = document
            selectedID = id
            prompt = nil
            privacyMode = privacy
            captureState = await engine.machine.state
            await refreshMeetings()
            transcriber = Task {
                let provider: any STTProvider
                if let key { provider = AssemblyAIProvider(apiKey: key) }
                else { provider = try await FluidAudioParakeetProvider() }
                return ArchiveTranscriber(paths: paths, meeting: manifest,
                                          dispatcher: STTDispatcher(provider: provider), store: store)
            }
            pipeline = Task { [weak self] in
                await self?.transcribeWhileRecording(document, engine: engine)
            }
        } catch AudioCaptureError.microphoneDenied {
            self.error = "Allow microphone access in System Settings to record."
        } catch {
            self.error = "Recording could not start. Check the microphone and storage folder."
        }
    }

    func stop() async {
        guard !changingRecording, let id = activeID, let document = documents[id], let engine, let store else { return }
        changingRecording = true
        captureState = .finalizing
        defer {
            pipeline = nil
            transcriber = nil
            activeID = nil
            captureState = .idle
            changingRecording = false
            scheduleTriggers()
        }
        pipeline?.cancel()
        var status: MeetingStatus = .final
        do { status = try await engine.stop() }
        catch {
            status = .failed
            self.error = "Audio capture stopped unexpectedly. Listen saved the available audio."
        }
        await pipeline?.value
        do {
            if let transcriber {
                let worker = try await transcriber.value
                _ = try await worker.transcribeAvailable(final: true)
            }
        } catch {
            status = .failed
            self.error = "Transcription could not finish. The available audio and notes were kept."
        }
        noteWrites.removeValue(forKey: id)?.cancel()
        do {
            document.manifest = try await store.finalizeMeeting(id, notes: document.notes, status: status)
            await refreshTranscript(document, store: store)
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

    func applyRetention() async {
        guard let seconds = settings.retention.seconds, let store else { return }
        do { try await store.purgeAudio(olderThan: Date().addingTimeInterval(-seconds)) }
        catch { self.error = "Listen could not remove an expired audio archive." }
    }

    private func persistNotes(_ document: MeetingDocument) async {
        let manifest = document.manifest
        guard documents[manifest.meetingID] === document, let store else { return }
        do {
            document.manifest = try await store.saveNotes(document.notes, for: manifest.meetingID,
                                                          privacyMode: manifest.privacyMode)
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
                    let turns = try await worker.transcribeAvailable()
                    if !turns.isEmpty, let store { await refreshTranscript(document, store: store) }
                }
            } catch {
                if !Task.isCancelled { self.error = "Live transcription paused. Listen will retry from the audio archive." }
            }
        }
    }

    private func refreshTranscript(_ document: MeetingDocument, store: MeetingStore) async {
        let manifest = document.manifest
        if let details = try? await store.details(for: manifest.meetingID, privacyMode: manifest.privacyMode) {
            document.turns = details.turns
        }
    }

    private func refreshMeetings() async {
        guard let store else { return }
        do { meetings = try await store.listMeetings() }
        catch { self.error = "The meeting list could not be read." }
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
