import SwiftUI

/// Centralized spring and reduced-motion animation tokens aligned with
/// Apple's *Designing Fluid Interfaces*.
///
/// - `standard` / `snappy`: critically damped (`dampingFraction: 1`), graceful
///   with zero gratuitous bounce for UI state transitions.
/// - `momentum`: lightly under-damped (`dampingFraction: 0.82`) reserved for
///   velocity-driven gesture releases and physical settles.
/// - `reduced`: short opacity cross-fade when Reduce Motion is enabled.
public enum CtrlxMotion {
    public enum Preset: Sendable {
        case standard
        case snappy
        case momentum
        case quickFade

        public var animation: Animation {
            switch self {
            case .standard:
                .spring(response: 0.32, dampingFraction: 1)
            case .snappy:
                .spring(response: 0.24, dampingFraction: 1)
            case .momentum:
                .spring(response: 0.34, dampingFraction: 0.82)
            case .quickFade:
                .easeOut(duration: 0.16)
            }
        }
    }

    /// Returns the appropriate animation for the current Reduce Motion setting.
    public static func animation(_ preset: Preset, reduceMotion: Bool) -> Animation {
        reduceMotion ? Preset.quickFade.animation : preset.animation
    }

    /// Returns `nil` when `skipWhenReduced` is true and Reduce Motion is active;
    /// otherwise returns the reduced cross-fade or full spring preset.
    public static func optionalAnimation(
        _ preset: Preset,
        reduceMotion: Bool,
        skipWhenReduced: Bool = false
    ) -> Animation? {
        if reduceMotion {
            return skipWhenReduced ? nil : Preset.quickFade.animation
        }
        return preset.animation
    }

    /// Returns a velocity-handoff spring for gesture releases, degrading to a
    /// brief cross-fade under Reduce Motion.
    public static func momentumAnimation(
        gestureVelocity: CGFloat,
        remainingDistance: CGFloat,
        reduceMotion: Bool
    ) -> Animation {
        if reduceMotion {
            return Preset.quickFade.animation
        }
        let initialVelocity = FluidPhysics.relativeVelocity(
            gestureVelocity: gestureVelocity,
            remainingDistance: remainingDistance
        )
        return .interpolatingSpring(duration: 0.34, bounce: 0.18, initialVelocity: initialVelocity)
    }

    @MainActor
    public static func withMomentumAnimation<Result>(
        gestureVelocity: CGFloat,
        remainingDistance: CGFloat,
        reduceMotion: Bool,
        _ body: () throws -> Result
    ) rethrows -> Result {
        try SwiftUI.withAnimation(
            momentumAnimation(
                gestureVelocity: gestureVelocity,
                remainingDistance: remainingDistance,
                reduceMotion: reduceMotion
            ),
            body
        )
    }

    @MainActor
    public static func withAnimation<Result>(
        _ preset: Preset,
        reduceMotion: Bool,
        skipWhenReduced: Bool = false,
        _ body: () throws -> Result
    ) rethrows -> Result {
        try SwiftUI.withAnimation(optionalAnimation(preset, reduceMotion: reduceMotion, skipWhenReduced: skipWhenReduced), body)
    }
}

public extension View {
    /// Applies a `CtrlxMotion.Preset` that automatically degrades to a gentle
    /// fade (or no-op when `skipWhenReduced` is true) under Reduce Motion.
    func ctrlxAnimation<V: Equatable>(
        _ preset: CtrlxMotion.Preset,
        value: V,
        skipWhenReduced: Bool = false
    ) -> some View {
        modifier(CtrlxMotionModifier(preset: preset, value: value, skipWhenReduced: skipWhenReduced))
    }
}

private struct CtrlxMotionModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let preset: CtrlxMotion.Preset
    let value: V
    let skipWhenReduced: Bool

    func body(content: Content) -> some View {
        content.animation(
            CtrlxMotion.optionalAnimation(preset, reduceMotion: reduceMotion, skipWhenReduced: skipWhenReduced),
            value: value
        )
    }
}
