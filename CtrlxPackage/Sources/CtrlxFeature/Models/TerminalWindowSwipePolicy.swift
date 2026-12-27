import CtrlxCommon
import Foundation

enum TerminalWindowSwipePolicy {
    enum Direction: Equatable, Sendable {
        case next
        case previous
    }

    static let commitDistance: CGFloat = 64

    static func direction(translation: CGPoint) -> Direction? {
        guard abs(translation.x) > abs(translation.y) * 1.5 else { return nil }
        return translation.x < 0 ? .next : .previous
    }

    static func shouldSwitch(translation: CGPoint, startedDirection: Direction) -> Bool {
        shouldSwitch(translation: translation, velocity: .zero, startedDirection: startedDirection)
    }

    /// Evaluates switch commitment using Apple's exponential velocity projection
    /// so quick flicks commit naturally while reversed or vertical drags snap back.
    static func shouldSwitch(translation: CGPoint, velocity: CGPoint, startedDirection: Direction) -> Bool {
        guard direction(translation: translation) == startedDirection else { return false }
        let projected = FluidPhysics.projectedDirection(
            offset: translation.x,
            velocity: velocity.x,
            commitDistance: commitDistance,
            decelerationRate: FluidPhysics.snappyDecelerationRate
        )
        switch startedDirection {
        case .next:
            return projected == -1
        case .previous:
            return projected == 1
        }
    }
}
