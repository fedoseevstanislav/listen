public struct PrivacyModeBlockedError: Error, Equatable, Sendable {
    public let operation: String
}

public enum PrivacyGuard {
    public static func assertCloudAllowed(privacyMode: Bool, operation: String = "Cloud STT") throws {
        if privacyMode {
            throw PrivacyModeBlockedError(operation: operation)
        }
    }
}
