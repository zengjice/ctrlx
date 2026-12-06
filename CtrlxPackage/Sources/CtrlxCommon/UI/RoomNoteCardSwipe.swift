#if os(iOS)
    import SwiftUI
    import UIKit

    /// Decide the horizontal axis before cancelling a card or status-button tap.
    struct RoomNoteCardSwipe: UIGestureRecognizerRepresentable {
        var isEnabled: Bool
        var onSwipe: (Int) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator(onSwipe: onSwipe)
        }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let recognizer = UIPanGestureRecognizer()
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = true
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = context.coordinator
            recognizer.isEnabled = isEnabled
            return recognizer
        }

        func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
            context.coordinator.onSwipe = onSwipe
            recognizer.isEnabled = isEnabled
        }

        func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
            context.coordinator.handle(recognizer)
        }

        @MainActor
        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            var onSwipe: (Int) -> Void
            private var touchStartedAt: TimeInterval = 0
            private var pending: (direction: RoomNoteCardNavigation.Direction, action: (Int) -> Void)?

            init(onSwipe: @escaping (Int) -> Void) {
                self.onSwipe = onSwipe
            }

            func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                touchStartedAt = touch.timestamp
                pending = nil
                return true
            }

            func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
                guard
                    let pan = gestureRecognizer as? UIPanGestureRecognizer,
                    let direction = RoomNoteCardNavigation.startDirection(
                        translation: pan.translation(in: pan.view?.window),
                        elapsed: ProcessInfo.processInfo.systemUptime - touchStartedAt
                    ) else { return false }
                pending = (direction, onSwipe)
                return true
            }

            func handle(_ recognizer: UIPanGestureRecognizer) {
                switch recognizer.state {
                case .ended:
                    defer { pending = nil }
                    guard
                        recognizer.isEnabled, let pending,
                        RoomNoteCardNavigation.completes(
                            translation: recognizer.translation(in: recognizer.view?.window),
                            startedDirection: pending.direction
                        ) else { return }
                    pending.action(pending.direction.rawValue)
                case .cancelled,
                     .failed:
                    pending = nil
                default: break
                }
            }
        }
    }
#endif
