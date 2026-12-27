import CoreGraphics
import Foundation

/// Pure fluid-interface physics functions from Apple's *Designing Fluid Interfaces*.
///
/// Keeping these formulas pure and deterministic enables direct Swift Testing
/// verification across fast flicks, slow drags, reversals, edge rubber-banding,
/// and velocity handoff without relying on UIKit/AppKit animation clocks.
public enum FluidPhysics {
    /// Standard scroll deceleration rate (UIScrollView.DecelerationRate.normal).
    public static let normalDecelerationRate: CGFloat = 0.998
    /// Snappier deceleration rate suited for discrete tab/panel flicks.
    public static let snappyDecelerationRate: CGFloat = 0.992
    /// Standard Apple rubber-band resistance constant.
    public static let defaultRubberbandConstant: CGFloat = 0.55

    /// Projects resting displacement from a release velocity (points per second)
    /// using Apple's exponential-decay formula: `(v / 1000) * d / (1 - d)`.
    public static func project(
        velocity: CGFloat,
        decelerationRate: CGFloat = snappyDecelerationRate
    ) -> CGFloat {
        guard velocity.isFinite, decelerationRate > 0, decelerationRate < 1 else { return 0 }
        return (velocity / 1_000) * decelerationRate / (1 - decelerationRate)
    }

    /// Applies progressive boundary resistance past an edge so the element slows
    /// smoothly rather than hitting a rigid wall.
    public static func rubberband(
        overshoot: CGFloat,
        dimension: CGFloat,
        constant: CGFloat = defaultRubberbandConstant
    ) -> CGFloat {
        guard overshoot.isFinite, dimension > 0, constant > 0 else { return 0 }
        let magnitude = abs(overshoot)
        let damped = (magnitude * dimension * constant) / (dimension + constant * magnitude)
        return overshoot < 0 ? -damped : damped
    }

    /// Normalizes a release velocity (pt/s) into SwiftUI's relative spring
    /// initial velocity (`velocity / remainingDistance`), clamped to prevent
    /// explosive overshoot when already near the target.
    public static func relativeVelocity(
        gestureVelocity: CGFloat,
        remainingDistance: CGFloat,
        maxMagnitude: CGFloat = 18
    ) -> CGFloat {
        guard gestureVelocity.isFinite, remainingDistance.isFinite, abs(remainingDistance) > 0.5 else {
            return 0
        }
        let raw = gestureVelocity / remainingDistance
        return min(max(raw, -maxMagnitude), maxMagnitude)
    }

    /// Evaluates whether a dragged transition should commit in a given direction
    /// using projected resting position rather than a naive release-point cutoff.
    ///
    /// - Parameters:
    ///   - offset: Signed translation from origin (positive = toward +1, negative = toward -1).
    ///   - velocity: Signed release velocity in points/second.
    ///   - commitDistance: Effective distance required by projected landing point.
    ///   - decelerationRate: Exponential decay rate for momentum projection.
    /// - Returns: `-1`, `1`, or `0` (snap back to origin).
    public static func projectedDirection(
        offset: CGFloat,
        velocity: CGFloat,
        commitDistance: CGFloat,
        decelerationRate: CGFloat = snappyDecelerationRate
    ) -> Int {
        guard offset.isFinite, velocity.isFinite, commitDistance > 0 else { return 0 }
        let projected = offset + project(velocity: velocity, decelerationRate: decelerationRate)
        if projected <= -commitDistance {
            return -1
        }
        if projected >= commitDistance {
            return 1
        }
        return 0
    }

    /// Computes a continuous visual drag preview offset: tracks 1:1 up to
    /// `maxFreeShift` when a target exists in the dragged direction, then
    /// smoothly applies rubber-banding past that limit; applies immediate firm
    /// rubber-band resistance when no target exists in that direction.
    public static func previewOffset(
        translation: CGFloat,
        hasTargetInDirection: Bool,
        dimension: CGFloat,
        maxFreeShift: CGFloat = 56
    ) -> CGFloat {
        guard translation.isFinite, dimension > 0 else { return 0 }
        if hasTargetInDirection {
            let limit = max(1, maxFreeShift)
            let magnitude = abs(translation)
            if magnitude <= limit {
                return translation
            }
            let damped = limit + rubberband(
                overshoot: magnitude - limit,
                dimension: limit * 1.5,
                constant: defaultRubberbandConstant
            )
            return translation < 0 ? -damped : damped
        }
        return rubberband(overshoot: translation, dimension: min(dimension, 120), constant: 0.35)
    }
}

/// Pure visual preview state shared by interactive tab/panel swipes.
/// Never mounts or activates adjacent tabs during drag — only reflects
/// visual offset, direction, boundary resistance, and target title.
public struct FluidSwipePreview: Equatable, Sendable {
    public var offset: CGFloat
    public var direction: Int
    public var targetTitle: String?
    public var isRubberBanding: Bool
    public var isReadyToCommit: Bool

    public init(
        offset: CGFloat = 0,
        direction: Int = 0,
        targetTitle: String? = nil,
        isRubberBanding: Bool = false,
        isReadyToCommit: Bool = false
    ) {
        self.offset = offset
        self.direction = direction
        self.targetTitle = targetTitle
        self.isRubberBanding = isRubberBanding
        self.isReadyToCommit = isReadyToCommit
    }

    public static let idle = FluidSwipePreview()
}
