import CoreGraphics
import Foundation

/// Keyboard selection navigation for the adaptive macOS note grid and iOS note list.
enum RoomNoteCardNavigation {
    enum Direction: Equatable, Sendable {
        case left
        case right
        case up
        case down
    }

    static func move(from selectedIndex: Int, direction: Direction, count: Int, columns: Int) -> Int? {
        guard count > 0, columns > 0 else { return nil }
        let clamped = min(max(0, selectedIndex), count - 1)
        let delta = switch direction {
        case .left: -1
        case .right: 1
        case .up: -columns
        case .down: columns
        }
        let candidate = clamped + delta
        guard candidate >= 0, candidate < count else {
            if direction == .down {
                let currentRow = clamped / columns
                let lastRow = (count - 1) / columns
                if currentRow < lastRow {
                    return count - 1
                }
            }
            return clamped
        }
        return candidate
    }

    static func columns(
        for width: CGFloat,
        minimumCardWidth: CGFloat = 220,
        spacing: CGFloat = 12,
        horizontalPadding: CGFloat = 20
    ) -> Int {
        let available = width - horizontalPadding * 2
        guard available > minimumCardWidth else { return 1 }
        return max(1, Int((available + spacing) / (minimumCardWidth + spacing)))
    }
}
