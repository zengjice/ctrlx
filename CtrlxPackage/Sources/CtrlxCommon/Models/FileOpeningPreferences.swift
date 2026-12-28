import Dependencies
import Foundation

/// Device-local defaults for opening files and browsing directories.
/// macOS exposes a toggle under Settings → Editors → File Opening;
/// iOS always defaults to showing hidden files and folders without a Settings toggle.
public enum FileOpeningPreferences {
    public static let showHiddenFilesByDefaultKey = "showHiddenFilesByDefault"
    public static let defaultShowHiddenFiles = true

    public static func showHiddenFilesByDefault(in preferences: PreferencesService) -> Bool {
        #if os(macOS)
            preferences.optionalBool(showHiddenFilesByDefaultKey) ?? defaultShowHiddenFiles
        #else
            defaultShowHiddenFiles
        #endif
    }

    public static func currentShowHiddenFilesByDefault() -> Bool {
        @Dependency(PreferencesService.self) var preferences
        return showHiddenFilesByDefault(in: preferences)
    }
}
