@preconcurrency import AVFoundation
import Darwin
import Foundation

public enum DictationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case toggle = "Press to Toggle"
    case pushToTalk = "Hold to Dictate"
    case smart = "smart"

    public var id: Self { self }
    public var displayName: String {
        switch self {
        case .toggle: "Press to Start / Stop"
        case .pushToTalk: rawValue
        case .smart: "Smart (Hold or Tap)"
        }
    }
}

public struct DictationRecording: Sendable {
    public let wavURL: URL
    public let hasSpeech: Bool

    public init(wavURL: URL, hasSpeech: Bool) {
        self.wavURL = wavURL
        self.hasSpeech = hasSpeech
    }

    fileprivate static func remove(_ url: URL) throws {
        while unlink(url.path) != 0 {
            if errno == EINTR { continue }
            if errno == ENOENT { return }
            throw DurableFile.error()
        }
    }
}

public protocol DictationAudioCapturer: Sendable {
    func start() async throws
    /// Transfers ownership of the temporary WAV to the caller on success.
    func stop() async throws -> DictationRecording
}

public actor AudioEngineDictationCapturer: DictationAudioCapturer {
    private var paths: StoragePaths
    private var microphone: MicrophoneSource?
    private var drain: AudioArchiveDrain?
    private var wavURL: URL?
    private var starting = false
    private var meter = AudioMeterLevel(decay: 0.0, peakWeight: 0.15)

    public init(paths: StoragePaths) { self.paths = paths }

    public func configureStorage(_ paths: StoragePaths) { self.paths = paths }

    public func start() async throws {
        try await start(temporaryWAV: nil)
    }

    /// Records from the microphone into a temporary file owned by the caller.
    public func startVoiceSample(at url: URL) async throws {
        try await start(temporaryWAV: url)
    }

    private func start(temporaryWAV: URL?) async throws {
        guard !starting, drain == nil else { throw AudioCaptureError.alreadyRecording }
        starting = true
        defer { starting = false }
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw AudioCaptureError.microphoneDenied }
        try Task.checkCancellation()
        let source = try MicrophoneSource()
        let url: URL
        if let temporaryWAV {
            // Validate the caller's destination against the current export folder before opening it.
            _ = try StoragePaths(exportRoot: paths.exportRoot, privateRoot: temporaryWAV)
            url = temporaryWAV
        } else {
            let directory = try paths.validatedDirectory(paths.dictationTempDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            url = try paths.validatedDirectory(directory.appendingPathComponent("\(UUID().uuidString).wav"))
        }
        let writer = try WavChunkWriter(url: url)
        do {
            try source.start()
        } catch {
            try? writer.close()
            try DictationRecording.remove(url)
            throw error
        }
        meter = AudioMeterLevel(decay: 0.0, peakWeight: 0.15)
        microphone = source
        wavURL = url
        drain = AudioArchiveDrain(micWriter: writer, micFeed: source.feed, detectSpeech: temporaryWAV == nil)
    }

    public func takeLevel() async -> Double {
        guard let microphone else { return 0 }
        return meter.update(from: microphone.feed)
    }

    public func stop() throws -> DictationRecording {
        guard let drain, let wavURL else { throw AudioCaptureError.microphoneStopped }
        // Releasing the microphone removes its tap before draining the final samples.
        microphone = nil
        self.drain = nil
        self.wavURL = nil
        do {
            let hasSpeech = try drain.stop()
            return DictationRecording(wavURL: wavURL, hasSpeech: hasSpeech)
        } catch {
            try DictationRecording.remove(wavURL)
            throw error
        }
    }
}

public actor DictationController {
    public enum State: Equatable, Sendable {
        case idle, listening, transcribing, error(String)
    }

    public enum Action: Equatable, Sendable {
        case hotkeyPressed, hotkeyReleased, chordCancel, escapeCancel, menuToggle
    }

    public enum ConfigurationError: Error, Sendable {
        case missingSpeechCredential
        case privateModelsUnavailable
    }

    public nonisolated let states: AsyncStream<State>
    private let updates: AsyncStream<State>.Continuation
    public private(set) var state: State = .idle {
        didSet {
            if state == .idle { privacyLatched = false }
            updates.yield(state)
        }
    }

    private let audio: any DictationAudioCapturer
    private let textInserter: any TextInserting
    private let dispatcher: @Sendable (Bool) async throws -> STTDispatcher
    private let isPrivacyEnabled: @Sendable () async -> Bool
    private let smartTapThresholdSec: TimeInterval
    private let monotonicClock: @Sendable () -> TimeInterval
    private let dictionary: @Sendable () async -> PersonalDictionary
    private let cleanFillers: @Sendable () async -> Bool
    private let polishText: (@Sendable (String, [String], Bool) async -> String)?
    private let onListening: @Sendable (Bool) async -> Void
    private var mode: DictationMode = .toggle
    private var smartPressedAt: TimeInterval?
    private var privacyLatched = false
    private var transcribingCloud = false
    private var startup: Task<Void, any Error>?
    private var completion: Task<Void, Never>?
    private var startedFromHotkey = false
    private var cancellingHotkey = false

    public init(audio: any DictationAudioCapturer, textInserter: any TextInserting,
                isPrivacyEnabled: @escaping @Sendable () async -> Bool = { false },
                smartTapThresholdSec: TimeInterval = 0.35,
                monotonicClock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                dictionary: @escaping @Sendable () async -> PersonalDictionary = { PersonalDictionary() },
                cleanFillers: @escaping @Sendable () async -> Bool = { false },
                polishText: (@Sendable (_ text: String, _ vocabulary: [String], _ privacyMode: Bool) async -> String)? = nil,
                onListening: @escaping @Sendable (Bool) async -> Void = { _ in },
                dispatcher: @escaping @Sendable (Bool) async throws -> STTDispatcher) {
        self.audio = audio
        self.textInserter = textInserter
        self.dispatcher = dispatcher
        self.isPrivacyEnabled = isPrivacyEnabled
        self.smartTapThresholdSec = smartTapThresholdSec
        self.monotonicClock = monotonicClock
        self.dictionary = dictionary
        self.cleanFillers = cleanFillers
        self.polishText = polishText
        self.onListening = onListening
        let stream = AsyncStream<State>.makeStream(bufferingPolicy: .bufferingNewest(1))
        states = stream.stream
        updates = stream.continuation
    }

    deinit { updates.finish() }

    public func handle(_ action: Action, mode: DictationMode = .toggle, privacyMode: Bool,
                       timestamp: TimeInterval? = nil) async {
        guard !cancellingHotkey else { return }
        switch (state, action) {
        case (.idle, .hotkeyPressed), (.error, .hotkeyPressed),
             (.idle, .menuToggle), (.error, .menuToggle):
            startedFromHotkey = action == .hotkeyPressed
            smartPressedAt = startedFromHotkey && mode == .smart ? timestamp ?? monotonicClock() : nil
            begin(mode: startedFromHotkey ? mode : .toggle, privacyMode: privacyMode)
            await onListening(privacyLatched)
        case (.listening, .hotkeyReleased):
            if let pressedAt = smartPressedAt {
                smartPressedAt = nil
                if (timestamp ?? monotonicClock()) >= pressedAt + smartTapThresholdSec {
                    finish(privacyMode: privacyMode)
                }
            } else if self.mode == .pushToTalk {
                finish(privacyMode: privacyMode)
            }
        case (.listening, .hotkeyPressed) where self.mode == .toggle:
            finish(privacyMode: privacyMode)
        case (.listening, .hotkeyPressed) where self.mode == .smart && smartPressedAt == nil:
            finish(privacyMode: privacyMode)
        case (.listening, .menuToggle):
            finish(privacyMode: privacyMode)
        case (.listening, .escapeCancel):
            await cancelActiveRecording()
        case (_, .chordCancel):
            await cancelHotkeySession()
        default:
            break
        }
    }

    public func cancelHotkeySession() async {
        guard startedFromHotkey, !cancellingHotkey else { return }
        if state == .listening {
            await cancelActiveRecording()
        } else if let completion {
            cancellingHotkey = true
            defer { cancellingHotkey = false }
            completion.cancel()
            await completion.value
        }
    }

    public func cancelActiveRecording() async {
        guard state == .listening, !cancellingHotkey, let startup else { return }
        cancellingHotkey = true
        defer { cancellingHotkey = false }
        self.startup = nil
        startup.cancel()
        guard (try? await startup.value) != nil else {
            state = .idle
            return
        }
        do {
            let recording = try await audio.stop()
            try DictationRecording.remove(recording.wavURL)
            state = .idle
        } catch {
            state = .error(Self.message(for: error))
        }
    }

    public func privacyModeEnabled() {
        guard state == .listening || state == .transcribing else { return }
        privacyLatched = true
        if transcribingCloud { completion?.cancel() }
    }

    public func dismissError(_ message: String) {
        if state == .error(message) { state = .idle }
    }

    private func begin(mode: DictationMode, privacyMode: Bool) {
        self.mode = mode
        privacyLatched = privacyMode
        state = .listening
        startup = Task { [weak self, audio] in
            do {
                try await audio.start()
            } catch {
                await self?.handleStartupFailure(error)
                throw error
            }
        }
    }

    private func handleStartupFailure(_ error: any Error) {
        if state == .listening, !cancellingHotkey {
            startup = nil
            state = .error(Self.message(for: error))
        }
    }

    private func finish(privacyMode: Bool) {
        guard let startup else { return }
        self.startup = nil
        privacyLatched = privacyLatched || privacyMode
        state = .transcribing
        completion = Task {
            do {
                try await startup.value
                let recording = try await audio.stop()
                let text = try await transcribe(recording)
                try Task.checkCancellation()
                if !text.isEmpty { try await textInserter.insert(text, allowsLearning: !privacyLatched) }
                state = .idle
            } catch {
                if cancellingHotkey, error is CancellationError || (error as? URLError)?.code == .cancelled {
                    state = .idle
                } else {
                    state = Task.isCancelled && !cancellingHotkey
                        ? .error("Privacy Mode stopped cloud dictation. Dictate again to use Parakeet Ultra.")
                        : .error(Self.message(for: error))
                }
            }
            completion = nil
        }
    }

    func waitForCompletion() async { await completion?.value }

    private func transcribe(_ recording: DictationRecording) async throws -> String {
        let result: Result<String, any Error>
        do {
            try Task.checkCancellation()
            if recording.hasSpeech {
                let currentlyPrivate = await isPrivacyEnabled()
                privacyLatched = privacyLatched || currentlyPrivate
                let requestedPrivacy = privacyLatched
                let selected: STTDispatcher
                if requestedPrivacy {
                    selected = try await dispatcher(true)
                } else {
                    let candidate: Result<STTDispatcher, any Error>
                    do { candidate = .success(try await dispatcher(false)) }
                    catch { candidate = .failure(error) }
                    let currentlyPrivate = await isPrivacyEnabled()
                    privacyLatched = privacyLatched || currentlyPrivate
                    selected = if privacyLatched { try await dispatcher(true) } else { try candidate.get() }
                }
                try Task.checkCancellation()
                transcribingCloud = selected.isCloud && !privacyLatched
                defer { transcribingCloud = false }
                let response = try await selected.transcribe(wavURL: recording.wavURL, captureMode: .onlineSolo,
                                                             privacyMode: privacyLatched)
                try Task.checkCancellation()
                let text = response.turns.filter(\.isFinal).sorted { $0.startSec < $1.startSec }
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: " ")
                result = .success(text)
            } else {
                result = .success("")
            }
        } catch {
            result = .failure(error)
        }
        try DictationRecording.remove(recording.wavURL)
        let rawText = try result.get()
        guard !rawText.isEmpty else { return "" }
        let dictionary = await self.dictionary()
        var text = dictionary.applyingReplacements(to: rawText)
        if await cleanFillers() { text = DictationCleanup.cleanFillersAndStutters(text) }
        if let polishText, !text.isEmpty, !Task.isCancelled {
            let currentlyPrivate = await isPrivacyEnabled()
            privacyLatched = privacyLatched || currentlyPrivate
            if !Task.isCancelled { text = await polishText(text, dictionary.terms, privacyLatched) }
        }
        return text
    }

    private static func message(for error: any Error) -> String {
        if error is PrivacyModeBlockedError { return "Privacy Mode requires Parakeet Ultra for dictation." }
        if error as? AudioCaptureError == .microphoneDenied { return "Allow microphone access in System Settings to dictate." }
        if error as? TextInsertionError == .accessibilityRequired {
            return "Allow Accessibility access in System Settings to paste dictation."
        }
        if let error = error as? ConfigurationError {
            return switch error {
            case .missingSpeechCredential:
                "Add an AssemblyAI key in Settings or choose Parakeet Ultra under Dictation."
            case .privateModelsUnavailable:
                "Privacy Mode could not load the cached Parakeet models. Prepare them by using Parakeet dictation with Privacy Mode off."
            }
        }
        if error is TextInsertionError { return "Listen could not paste the dictated text." }
        return "Dictation could not finish. Check the microphone and speech engine."
    }
}
