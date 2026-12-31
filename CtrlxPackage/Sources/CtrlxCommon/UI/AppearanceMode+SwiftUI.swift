import SwiftUI

public extension AppearanceMode {
    /// The SwiftUI `ColorScheme` to drive `.preferredColorScheme(_:)` from.
    /// `nil` means "use the system setting".
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
