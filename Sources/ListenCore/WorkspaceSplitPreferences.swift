import Foundation

public enum WorkspaceSplitPreferences {
    public static func resetLegacyFrames(in defaults: UserDefaults) {
        let migrationKey = "workspaceSplitFramesReset"
        guard !defaults.bool(forKey: migrationKey) else { return }
        defaults.removeObject(forKey: "NSSplitView Subview Frames workspace, SidebarNavigationSplitView")
        defaults.set(true, forKey: migrationKey)
    }
}
