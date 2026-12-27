import Foundation
import SwiftUI
#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

/// sRGB color primitive with WCAG 2.1 contrast calculation so design-system
/// foreground/background pairs can be verified programmatically in unit tests.
public struct CtrlxSRGB: Equatable, Hashable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8
    public let alpha: Double

    public init(hex: UInt32, alpha: Double = 1) {
        self.red = UInt8((hex >> 16) & 0xFF)
        self.green = UInt8((hex >> 8) & 0xFF)
        self.blue = UInt8(hex & 0xFF)
        self.alpha = alpha
    }

    public var color: Color {
        Color(
            .sRGB,
            red: Double(red) / 255,
            green: Double(green) / 255,
            blue: Double(blue) / 255,
            opacity: alpha
        )
    }

    #if os(macOS)
        public var nsColor: NSColor {
            NSColor(
                srgbRed: CGFloat(red) / 255,
                green: CGFloat(green) / 255,
                blue: CGFloat(blue) / 255,
                alpha: CGFloat(alpha)
            )
        }
    #elseif os(iOS)
        public var uiColor: UIColor {
            UIColor(
                red: CGFloat(red) / 255,
                green: CGFloat(green) / 255,
                blue: CGFloat(blue) / 255,
                alpha: CGFloat(alpha)
            )
        }
    #endif

    /// Relative luminance per WCAG 2.1 (opaque sRGB).
    public var relativeLuminance: Double {
        func linearize(_ channel: UInt8) -> Double {
            let value = Double(channel) / 255
            return value <= 0.03_928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2_126 * linearize(red) + 0.7_152 * linearize(green) + 0.0_722 * linearize(blue)
    }

    /// WCAG 2.1 contrast ratio against `other` (1...21).
    public func contrastRatio(against other: CtrlxSRGB) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

/// Centralized semantic colors shared across macOS, iOS, and `CtrlxCommon`.
///
/// Brand warm-copper tokens are calibrated to meet WCAG AA (>= 4.5:1) in both
/// light and dark appearances, with higher-contrast variants under Increased
/// Contrast (`colorSchemeContrast == .increased`).
public enum CtrlxColors {
    // MARK: - Brand Warm Copper Tokens

    /// Foreground/link copper on light surfaces (#9A5035: 5.88:1 on #FFFFFF, 5.27:1 on #F2F2F7).
    public static let copperLight = CtrlxSRGB(hex: 0x9A5035)
    /// Increased-contrast copper on light surfaces (#76371F: 8.99:1 on #FFFFFF).
    public static let copperLightHighContrast = CtrlxSRGB(hex: 0x76371F)
    /// Foreground/link copper on dark surfaces (#E0A387: 7.91:1 on #1C1C1E, 6.48:1 on #2C2C2E).
    public static let copperDark = CtrlxSRGB(hex: 0xE0A387)
    /// Increased-contrast copper on dark surfaces (#F2BEA6: 8.42:1 on #2C2C2E).
    public static let copperDarkHighContrast = CtrlxSRGB(hex: 0xF2BEA6)

    /// Filled button/badge copper guaranteed >= 4.5:1 against white text in dark mode (#A6593C: 5.10:1).
    public static let copperFillDark = CtrlxSRGB(hex: 0xA6593C)
    /// Dark ink paired with `copperDark` when high-luminance fill is used (#1A120E: 8.58:1).
    public static let copperDarkInk = CtrlxSRGB(hex: 0x1A120E)

    /// Adaptive brand copper for foreground icons, links, and active tints.
    public static var brandCopper: Color {
        #if os(macOS)
            Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark, .aqua, .vibrantLight, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight])
                    .map { [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark].contains($0) } ?? false
                let isHighContrast = appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight, .darkAqua, .aqua])
                    .map { [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight].contains($0) } ?? false
                return copperForegroundToken(isDark: isDark, highContrast: isHighContrast).nsColor
            })
        #elseif os(iOS)
            Color(uiColor: UIColor { traits in
                let isDark = traits.userInterfaceStyle == .dark
                let isHighContrast = traits.accessibilityContrast == .high
                return copperForegroundToken(isDark: isDark, highContrast: isHighContrast).uiColor
            })
        #else
            copperLight.color
        #endif
    }

    /// Adaptive brand copper fill guaranteed >= 4.5:1 contrast with white glyphs.
    public static var brandCopperFill: Color {
        #if os(macOS)
            Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark, .aqua, .vibrantLight, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight])
                    .map { [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark].contains($0) } ?? false
                let isHighContrast = appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight, .darkAqua, .aqua])
                    .map { [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight].contains($0) } ?? false
                return copperFillToken(isDark: isDark, highContrast: isHighContrast).nsColor
            })
        #elseif os(iOS)
            Color(uiColor: UIColor { traits in
                let isDark = traits.userInterfaceStyle == .dark
                let isHighContrast = traits.accessibilityContrast == .high
                return copperFillToken(isDark: isDark, highContrast: isHighContrast).uiColor
            })
        #else
            copperLight.color
        #endif
    }

    public static func copperForegroundToken(isDark: Bool, highContrast: Bool) -> CtrlxSRGB {
        switch (isDark, highContrast) {
        case (false, false): copperLight
        case (false, true): copperLightHighContrast
        case (true, false): copperDark
        case (true, true): copperDarkHighContrast
        }
    }

    public static func copperFillToken(isDark: Bool, highContrast: Bool) -> CtrlxSRGB {
        switch (isDark, highContrast) {
        case (false, false): copperLight
        case (false, true): copperLightHighContrast
        case (true, false): copperFillDark
        case (true, true): copperLight
        }
    }

    public static func brandCopper(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        copperForegroundToken(isDark: colorScheme == .dark, highContrast: contrast == .increased).color
    }

    public static func brandCopperFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        copperFillToken(isDark: colorScheme == .dark, highContrast: contrast == .increased).color
    }

    // MARK: - Quota & Status Semantics

    /// Unified 3-tier quota threshold aligned with Mac titlebar rings:
    /// `> 20%` healthy green, `10...20%` caution orange, `<= 10%` critical red.
    public static func quotaTint(remainingPercent: Double) -> Color {
        if remainingPercent <= 10 {
            return .red
        }
        if remainingPercent <= 20 {
            return .orange
        }
        return .green
    }

    // MARK: - Split-Pane & Surface Borders

    /// Theme-aware border for split tmux panes — legible on both light and dark
    /// terminal backgrounds, and reinforced under Increased Contrast.
    public static func paneSplitBorder(
        terminalIsDark: Bool,
        isActive: Bool,
        highContrast: Bool
    ) -> Color {
        if isActive {
            return Color.accentColor.opacity(highContrast ? 1 : 0.85)
        }
        if terminalIsDark {
            return Color.white.opacity(highContrast ? 0.55 : 0.24)
        }
        return Color.black.opacity(highContrast ? 0.45 : 0.18)
    }

    /// Hairline border for floating chrome, cards, and inputs.
    public static func hairlineBorder(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(colorScheme == .dark ? 0.52 : 0.45)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12)
    }

    /// Subtle raised card background that stays legible in both appearances.
    public static func cardSurface(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        #if os(iOS)
            if contrast == .increased {
                return Color(uiColor: .secondarySystemGroupedBackground)
            }
            return Color(uiColor: .secondarySystemBackground)
        #elseif os(macOS)
            if contrast == .increased {
                return Color(nsColor: .controlBackgroundColor)
            }
            return colorScheme == .dark
                ? Color.white.opacity(0.055)
                : Color.black.opacity(0.035)
        #else
            return Color.secondary.opacity(0.08)
        #endif
    }

    /// Dimming scrim behind modal-style overlays that stays visible over dark terminals.
    public static func modalScrim(colorScheme: ColorScheme, reduceTransparency: Bool) -> Color {
        if reduceTransparency {
            return Color.black.opacity(colorScheme == .dark ? 0.52 : 0.34)
        }
        return Color.black.opacity(colorScheme == .dark ? 0.38 : 0.22)
    }
}

public extension TerminalTheme {
    /// Whether this terminal palette has a dark canvas (used to select legible pane dividers).
    var isDarkCanvas: Bool {
        switch self {
        case .defaultDark,
             .solarizedDark,
             .anysphereDark:
            true
        case .defaultLight,
             .codexLight,
             .solarizedLight:
            false
        }
    }
}
