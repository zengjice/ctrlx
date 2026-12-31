import Foundation

/// User-selected app appearance: follow the system, force light, or force
/// dark. Persisted by both the macOS and iOS apps and applied via the
/// platform-appropriate primitive (`NSApp.appearance` on macOS,
/// `.preferredColorScheme(_:)` on iOS).
public enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}
