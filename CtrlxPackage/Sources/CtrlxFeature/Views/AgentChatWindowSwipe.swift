#if os(iOS)
    import SwiftUI
    import WebKit

    /// The terminal stays mounted under Chat, but its recognizers never receive
    /// WebKit touches. Only claim horizontal drags inside the conversation.
    struct AgentChatWindowSwipe: UIGestureRecognizerRepresentable {
        typealias Direction = TerminalWindowSwipePolicy.Direction
        var isEnabled: Bool
        var onSwitch: (Direction) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator()
        }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.maximumNumberOfTouches = 1
            pan.delaysTouchesBegan = false
            pan.delegate = context.coordinator
            updateUIGestureRecognizer(pan, context: context)
            return pan
        }

        func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
            context.coordinator.action = isEnabled ? onSwitch : nil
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
                    }
                }
            }

            private var origin: CGPoint = .zero
            private weak var viewport: UIScrollView?
            private var pending: (direction: Direction, action: (Direction) -> Void)?

            func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                pending = nil
                viewport = nil
                guard action != nil, let window = touch.window else { return false }
                origin = touch.location(in: window)
                viewport = Self.conversationViewport(from: touch.view, distanceFromEdge: origin.x - window.bounds.minX)
                return viewport != nil
            }

            static func conversationViewport(from touchedView: UIView?, distanceFromEdge: CGFloat) -> UIScrollView? {
                guard distanceFromEdge > 32 else { return nil }
                var view = touchedView
                while let current = view {
                    if let input = current as? UITextInput, input.selectedTextRange?.isEmpty == false {
                        return nil
                    }
                    if let scroll = current as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 1 {
                        return nil
                    }
                    if let web = current as? WKWebView {
                        return web.scrollView
                    }
                    view = current.superview
                }
                return nil
            }

            func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
                guard let action, let direction = TerminalWindowSwipePolicy.direction(translation: translation(gestureRecognizer)) else { return false }
                pending = (direction, action)
                return true
            }

            func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
                if other === viewport?.panGestureRecognizer {
                    return true
                }
                guard #available(iOS 26.0, *) else { return false }
                var responder: UIResponder? = gestureRecognizer.view
                while let current = responder {
                    if let controller = current as? UIViewController, let navigation = controller.navigationController {
                        return other === navigation.interactiveContentPopGestureRecognizer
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
                case .ended:
                    defer { pending = nil }
                    guard
                        pan.isEnabled, let pending,
                        TerminalWindowSwipePolicy.shouldSwitch(translation: translation(pan), startedDirection: pending.direction) else { return }
                    pending.action(pending.direction)
                case .cancelled,
                     .failed:
                    pending = nil
                default: break
                }
            }
        }
    }
#endif
