import CtrlxServerCore
import AppKit
import CtrlxCommon
import SwiftUI

/// Layout constants shared by `SplitDetailContent` and `WindowTabBar` so the
/// split-view divider and the tab strip line up horizontally.
enum SplitLayout {
    static let minRatio: CGFloat = 0.15
    static let maxRatio: CGFloat = 0.85
    static let dividerWidth: CGFloat = 4
    static let centerSnapThreshold: CGFloat = 0.012
}

/// Side-by-side layout for the split-view feature (issue #498). Renders a
/// left pane, a draggable vertical divider, and a right pane whose width is
/// driven by `sessionTabs.splitRatio`. The divider clamps the ratio to
/// [0.15, 0.85] so neither pane can be made unusably small, snaps gently at
/// 50/50 with trackpad alignment haptics, and resets to 50/50 on double-click.
struct SplitDetailContent<Left: View, Right: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Bindable var sessionTabs: RoomFileTabsState
    var onSplitRatioEdited: (CGFloat) -> Void = { _ in }
    var onSplitRatioChanged: () -> Void = { }
    @ViewBuilder var left: () -> Left
    @ViewBuilder var right: () -> Right

    @State private var dragInitialRatio: CGFloat?
    @State private var isDividerHovered = false
    @State private var isDividerDragging = false
    @State private var didSnapToCenter = false

    var body: some View {
        GeometryReader { proxy in
            let totalWidth = proxy.size.width
            let leftWidth = max(0, totalWidth * sessionTabs.splitRatio - SplitLayout.dividerWidth / 2)
            HStack(spacing: 0) {
                left()
                    .environment(\.browserKeyboardActive, !sessionTabs.isRightPaneFocused)
                    .frame(width: leftWidth)
                    .frame(maxHeight: .infinity)
                divider(totalWidth: totalWidth)
                right()
                    .environment(\.browserKeyboardActive, sessionTabs.isRightPaneFocused)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func divider(totalWidth: CGFloat) -> some View {
        let active = isDividerHovered || isDividerDragging
        return ZStack {
            Rectangle()
                .fill(
                    isDividerDragging
                        ? Color.accentColor.opacity(0.85)
                        : (active ? Color.accentColor.opacity(0.45) : Color.primary.opacity(contrast == .increased ? 0.35 : 0.14))
                )
                .frame(width: active ? 2 : 1)
                .ctrlxAnimation(.snappy, value: active, skipWhenReduced: true)
        }
        .frame(width: SplitLayout.dividerWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle().inset(by: -4))
        .pointerStyle(.frameResize(position: .leading))
        .onHover { hovering in
            isDividerHovered = hovering
        }
        .onTapGesture(count: 2) {
            guard abs(sessionTabs.splitRatio - 0.5) > 0.001 else { return }
            CtrlxMotion.withAnimation(.standard, reduceMotion: reduceMotion) {
                sessionTabs.splitRatio = 0.5
            }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            onSplitRatioEdited(0.5)
            onSplitRatioChanged()
        }
        .gesture(
            DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    guard totalWidth > 0 else { return }
                    if dragInitialRatio == nil {
                        dragInitialRatio = sessionTabs.splitRatio
                        isDividerDragging = true
                        didSnapToCenter = abs(sessionTabs.splitRatio - 0.5) <= SplitLayout.centerSnapThreshold
                    }
                    let initial = dragInitialRatio ?? sessionTabs.splitRatio
                    let delta = value.translation.width / totalWidth
                    let raw = initial + delta
                    let clamped = min(max(raw, SplitLayout.minRatio), SplitLayout.maxRatio)
                    let ratio: CGFloat
                    if abs(clamped - 0.5) <= SplitLayout.centerSnapThreshold {
                        ratio = 0.5
                        if !didSnapToCenter {
                            didSnapToCenter = true
                            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        }
                    } else {
                        didSnapToCenter = false
                        ratio = clamped
                    }
                    guard sessionTabs.splitRatio != ratio else { return }
                    sessionTabs.splitRatio = ratio
                    onSplitRatioEdited(ratio)
                }
                .onEnded { _ in
                    isDividerDragging = false
                    didSnapToCenter = false
                    if let dragInitialRatio, dragInitialRatio != sessionTabs.splitRatio {
                        onSplitRatioChanged()
                    }
                    dragInitialRatio = nil
                }
        )
        .help("Drag to resize split · Double-click to reset to 50/50")
        .accessibilityIdentifier("split-divider")
    }
}

/// Returns the display label for a tmux window tab.
/// Shared between `WindowTabBar` (local) and `RemoteWindowTabBar` (remote).
func windowTabLabel(windowName: String, windowIndex: Int) -> String {
    if !windowName.isEmpty {
        return windowName
    }
    return "\(windowIndex)"
}
