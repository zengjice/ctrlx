import CtrlxServerCore
import CtrlxCommon
import SwiftUI

extension AppearancePreset {
    package func terminalTheme(for systemColorScheme: ColorScheme) -> TerminalTheme {
        terminalTheme(isSystemDark: systemColorScheme == .dark)
    }
}
