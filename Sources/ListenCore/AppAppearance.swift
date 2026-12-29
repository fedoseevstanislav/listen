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

    public static func resolve(from rawValue: String?) -> AppAppearance {
        rawValue.flatMap(AppAppearance.init(rawValue:)) ?? .system
    }
}
