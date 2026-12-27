import SwiftUI

/// Continuous corner-radius scale replacing ad-hoc radius literals.
public enum CtrlxCornerRadius {
    public static let xs: CGFloat = 6
    public static let sm: CGFloat = 10
    public static let md: CGFloat = 14
    public static let lg: CGFloat = 22
    public static let sheet: CGFloat = 26
}

/// Semantic depth roles for surfaces across macOS and iOS.
public enum CtrlxSurfaceRole: Sendable {
    /// Structural navigation/toolbar/bottom-bar chrome.
    case chromeBar
    /// Floating utility surface (quick actions, voice preview, toast, command palette).
    case floatingPanel
    /// Elevated popover or modal-style floating card.
    case popoverCard
    /// Compact top/bottom status or recovery banner.
    case banner
    /// Inline content card inside a scrollable view.
    case card
}

/// Pure decision helper so material degradation under Reduce Transparency,
/// Increased Contrast, and OS availability can be unit-tested deterministically.
public struct CtrlxSurfaceAppearance: Equatable, Sendable {
    public enum Backing: Equatable, Sendable {
        case solid
        case liquidGlass
        case barMaterial
        case thinMaterial
        case regularMaterial
        case cardFill
    }

    public let backing: Backing
    public let borderLineWidth: CGFloat
    public let hasShadow: Bool

    public static func resolve(
        role: CtrlxSurfaceRole,
        supportsLiquidGlass: Bool,
        reduceTransparency: Bool,
        highContrast: Bool
    ) -> Self {
        let borderWidth: CGFloat = highContrast ? 1.5 : 0.75
        if reduceTransparency {
            return Self(
                backing: .solid,
                borderLineWidth: max(1, borderWidth),
                hasShadow: role == .floatingPanel || role == .popoverCard
            )
        }
        switch role {
        case .chromeBar:
            return Self(
                backing: .barMaterial,
                borderLineWidth: highContrast ? 1 : 0.5,
                hasShadow: false
            )
        case .floatingPanel:
            return Self(
                backing: supportsLiquidGlass ? .liquidGlass : .thinMaterial,
                borderLineWidth: highContrast ? 1.5 : 0.75,
                hasShadow: !supportsLiquidGlass
            )
        case .popoverCard:
            return Self(
                backing: supportsLiquidGlass ? .liquidGlass : .regularMaterial,
                borderLineWidth: highContrast ? 1.5 : 0.75,
                hasShadow: !supportsLiquidGlass
            )
        case .banner:
            return Self(
                backing: supportsLiquidGlass ? .liquidGlass : .regularMaterial,
                borderLineWidth: highContrast ? 1.5 : 0.5,
                hasShadow: false
            )
        case .card:
            return Self(
                backing: .cardFill,
                borderLineWidth: highContrast ? 1.5 : 0.75,
                hasShadow: false
            )
        }
    }
}

public extension View {
    /// Applies a semantic CtrlX surface with progressive Liquid Glass on
    /// macOS 26 / iOS 26, native Material fallback on macOS 15 / iOS 18, and
    /// automatic Reduce Transparency + Increased Contrast adaptation.
    func ctrlxSurface(
        _ role: CtrlxSurfaceRole,
        cornerRadius: CGFloat? = nil,
        interactiveGlass: Bool = false
    ) -> some View {
        modifier(CtrlxSurfaceModifier(
            role: role,
            cornerRadius: cornerRadius,
            interactiveGlass: interactiveGlass
        ))
    }

    /// Applies soft scroll edge separation on macOS 26 / iOS 26, falling back
    /// cleanly on macOS 15 / iOS 18.
    @ViewBuilder
    func ctrlxScrollEdgeEffect(for edges: Edge.Set = .all) -> some View {
        if #available(macOS 26, iOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }
}

private struct CtrlxSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    let role: CtrlxSurfaceRole
    let cornerRadius: CGFloat?
    let interactiveGlass: Bool

    private var resolvedRadius: CGFloat {
        if let cornerRadius {
            return cornerRadius
        }
        return switch role {
        case .chromeBar: 0
        case .floatingPanel: CtrlxCornerRadius.lg
        case .popoverCard: CtrlxCornerRadius.md
        case .banner: CtrlxCornerRadius.md
        case .card: CtrlxCornerRadius.sm
        }
    }

    private var solidBackground: Color {
        #if os(iOS)
            switch role {
            case .chromeBar: Color(uiColor: .systemBackground)
            case .floatingPanel,
                 .popoverCard,
                 .banner: Color(uiColor: .secondarySystemBackground)
            case .card: Color(uiColor: .secondarySystemGroupedBackground)
            }
        #elseif os(macOS)
            switch role {
            case .chromeBar,
                 .floatingPanel,
                 .popoverCard,
                 .banner: Color(nsColor: .windowBackgroundColor)
            case .card: Color(nsColor: .controlBackgroundColor)
            }
        #else
            Color.secondary.opacity(0.15)
        #endif
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous)
        let supportsGlass: Bool = {
            if #available(macOS 26, iOS 26, *) {
                return true
            }
            return false
        }()
        let spec = CtrlxSurfaceAppearance.resolve(
            role: role,
            supportsLiquidGlass: supportsGlass,
            reduceTransparency: reduceTransparency,
            highContrast: contrast == .increased
        )

        Group {
            switch spec.backing {
            case .solid:
                if resolvedRadius > 0 {
                    content
                        .background(solidBackground, in: shape)
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(CtrlxColors.hairlineBorder(colorScheme: colorScheme, contrast: contrast), lineWidth: spec.borderLineWidth))
                } else {
                    content.background(solidBackground)
                }
            case .liquidGlass:
                #if os(macOS) || os(iOS)
                    if #available(macOS 26, iOS 26, *) {
                        content
                            .clipShape(shape)
                            .glassEffect(interactiveGlass ? .regular.interactive() : .regular, in: shape)
                            .overlay {
                                if contrast == .increased {
                                    shape.strokeBorder(
                                        CtrlxColors.hairlineBorder(colorScheme: colorScheme, contrast: contrast),
                                        lineWidth: spec.borderLineWidth
                                    )
                                    .allowsHitTesting(false)
                                }
                            }
                    } else {
                        content
                            .background(.thinMaterial, in: shape)
                            .clipShape(shape)
                    }
                #else
                    content.background(solidBackground, in: shape)
                #endif
            case .barMaterial:
                if resolvedRadius > 0 {
                    content
                        .background(.bar, in: shape)
                        .clipShape(shape)
                } else {
                    content.background(.bar)
                }
            case .thinMaterial:
                content
                    .background(.thinMaterial, in: shape)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(CtrlxColors.hairlineBorder(colorScheme: colorScheme, contrast: contrast), lineWidth: spec.borderLineWidth))
                    .shadow(color: spec.hasShadow ? Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14) : .clear, radius: 16, y: 8)
            case .regularMaterial:
                content
                    .background(.regularMaterial, in: shape)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(CtrlxColors.hairlineBorder(colorScheme: colorScheme, contrast: contrast), lineWidth: spec.borderLineWidth))
                    .shadow(color: spec.hasShadow ? Color.black.opacity(colorScheme == .dark ? 0.32 : 0.12) : .clear, radius: 14, y: 6)
            case .cardFill:
                content
                    .background(CtrlxColors.cardSurface(colorScheme: colorScheme, contrast: contrast), in: shape)
                    .overlay(shape.strokeBorder(CtrlxColors.hairlineBorder(colorScheme: colorScheme, contrast: contrast), lineWidth: spec.borderLineWidth))
            }
        }
    }
}
