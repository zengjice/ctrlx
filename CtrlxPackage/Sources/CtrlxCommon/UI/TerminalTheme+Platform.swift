#if os(macOS) || os(iOS)
    import Foundation
    import SwiftTerm
    #if os(macOS)
        import AppKit
    #else
        import UIKit
    #endif

    public extension TerminalRGB {
        #if os(macOS)
            var nativeColor: NSColor {
                NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
            }
        #elseif os(iOS)
            var nativeColor: UIColor {
                UIColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
            }
        #endif

        var swiftTermColor: SwiftTerm.Color {
            SwiftTerm.Color(
                red: UInt16(red) * 257,
                green: UInt16(green) * 257,
                blue: UInt16(blue) * 257
            )
        }
    }

    public extension TerminalThemePalette {
        #if os(macOS)
            var nativeANSIColors: [NSColor] {
                ansiColors.map(\.nativeColor)
            }
        #endif

        var swiftTermANSIColors: [SwiftTerm.Color] {
            ansiColors.map(\.swiftTermColor)
        }
    }
#endif
