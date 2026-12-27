#if os(iOS)
    import CtrlxCommon
    import SwiftUI

    struct PaneLinkedTabTitleSwipe: ViewModifier {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        let selected: PaneLinkedTabID?
        let hasTarget: (PaneLinkedTabID, Int) -> Bool
        let onSwitch: (PaneLinkedTabID, Int) -> Void
        @State private var start: PaneLinkedTabID?
        @State private var dragOffset: CGFloat = 0

        func body(content: Content) -> some View {
            content
                .offset(x: reduceMotion ? 0 : dragOffset)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            if start == nil {
                                start = selected
                            }
                            let translation = CGPoint(x: value.translation.width, y: value.translation.height)
                            if let direction = TerminalWindowSwipePolicy.direction(translation: translation) {
                                let step = direction == .next ? 1 : -1
                                let canMove = (start ?? selected).map { hasTarget($0, step) } ?? false
                                dragOffset = FluidPhysics.previewOffset(
                                    translation: value.translation.width,
                                    hasTargetInDirection: canMove,
                                    dimension: 140,
                                    maxFreeShift: 26
                                )
                            }
                        }
                        .onEnded { value in
                            let releaseVelocity = -value.velocity.width
                            let remaining = max(24, abs(dragOffset))
                            defer {
                                start = nil
                                CtrlxMotion.withMomentumAnimation(
                                    gestureVelocity: releaseVelocity,
                                    remainingDistance: remaining,
                                    reduceMotion: reduceMotion
                                ) {
                                    dragOffset = 0
                                }
                            }
                            let translation = CGPoint(x: value.translation.width, y: value.translation.height)
                            let velocity = CGPoint(x: value.velocity.width, y: value.velocity.height)
                            guard
                                let start, start == selected,
                                let direction = TerminalWindowSwipePolicy.direction(translation: translation),
                                TerminalWindowSwipePolicy.shouldSwitch(
                                    translation: translation,
                                    velocity: velocity,
                                    startedDirection: direction
                                ) else { return }
                            let step = direction == .next ? 1 : -1
                            guard hasTarget(start, step) else { return }
                            onSwitch(start, step)
                        },
                    including: selected == nil ? .none : .all
                )
                .onChange(of: selected) {
                    start = nil
                    dragOffset = 0
                }
        }
    }
#endif
