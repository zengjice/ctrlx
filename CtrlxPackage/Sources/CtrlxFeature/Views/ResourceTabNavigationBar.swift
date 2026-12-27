#if os(iOS)
    import CtrlxCommon
    import SwiftUI
    import UIKit

    struct ResourceTabNavigationBar: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        let sourceName: String?
        let isAgentSource: Bool
        let navigatesWithinGroup: Bool
        let canNavigatePrevious: Bool
        let canNavigateNext: Bool
        let isEnabled: Bool
        let onAction: (ResourceTabNavigationPolicy.Action) -> Void

        @State private var dragOffset: CGSize = .zero

        var body: some View {
            VStack(spacing: 0) {
                Capsule()
                    .fill(.secondary.opacity(contrast == .increased ? 0.78 : 0.5))
                    .frame(width: 36, height: 5)
                    .offset(y: reduceMotion ? 0 : min(0, dragOffset.height))
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                    .accessibilityHidden(true)
                navigationButtons
                    .offset(x: reduceMotion ? 0 : dragOffset.width)
                HStack(spacing: 6) {
                    Symbols.chevronLeft2.image
                        .opacity(canNavigatePrevious && dragOffset.width > 6 ? 1 : (canNavigatePrevious ? 0.55 : 0.25))
                    Capsule()
                        .frame(width: 52, height: 3)
                    Symbols.chevronRight2.image
                        .opacity(canNavigateNext && dragOffset.width < -6 ? 1 : (canNavigateNext ? 0.55 : 0.25))
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary.opacity(contrast == .increased ? 0.8 : 0.55))
                .frame(minWidth: 96, minHeight: 12)
                .offset(x: reduceMotion ? 0 : dragOffset.width * 0.65)
                .padding(.top, 2)
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            }
            .ctrlxSurface(.chromeBar)
            .overlay(alignment: .top) { Divider() }
            .contentShape(Rectangle())
            .gesture(ResourceTabNavigationGesture(
                isEnabled: isEnabled,
                onProgress: { translation, velocity in
                    if let translation {
                        let hasHorizontalTarget = translation.x < 0 ? canNavigateNext : canNavigatePrevious
                        let x = FluidPhysics.previewOffset(
                            translation: translation.x,
                            hasTargetInDirection: hasHorizontalTarget,
                            dimension: 180,
                            maxFreeShift: 28
                        )
                        let y = FluidPhysics.previewOffset(
                            translation: min(0, translation.y),
                            hasTargetInDirection: true,
                            dimension: 90,
                            maxFreeShift: 18
                        )
                        dragOffset = CGSize(width: x, height: y)
                    } else {
                        let remaining = max(24, hypot(dragOffset.width, dragOffset.height))
                        let releaseSpeed = abs(velocity.x) >= abs(velocity.y) ? -velocity.x : -velocity.y
                        CtrlxMotion.withMomentumAnimation(
                            gestureVelocity: releaseSpeed,
                            remainingDistance: remaining,
                            reduceMotion: reduceMotion
                        ) {
                            dragOffset = .zero
                        }
                    }
                },
                onAction: onAction
            ))
        }

        private var navigationButtons: some View {
            HStack(spacing: 16) {
                Button { onAction(sourceName == nil ? .tabs : .source) } label: {
                    HStack(spacing: 8) {
                        if let sourceName {
                            LinkedTabSourceIcon(isAgentSource: isAgentSource)
                            Text(sourceName).lineLimit(1).truncationMode(.middle)
                        } else {
                            Label("Tabs", symbol: .chevronUp)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.ctrlxPressable(pressedScale: 0.98))
                .accessibilityLabel(sourceName.map { "Return to \($0)" } ?? "Show Tabs")
                .accessibilityHint(navigatesWithinGroup ? "Swipe left or right to switch within this group. Swipe up to show tabs." : "Swipe left or right to switch tabs. Swipe up to show tabs.")
                .accessibilityIdentifier("resource-navigation-source")
                .accessibilityActions {
                    Button(navigatesWithinGroup ? "Previous Tab in Group" : "Previous Tab") { onAction(.previous) }
                    Button(navigatesWithinGroup ? "Next Tab in Group" : "Next Tab") { onAction(.next) }
                }
                .disabled(!isEnabled)
                if sourceName != nil {
                    Button { onAction(.tabs) } label: {
                        Label("Tabs", symbol: .chevronUp).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.ctrlxPressable(pressedScale: 0.96))
                    .accessibilityIdentifier("resource-navigation-tabs")
                    .disabled(!isEnabled)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.tint)
            .padding(.horizontal, 16)
        }
    }

    /// Only the bottom bar owns this recognizer; content touches never reach it.
    struct ResourceTabNavigationGesture: UIGestureRecognizerRepresentable {
        let isEnabled: Bool
        var onProgress: ((CGPoint?, CGPoint) -> Void)?
        let onAction: (ResourceTabNavigationPolicy.Action) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator()
        }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let recognizer = UIPanGestureRecognizer()
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = true
            recognizer.delaysTouchesBegan = false
            recognizer.delegate = context.coordinator
            updateUIGestureRecognizer(recognizer, context: context)
            return recognizer
        }

        func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
            context.coordinator.onAction = onAction
            context.coordinator.onProgress = onProgress
            // Keep consuming bar drags while editing, including system content Back.
            context.coordinator.isEnabled = isEnabled
        }

        func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
            context.coordinator.handle(recognizer)
        }

        @MainActor
        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            var isEnabled = false {
                didSet {
                    if !isEnabled {
                        pending = nil
                        onProgress?(nil, .zero)
                    }
                }
            }

            var onProgress: ((CGPoint?, CGPoint) -> Void)?
            var onAction: (ResourceTabNavigationPolicy.Action) -> Void = { _ in }
            private var startLocation = CGPoint.zero
            private var pending: (action: ResourceTabNavigationPolicy.Action, send: (ResourceTabNavigationPolicy.Action) -> Void)?

            func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                pending = nil
                // Preserve the system Back gesture at the leading edge.
                guard let window = gestureRecognizer.view?.window else { return false }
                startLocation = touch.location(in: window)
                return startLocation.x - window.bounds.minX > 32
            }

            func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
                guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
                let action = ResourceTabNavigationPolicy.start(translation: translation(pan))
                pending = isEnabled ? action.map { ($0, onAction) } : nil
                // Even an unsupported drag must cancel the button under the finger.
                return true
            }

            private func translation(_ pan: UIPanGestureRecognizer) -> CGPoint {
                // SwiftUI can reset the recognizer's translation before shouldBegin.
                let point = pan.location(in: pan.view?.window)
                return CGPoint(x: point.x - startLocation.x, y: point.y - startLocation.y)
            }

            func gestureRecognizer(
                _ gestureRecognizer: UIGestureRecognizer,
                shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
            ) -> Bool {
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

            func handle(_ recognizer: UIPanGestureRecognizer) {
                switch recognizer.state {
                case .began,
                     .changed:
                    guard isEnabled, pending != nil else {
                        onProgress?(nil, .zero)
                        return
                    }
                    onProgress?(translation(recognizer), .zero)
                case .ended:
                    let velocity = recognizer.velocity(in: recognizer.view?.window)
                    defer {
                        pending = nil
                        onProgress?(nil, velocity)
                    }
                    guard
                        isEnabled, let pending,
                        ResourceTabNavigationPolicy.completes(
                            translation: translation(recognizer),
                            velocity: velocity,
                            action: pending.action
                        ) else { return }
                    pending.send(pending.action)
                case .cancelled,
                     .failed:
                    pending = nil
                    onProgress?(nil, .zero)
                default: break
                }
            }
        }
    }
#endif
