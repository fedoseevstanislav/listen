import Foundation

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public static let defaultsKey = "appAppearance"

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    public var symbolName: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    public var selectedSymbolName: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max.fill"
        case .dark: "moon.fill"
        }
    }

    public var helpText: String {
        switch self {
        case .system: "Match macOS appearance automatically"
        case .light: "Always use Light appearance"
        case .dark: "Always use Dark appearance"
        }
    }

    public static func resolve(from rawValue: String?) -> AppAppearance {
        rawValue.flatMap(AppAppearance.init(rawValue:)) ?? .system
    }
}
