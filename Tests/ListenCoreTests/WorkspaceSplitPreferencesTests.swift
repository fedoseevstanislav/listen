import Foundation
import Testing
@testable import ListenCore

struct WorkspaceSplitPreferencesTests {
    @Test(arguments: [1087, 1386])
    func discardsLegacyWorkspaceSplitFramesOnce(height: Int) throws {
        let suite = "WorkspaceSplitPreferencesTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let splitKey = "NSSplitView Subview Frames workspace, SidebarNavigationSplitView"
        let windowKey = "NSWindow Frame workspace"
        defaults.set(["0, 0, 240, \(height), NO", "241, 0, 746, \(height), NO"], forKey: splitKey)
        defaults.set("0 0 987 674 0 0 1470 923", forKey: windowKey)

        WorkspaceSplitPreferences.resetLegacyFrames(in: defaults)
        #expect(defaults.object(forKey: splitKey) == nil)
        #expect(defaults.string(forKey: windowKey) == "0 0 987 674 0 0 1470 923")

        let currentFrames = ["0, 0, 240, 674, NO", "241, 0, 746, 674, NO"]
        defaults.set(currentFrames, forKey: splitKey)
        WorkspaceSplitPreferences.resetLegacyFrames(in: defaults)
        #expect(defaults.stringArray(forKey: splitKey) == currentFrames)
    }
}
