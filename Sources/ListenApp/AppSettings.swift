import Foundation
import ListenCore
import Observation

enum SpeechEngine: String, CaseIterable, Identifiable {
    case assemblyAI = "AssemblyAI"
    case parakeet = "Parakeet Ultra"
    var id: Self { self }
}

enum NotesEngine: String, CaseIterable, Identifiable {
    case codex = "Codex CLI"
    case compatible = "OpenAI-compatible API"
    case local = "Local notes only"
    var id: Self { self }
}

enum AudioTTL: String, CaseIterable, Identifiable {
    case week = "7 days", month = "30 days", quarter = "90 days", year = "365 days", forever = "Forever"
    var id: Self { self }
    var seconds: TimeInterval? {
        let days: Double
        switch self {
        case .week: days = 7
        case .month: days = 30
        case .quarter: days = 90
        case .year: days = 365
        case .forever: return nil
        }
        return days * 86_400
    }
}

@MainActor @Observable
final class AppSettings {
    private let defaults: UserDefaults
    private let credentials = KeychainCredentials(service: "org.listen.app.engines")

    var speechEngine: SpeechEngine { didSet { defaults.set(speechEngine.rawValue, forKey: "speechEngine") } }
    var notesEngine: NotesEngine { didSet { defaults.set(notesEngine.rawValue, forKey: "notesEngine") } }
    var defaultPrivacy: Bool { didSet { defaults.set(defaultPrivacy, forKey: "defaultPrivacy") } }
    var exportFolder: String { didSet { defaults.set(exportFolder, forKey: "exportFolder") } }
    var retention: AudioTTL { didSet { defaults.set(retention.rawValue, forKey: "retention") } }
    var codexPath: String { didSet { defaults.set(codexPath, forKey: "codexPath") } }
    var compatibleEndpoint: String { didSet { defaults.set(compatibleEndpoint, forKey: "compatibleEndpoint") } }
    var compatibleModel: String { didSet { defaults.set(compatibleModel, forKey: "compatibleModel") } }
    var googleClientID: String { didSet { defaults.set(googleClientID, forKey: "googleClientID") } }
    var appleCalendar: Bool { didSet { defaults.set(appleCalendar, forKey: "appleCalendar") } }
    var googleAccounts: [CalendarAccount] {
        didSet { defaults.set(try? JSONEncoder().encode(googleAccounts), forKey: "googleAccounts") }
    }

    static var defaultExport: URL { URL.documentsDirectory.appendingPathComponent("Listen", isDirectory: true) }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        speechEngine = defaults.string(forKey: "speechEngine").flatMap(SpeechEngine.init(rawValue:)) ?? .assemblyAI
        notesEngine = defaults.string(forKey: "notesEngine").flatMap(NotesEngine.init(rawValue:)) ?? .codex
        defaultPrivacy = defaults.bool(forKey: "defaultPrivacy")
        exportFolder = defaults.string(forKey: "exportFolder") ?? Self.defaultExport.path
        retention = defaults.string(forKey: "retention").flatMap(AudioTTL.init(rawValue:)) ?? .quarter
        codexPath = defaults.string(forKey: "codexPath") ?? ""
        compatibleEndpoint = defaults.string(forKey: "compatibleEndpoint") ?? "https://api.openai.com/v1/chat/completions"
        compatibleModel = defaults.string(forKey: "compatibleModel") ?? ""
        googleClientID = defaults.string(forKey: "googleClientID") ?? ""
        appleCalendar = defaults.bool(forKey: "appleCalendar")
        googleAccounts = defaults.data(forKey: "googleAccounts").flatMap {
            try? JSONDecoder().decode([CalendarAccount].self, from: $0)
        } ?? []
    }

    func secret(_ account: String) throws -> String? {
        try credentials.load(account: account).map { String(decoding: $0, as: UTF8.self) }
    }

    func saveSecret(_ value: String, account: String) throws {
        if value.isEmpty {
            try credentials.remove(account: account)
        } else {
            try credentials.save(Data(value.utf8), account: account)
        }
    }
}
