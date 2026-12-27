import SwiftUI

/// Instant pointer-down / touch-down button style replacing dead `.buttonStyle(.plain)`
/// across custom rows, cards, send buttons, and chips.
///
/// Responds on the very first press frame (no release lag) and degrades cleanly
/// under Reduce Motion (opacity/tint feedback without scale bounce).
public struct CtrlxPressableButtonStyle: ButtonStyle {
    public var pressedScale: CGFloat
    public var pressedOpacity: Double
    public var cornerRadius: CGFloat
    public var showsHoverHighlight: Bool

    public init(
        pressedScale: CGFloat = 0.97,
        pressedOpacity: Double = 0.84,
        cornerRadius: CGFloat = CtrlxCornerRadius.xs,
        showsHoverHighlight: Bool = false
    ) {
        self.pressedScale = pressedScale
        self.pressedOpacity = pressedOpacity
        self.cornerRadius = cornerRadius
        self.showsHoverHighlight = showsHoverHighlight
    }

    public func makeBody(configuration: Configuration) -> some View {
        PressableBody(
            configuration: configuration,
            pressedScale: pressedScale,
            pressedOpacity: pressedOpacity,
            cornerRadius: cornerRadius,
            showsHoverHighlight: showsHoverHighlight
        )
    }

    private struct PressableBody: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovering = false
        let configuration: Configuration
        let pressedScale: CGFloat
        let pressedOpacity: Double
        let cornerRadius: CGFloat
        let showsHoverHighlight: Bool

        var body: some View {
            configuration.label
                .background {
                    if showsHoverHighlight {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.primary.opacity(configuration.isPressed ? 0.11 : (isHovering ? 0.06 : 0)))
                    }
                }
                .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
                .opacity(configuration.isPressed ? pressedOpacity : 1)
                .animation(
                    reduceMotion ? .easeOut(duration: 0.1) : .easeOut(duration: 0.1),
                    value: configuration.isPressed
                )
                .animation(.easeOut(duration: 0.12), value: isHovering)
            #if os(macOS)
                .onHover { hovering in
                    if showsHoverHighlight {
                        isHovering = hovering
                    }
                }
            #endif
        }
    }
}

/// Platform-adaptive icon toolbar button style enforcing >= 44x44 pt hit targets
/// on iOS and crisp 28x28 pt hover/press targets on macOS.
public struct CtrlxToolbarIconButtonStyle: ButtonStyle {
    public var isActive: Bool

    public init(isActive: Bool = false) {
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        ToolbarIconBody(configuration: configuration, isActive: isActive)
    }

    private struct ToolbarIconBody: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovering = false
        let configuration: Configuration
        let isActive: Bool

        private var minDimension: CGFloat {
            #if os(iOS)
                44
            #else
                28
            #endif
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
            configuration.label
                .frame(minWidth: minDimension, minHeight: minDimension)
                .background {
                    if isActive {
                        shape.fill(Color.accentColor.opacity(configuration.isPressed ? 0.24 : 0.16))
                    } else if configuration.isPressed {
                        shape.fill(Color.primary.opacity(0.12))
                    } else if isHovering {
                        shape.fill(Color.primary.opacity(0.06))
                    }
                }
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: isHovering)
            #if os(macOS)
                .onHover { isHovering = $0 }
            #endif
        }
    }
}

/// Tactile pressable button style for compact capsule pills (keyboard accessory
/// keys, quick-action chips, and status pills).
public struct CtrlxPillButtonStyle: ButtonStyle {
    public init() { }

    public func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration)
    }

    private struct PillBody: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        let configuration: Configuration

        var body: some View {
            configuration.label
                .overlay {
                    if configuration.isPressed {
                        Capsule()
                            .fill(Color.primary.opacity(0.14))
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
        }
    }
}

public extension ButtonStyle where Self == CtrlxPressableButtonStyle {
    static var ctrlxPressable: CtrlxPressableButtonStyle {
        CtrlxPressableButtonStyle()
    }

    static func ctrlxPressable(
        pressedScale: CGFloat = 0.97,
        showsHoverHighlight: Bool = false,
        cornerRadius: CGFloat = CtrlxCornerRadius.xs
    ) -> CtrlxPressableButtonStyle {
        CtrlxPressableButtonStyle(
            pressedScale: pressedScale,
            cornerRadius: cornerRadius,
            showsHoverHighlight: showsHoverHighlight
        )
    }
}

public extension ButtonStyle where Self == CtrlxToolbarIconButtonStyle {
    static var ctrlxToolbarIcon: CtrlxToolbarIconButtonStyle {
        CtrlxToolbarIconButtonStyle()
    }

    static func ctrlxToolbarIcon(isActive: Bool) -> CtrlxToolbarIconButtonStyle {
        CtrlxToolbarIconButtonStyle(isActive: isActive)
    }
}

public extension ButtonStyle where Self == CtrlxPillButtonStyle {
    static var ctrlxPill: CtrlxPillButtonStyle {
        CtrlxPillButtonStyle()
    }
}
