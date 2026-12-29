import Foundation
import ListenCore
import Observation

enum NotesEngine: String, CaseIterable, Identifiable {
    case codex = "Codex CLI"
    case compatible = "OpenAI-compatible API"
    case localLLM = "Local LLM (Ollama)"
    case local = "Local notes only"
    var id: Self { self }
    var displayName: String {
        switch self {
        case .codex: rawValue
        case .compatible: "Custom AI API (OpenAI-Compatible)"
        case .localLLM: "Local AI (This Mac Only)"
        case .local: "Off (Manual Notes Only)"
        }
    }
}

enum TranscriptionLanguagePreset: String, CaseIterable, Identifiable {
    case auto, englishRussian, englishOnly, custom

    var id: Self { self }
    var displayName: String {
        switch self {
        case .auto: "Auto"
        case .englishRussian: "English & Russian"
        case .englishOnly: "English Only"
        case .custom: "Custom"
        }
    }
}

@MainActor @Observable
final class AppSettings {
    private let defaults: UserDefaults
    private let credentials = KeychainCredentials(service: "org.listen.app.engines")
    @ObservationIgnored private var changedCredentials: Set<String> = []

    var appAppearance: AppAppearance {
        didSet {
            defaults.set(appAppearance.rawValue, forKey: AppAppearance.defaultsKey)
            appAppearance.applyToApplication()
        }
    }
    var speechEngine: SpeechEngine { didSet { defaults.set(speechEngine.rawValue, forKey: "speechEngine") } }
    var dictationSpeechEngine: SpeechEngine {
        didSet { defaults.set(dictationSpeechEngine.rawValue, forKey: "dictationSpeechEngine") }
    }
    var speechLanguagePreset: TranscriptionLanguagePreset {
        didSet { defaults.set(speechLanguagePreset.rawValue, forKey: "speechLanguagePreset") }
    }
    var speechLanguageCodesCustom: String {
        didSet { defaults.set(speechLanguageCodesCustom, forKey: "speechLanguageCodesCustom") }
    }
    var cloudKeytermsPrompting: Bool {
        didSet { defaults.set(cloudKeytermsPrompting, forKey: "cloudKeytermsPrompting") }
    }
    var resolvedSpeechLanguageCodes: [String] {
        switch speechLanguagePreset {
        case .auto: []
        case .englishRussian: ["en", "ru"]
        case .englishOnly: ["en"]
        case .custom: speechLanguageCodesCustom.split(separator: ",").map(String.init)
        }
    }
    private(set) var hasSavedAssemblyAIKey = false
    private(set) var hasOpenAIKey = false
    var hasAssemblyAIKey: Bool { environmentAssemblyAIKey != nil || hasSavedAssemblyAIKey }
    var notesEngine: NotesEngine { didSet { defaults.set(notesEngine.rawValue, forKey: "notesEngine") } }
    var autoEnhanceNotes: Bool { didSet { defaults.set(autoEnhanceNotes, forKey: "autoEnhanceNotes") } }
    var defaultEnhanceTemplate: EnhanceTemplate {
        didSet { defaults.set(defaultEnhanceTemplate.rawValue, forKey: "defaultEnhanceTemplate") }
    }
    // Startup preference. AppModel owns the live capture mode.
    var defaultPrivacy: Bool { didSet { defaults.set(defaultPrivacy, forKey: "defaultPrivacy") } }
    var sharedMicrophoneRoom: Bool {
        didSet { defaults.set(sharedMicrophoneRoom, forKey: "sharedMicrophoneRoom") }
    }
    @ObservationIgnored var onAutoStopDisabled: (@MainActor () -> Void)?
    var autoStopOnCallEnd: Bool {
        didSet {
            defaults.set(autoStopOnCallEnd, forKey: "autoStopOnCallEnd")
            if !autoStopOnCallEnd { onAutoStopDisabled?() }
        }
    }
    @ObservationIgnored var onOverlayPreferenceChanged: (@MainActor () -> Void)?
    var showFloatingCallPrompt: Bool {
        didSet {
            defaults.set(showFloatingCallPrompt, forKey: "showFloatingCallPrompt")
            onOverlayPreferenceChanged?()
        }
    }
    var showFloatingRecordingWidget: Bool {
        didSet {
            defaults.set(showFloatingRecordingWidget, forKey: "showFloatingRecordingWidget")
            onOverlayPreferenceChanged?()
        }
    }
    var callPromptSurface: CaptureSurface { CaptureSurface(floatingEnabled: showFloatingCallPrompt) }
    var callEndCountdownSurface: CaptureSurface { CaptureSurface(floatingEnabled: showFloatingRecordingWidget) }
    @ObservationIgnored var onAutoStartEnabled: (@MainActor () -> Void)?
    var autoStartOnCall: Bool {
        didSet {
            defaults.set(autoStartOnCall, forKey: "autoStartOnCall")
            if autoStartOnCall, !oldValue { onAutoStartEnabled?() }
        }
    }
    var exportFolder: String { didSet { defaults.set(exportFolder, forKey: "exportFolder") } }
    var retention: AudioTTL { didSet { defaults.set(retention.rawValue, forKey: "retention") } }
    var voiceprintMatchThreshold: Double {
        didSet { defaults.set(voiceprintMatchThreshold, forKey: "voiceprint_match_threshold") }
    }
    var codexPath: String { didSet { defaults.set(codexPath, forKey: "codexPath") } }
    var codexModel: String { didSet { defaults.set(codexModel, forKey: "codexModel") } }
    var codexReasoningEffort: String { didSet { defaults.set(codexReasoningEffort, forKey: "codexReasoningEffort") } }
    var compatibleEndpoint: String { didSet { defaults.set(compatibleEndpoint, forKey: "compatibleEndpoint") } }
    var compatibleModel: String { didSet { defaults.set(compatibleModel, forKey: "compatibleModel") } }
    var localLLMEndpoint: String { didSet { defaults.set(localLLMEndpoint, forKey: "localLLMEndpoint") } }
    var localLLMModel: String { didSet { defaults.set(localLLMModel, forKey: "localLLMModel") } }
    var privacyModeUsesLocalLLM: Bool {
        didSet { defaults.set(privacyModeUsesLocalLLM, forKey: "privacyModeUsesLocalLLM") }
    }
    var googleClientID: String { didSet { defaults.set(googleClientID, forKey: "googleClientID") } }
    private(set) var hasGoogleClientSecret = false
    var appleCalendar: Bool { didSet { defaults.set(appleCalendar, forKey: "appleCalendar") } }
    let screenshotInterval: TimeInterval
    let screenshotThreshold: Int
    var dictationHotkeyEnabled: Bool {
        didSet { defaults.set(dictationHotkeyEnabled, forKey: "dictationHotkeyEnabled") }
    }
    var dictationShortcut: DictationShortcut {
        didSet { defaults.set(try? JSONEncoder().encode(dictationShortcut), forKey: "dictationShortcut") }
    }
    var dictationMode: DictationMode {
        didSet { defaults.set(dictationMode.rawValue, forKey: "dictationMode") }
    }
    var dictationCleanFillers: Bool {
        didSet { defaults.set(dictationCleanFillers, forKey: "dictationCleanFillers") }
    }
    var dictationLLMPolish: Bool {
        didSet { defaults.set(dictationLLMPolish, forKey: "dictationLLMPolish") }
    }
    var dictationLearnFromEdits: Bool {
        didSet {
            defaults.set(dictationLearnFromEdits, forKey: "dictationLearnFromEdits")
            if !dictationLearnFromEdits { onDictationLearningDisabled?() }
        }
    }
    @ObservationIgnored var onDictationLearningDisabled: (@MainActor () -> Void)?
    var googleAccounts: [CalendarAccount] {
        didSet { defaults.set(try? JSONEncoder().encode(googleAccounts), forKey: "googleAccounts") }
    }

    static var defaultExport: URL { URL.documentsDirectory.appendingPathComponent("Listen", isDirectory: true) }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appAppearance = AppAppearance.resolve(from: defaults.string(forKey: AppAppearance.defaultsKey))
        speechEngine = SpeechEngine.resolve(from: defaults.string(forKey: "speechEngine"))
        dictationSpeechEngine = SpeechEngine.resolve(from: defaults.string(forKey: "dictationSpeechEngine"))
        speechLanguagePreset = defaults.string(forKey: "speechLanguagePreset")
            .flatMap(TranscriptionLanguagePreset.init(rawValue:)) ?? .auto
        speechLanguageCodesCustom = defaults.string(forKey: "speechLanguageCodesCustom") ?? ""
        cloudKeytermsPrompting = defaults.object(forKey: "cloudKeytermsPrompting") as? Bool ?? false
        notesEngine = defaults.string(forKey: "notesEngine").flatMap(NotesEngine.init(rawValue:)) ?? .codex
        autoEnhanceNotes = defaults.object(forKey: "autoEnhanceNotes") as? Bool ?? true
        defaultEnhanceTemplate = defaults.string(forKey: "defaultEnhanceTemplate").flatMap(EnhanceTemplate.init(rawValue:))
            ?? .auto
        defaultPrivacy = defaults.bool(forKey: "defaultPrivacy")
        sharedMicrophoneRoom = defaults.bool(forKey: "sharedMicrophoneRoom")
        autoStopOnCallEnd = defaults.object(forKey: "autoStopOnCallEnd") as? Bool ?? true
        showFloatingCallPrompt = defaults.object(forKey: "showFloatingCallPrompt") as? Bool ?? true
        showFloatingRecordingWidget = defaults.object(forKey: "showFloatingRecordingWidget") as? Bool ?? true
        autoStartOnCall = defaults.bool(forKey: "autoStartOnCall")
        exportFolder = defaults.string(forKey: "exportFolder") ?? Self.defaultExport.path
        retention = defaults.string(forKey: "retention").flatMap(AudioTTL.init(rawValue:)) ?? .quarter
        let threshold = defaults.object(forKey: "voiceprint_match_threshold") as? Double
            ?? VoiceprintStore.defaultMatchThreshold
        voiceprintMatchThreshold = VoiceprintStore.thresholdRange.contains(threshold)
            ? threshold : VoiceprintStore.defaultMatchThreshold
        codexPath = defaults.string(forKey: "codexPath") ?? ""
        codexModel = defaults.string(forKey: "codexModel") ?? ""
        codexReasoningEffort = defaults.string(forKey: "codexReasoningEffort") ?? ""
        compatibleEndpoint = defaults.string(forKey: "compatibleEndpoint") ?? "https://api.openai.com/v1/chat/completions"
        compatibleModel = defaults.string(forKey: "compatibleModel") ?? ""
        localLLMEndpoint = defaults.string(forKey: "localLLMEndpoint")
            ?? LocalLoopbackLLMProvider.defaultEndpoint.absoluteString
        localLLMModel = defaults.string(forKey: "localLLMModel") ?? LocalLoopbackLLMProvider.defaultModel
        privacyModeUsesLocalLLM = defaults.bool(forKey: "privacyModeUsesLocalLLM")
        googleClientID = defaults.string(forKey: "googleClientID") ?? ""
        appleCalendar = defaults.bool(forKey: "appleCalendar")
        screenshotInterval = defaults.object(forKey: "screenshot_interval_sec") as? Double
            ?? ScreenShareMonitor.defaultInterval
        screenshotThreshold = defaults.object(forKey: "dhash_threshold") as? Int ?? ScreenShareMonitor.defaultThreshold
        dictationHotkeyEnabled = defaults.bool(forKey: "dictationHotkeyEnabled")
        dictationShortcut = defaults.data(forKey: "dictationShortcut").flatMap {
            try? JSONDecoder().decode(DictationShortcut.self, from: $0)
        } ?? .optionSpace
        dictationMode = defaults.string(forKey: "dictationMode").flatMap(DictationMode.init(rawValue:)) ?? .toggle
        dictationCleanFillers = defaults.object(forKey: "dictationCleanFillers") as? Bool ?? true
        dictationLLMPolish = defaults.bool(forKey: "dictationLLMPolish")
        dictationLearnFromEdits = defaults.object(forKey: "dictationLearnFromEdits") as? Bool ?? true
        googleAccounts = defaults.data(forKey: "googleAccounts").flatMap {
            try? JSONDecoder().decode([CalendarAccount].self, from: $0)
        } ?? []
        let accounts = ["assemblyai", "openai-compatible", "google-client-secret"]
        Task { [weak self, credentials] in
            let present = await Task.detached(priority: .utility) {
                accounts.map { credentials.hasItem(account: $0) }
            }.value
            guard let self else { return }
            for (account, saved) in zip(accounts, present) where !changedCredentials.contains(account) {
                updateSecretStatus(account: account, saved: saved)
            }
        }
    }

    private var environmentAssemblyAIKey: String? {
        guard let key = ProcessInfo.processInfo.environment["ASSEMBLYAI_API_KEY"], !key.isEmpty else { return nil }
        return key
    }

    func assemblyAIKey() throws -> String? {
        try environmentAssemblyAIKey ?? secret("assemblyai")
    }

    func secret(_ account: String) throws -> String? {
        try credentials.load(account: account).map { String(decoding: $0, as: UTF8.self) }
    }

    func saveSecret(_ value: String, account: String) throws {
        if value.isEmpty {
            try clearSecret(account: account)
        } else {
            try credentials.save(Data(value.utf8), account: account)
            changedCredentials.insert(account)
            updateSecretStatus(account: account, saved: true)
        }
    }

    func clearSecret(account: String) throws {
        try credentials.remove(account: account)
        changedCredentials.insert(account)
        updateSecretStatus(account: account, saved: false)
    }

    private func updateSecretStatus(account: String, saved: Bool) {
        switch account {
        case "assemblyai": hasSavedAssemblyAIKey = saved
        case "openai-compatible": hasOpenAIKey = saved
        case "google-client-secret": hasGoogleClientSecret = saved
        default: break
        }
    }
}
