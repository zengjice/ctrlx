#if os(iOS)
    import CtrlxCommon
    import SwiftUI
    import UIKit

    /// Centered floating swipe preview pill shared between `WindowLayoutView` and
    /// `IOSWorkspaceRoomView` offline placeholders so drag feedback stays identical.
    struct FluidSwipePreviewPill: View {
        let preview: FluidSwipePreview
        let reduceMotion: Bool

        var body: some View {
            if preview.direction != 0 {
                HStack(spacing: 6) {
                    if preview.direction < 0 {
                        Symbols.chevronLeft.image
                            .font(.caption.weight(.bold))
                    }
                    Text(preview.targetTitle ?? (preview.direction < 0 ? "Previous Tab" : "Next Tab"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if preview.direction > 0 {
                        Symbols.chevronRight.image
                            .font(.caption.weight(.bold))
                    }
                }
                .foregroundStyle(preview.isRubberBanding ? .secondary : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .ctrlxSurface(.floatingPanel, cornerRadius: CtrlxCornerRadius.lg)
                .offset(x: reduceMotion ? 0 : preview.offset)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
    }

    /// Horizontal swipe gesture for non-terminal Room placeholders (such as offline Agent tabs).
    /// Reuses `TerminalWindowSwipePolicy` while preserving leading-edge Back (32pt), iOS 26
    /// interactive content Back arbitration, vertical drags, and embedded buttons.
    struct WorkspaceRoomContentSwipe: UIGestureRecognizerRepresentable {
        typealias Direction = TerminalWindowSwipePolicy.Direction
        var isEnabled: Bool
        var onProgress: ((CGFloat, Direction?, CGFloat) -> Void)?
        var onSwitch: (Direction) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator()
        }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.minimumNumberOfTouches = 1
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = context.coordinator
            updateUIGestureRecognizer(pan, context: context)
            return pan
        }

        func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
            context.coordinator.action = isEnabled ? onSwitch : nil
            context.coordinator.onProgress = isEnabled ? onProgress : nil
            pan.isEnabled = isEnabled
        }

        func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
            context.coordinator.handle(pan)
        }

        @MainActor
        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            var action: ((Direction) -> Void)? {
                didSet {
                    if action == nil {
                        pending = nil
                        onProgress?(0, nil, 0)
                    }
                }
            }

            var onProgress: ((CGFloat, Direction?, CGFloat) -> Void)?

            private var origin: CGPoint = .zero
            private var pending: (direction: Direction, action: (Direction) -> Void)?

            static func canStart(touchedView: UIView?, distanceFromEdge: CGFloat) -> Bool {
                guard distanceFromEdge > 32 else { return false }
                var current = touchedView
                while let view = current {
                    if view is UIControl {
                        return false
                    }
                    current = view.superview
                }
                return true
            }

            func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                pending = nil
                guard action != nil, let window = touch.window else { return false }
                origin = touch.location(in: window)
                return Self.canStart(touchedView: touch.view, distanceFromEdge: origin.x - window.bounds.minX)
            }

            func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
                pending = nil
                guard
                    let action,
                    let direction = TerminalWindowSwipePolicy.direction(translation: translation(gestureRecognizer)) else {
                    return false
                }
                pending = (direction, action)
                return true
            }

            func gestureRecognizer(
                _ gestureRecognizer: UIGestureRecognizer,
                shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
            ) -> Bool {
                // Only defer iOS 26's content-area Back recognizer; leading-edge Back keeps priority.
                guard #available(iOS 26, *) else { return false }
                var responder: UIResponder? = gestureRecognizer.view
                while let current = responder {
                    if let controller = current as? UIViewController, let navigation = controller.navigationController {
                        return otherGestureRecognizer === navigation.interactiveContentPopGestureRecognizer
                    }
                    responder = current.next
                }
                return false
            }

            private func translation(_ gesture: UIGestureRecognizer) -> CGPoint {
                let point = gesture.location(in: gesture.view?.window)
                return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
            }

            func handle(_ pan: UIPanGestureRecognizer) {
                switch pan.state {
                case .began,
                     .changed:
                    guard pan.isEnabled, let pending else {
                        onProgress?(0, nil, 0)
                        return
                    }
                    onProgress?(translation(pan).x, pending.direction, 0)
                case .ended:
                    let velocity = pan.velocity(in: pan.view?.window)
                    defer {
                        pending = nil
                        onProgress?(0, nil, velocity.x)
                    }
                    guard
                        pan.isEnabled, let pending,
                        TerminalWindowSwipePolicy.shouldSwitch(
                            translation: translation(pan),
                            velocity: velocity,
                            startedDirection: pending.direction
                        ) else { return }
                    pending.action(pending.direction)
                case .cancelled,
                     .failed:
                    pending = nil
                    onProgress?(0, nil, 0)
                default:
                    break
                }
            }
        }
    }
#endif
