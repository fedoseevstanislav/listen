import Foundation
import Testing
@testable import ListenCore

@Suite("AppAppearance & Defaults")
struct AppAppearanceTests {
    @Test("resolve defaults to system for nil and unrecognized raw values")
    func resolveFallback() {
        #expect(AppAppearance.resolve(from: nil) == .system)
        #expect(AppAppearance.resolve(from: "") == .system)
        #expect(AppAppearance.resolve(from: "sepia") == .system)
    }

    @Test("resolve round-trips all valid appearance values")
    func resolveRoundTrip() {
        for mode in AppAppearance.allCases {
            #expect(AppAppearance.resolve(from: mode.rawValue) == mode)
            #expect(!mode.displayName.isEmpty)
        }
        #expect(AppAppearance.system.displayName == "System")
        #expect(AppAppearance.light.displayName == "Light")
        #expect(AppAppearance.dark.displayName == "Dark")
    }

    @Test("SpeechEngine.resolve defaults to Parakeet Ultra and preserves stored choices")
    func defaultSpeechEngineResolution() {
        #expect(SpeechEngine.defaultEngine == .parakeet)
        #expect(SpeechEngine.resolve(from: nil) == .parakeet)
        #expect(SpeechEngine.resolve(from: "unknown") == .parakeet)
        #expect(SpeechEngine.resolve(from: SpeechEngine.assemblyAI.rawValue) == .assemblyAI)
        #expect(SpeechEngine.resolve(from: SpeechEngine.parakeet.rawValue) == .parakeet)
    }
}
