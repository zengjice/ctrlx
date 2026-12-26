import SwiftUI

/// Renders a toolbar SF Symbol with an optional top-trailing count pill or
/// reminder dot strictly inside its layout bounds, so macOS Liquid Glass
/// toolbar capsules (`NSGlassEffectView`) and compact iOS shortcut bars never
/// clip the badge or shift sibling icon baselines.
struct ToolbarBadgedSymbol: View {
    enum Badge: Equatable {
        case count(String, tint: Color)
        case dot(tint: Color)
    }

    let symbol: Symbols
    let badge: Badge?

    private static let verticalInsetForCount: CGFloat = 5
    private static let verticalInsetForDot: CGFloat = 3
    private static let trailingInsetForDot: CGFloat = 4

    static func trailingInset(forCountText text: String) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return max(8, CGFloat(text.count) * 6 + 2)
    }

    var body: some View {
        switch badge {
        case let .count(text, tint) where !text.isEmpty:
            symbol.image
                .padding(.vertical, Self.verticalInsetForCount)
                .padding(.trailing, Self.trailingInset(forCountText: text))
                .overlay(alignment: .topTrailing) {
                    Text(text)
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(tint, in: Capsule())
                        .fixedSize()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        case let .dot(tint):
            symbol.image
                .padding(.vertical, Self.verticalInsetForDot)
                .padding(.trailing, Self.trailingInsetForDot)
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(tint)
                        .frame(width: 7, height: 7)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        case .count,
             .none:
            symbol.image
        }
    }
}
