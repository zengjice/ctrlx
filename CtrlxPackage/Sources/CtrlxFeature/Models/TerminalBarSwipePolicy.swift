import CtrlxCommon
import Foundation

enum TerminalBarSwipePolicy {
    enum Direction: Equatable, Sendable {
        case up
        case down
    }

    static let commitDistance: CGFloat = 32

    static func direction(translation: CGPoint) -> Direction? {
        guard abs(translation.y) > abs(translation.x) * 1.5 else { return nil }
        return translation.y < 0 ? .up : .down
    }

    static func startDirection(translation: CGPoint, elapsed: TimeInterval) -> Direction? {
        // A held button belongs to its repeat/context-menu interaction.
        guard elapsed < 0.3 else { return nil }
        return direction(translation: translation)
    }

    static func completes(translation: CGPoint, startedDirection: Direction) -> Bool {
        completes(translation: translation, velocity: .zero, startedDirection: startedDirection)
    }

    static func completes(translation: CGPoint, velocity: CGPoint, startedDirection: Direction) -> Bool {
        guard direction(translation: translation) == startedDirection else { return false }
        let projected = FluidPhysics.projectedDirection(
            offset: translation.y,
            velocity: velocity.y,
            commitDistance: commitDistance,
            decelerationRate: FluidPhysics.snappyDecelerationRate
        )
        switch startedDirection {
        case .up:
            return projected == -1
        case .down:
            return projected == 1
        }
    }
}
