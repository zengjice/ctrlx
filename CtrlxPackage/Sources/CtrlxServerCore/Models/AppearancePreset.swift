import CtrlxCore
import Foundation

/// One choice controls both app appearance and terminal colors on this Mac.
public enum AppearancePreset: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark
    case solarizedLight
    case solarizedDark

    public var id: String {
        rawValue
    }

    package var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        case .solarizedLight: "Solarized Light"
        case .solarizedDark: "Solarized Dark"
        }
    }

    package var appearanceMode: AppearanceMode {
        switch self {
        case .system: .system
        case .light,
             .solarizedLight: .light
        case .dark,
             .solarizedDark: .dark
        }
    }

    package func terminalTheme(isSystemDark: Bool) -> TerminalTheme {
        switch self {
        case .system: isSystemDark ? .anysphereDark : .codexLight
        case .light: .codexLight
        case .dark: .anysphereDark
        case .solarizedLight: .solarizedLight
        case .solarizedDark: .solarizedDark
        }
    }

    package static func migrating(appearanceMode: AppearanceMode?, theme: TerminalTheme?) -> Self {
        // Preserve explicitly chosen palettes; legacy Default Dark follows the app mode.
        switch theme {
        case .codexLight,
             .defaultLight: .light
        case .anysphereDark: .dark
        case .solarizedLight: .solarizedLight
        case .solarizedDark: .solarizedDark
        case .defaultDark,
             nil:
            switch appearanceMode ?? .system {
            case .system: .system
            case .light: .light
            case .dark: .dark
            }
        }
    }
}
