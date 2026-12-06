public enum PrivacyAIRoute: Equatable, Sendable {
    case cloudPrimary, localLoopback, blockedCloud, localNotesOnly
}

public func resolveAIRoute(primaryIsLocalOnly: Bool, primaryIsLocalLLM: Bool, privacyMode: Bool,
                           privacyModeUsesLocalLLM: Bool) -> PrivacyAIRoute {
    if primaryIsLocalLLM || (privacyMode && privacyModeUsesLocalLLM) { return .localLoopback }
    if primaryIsLocalOnly { return .localNotesOnly }
    return privacyMode ? .blockedCloud : .cloudPrimary
}
