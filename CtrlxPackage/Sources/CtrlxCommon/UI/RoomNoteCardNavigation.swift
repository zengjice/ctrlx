import Foundation

enum RoomNoteCardNavigation {
    enum Direction: Int, Equatable, Sendable {
        case previous = -1
        case next = 1
    }

    struct Selection: Equatable {
        let index: Int
        let page: Int
    }

    static func move(from selectedIndex: Int, by delta: Int, count: Int, pageSize: Int) -> Selection? {
        guard count > 0, pageSize > 0 else { return nil }
        let index = min(max(0, selectedIndex + delta), count - 1)
        return .init(index: index, page: index / pageSize)
    }

    static func direction(translation: CGPoint) -> Direction? {
        guard abs(translation.x) > abs(translation.y) * 1.5 else { return nil }
        return translation.x < 0 ? .next : .previous
    }

    static func startDirection(translation: CGPoint, elapsed: TimeInterval) -> Direction? {
        guard elapsed < 0.3 else { return nil }
        return direction(translation: translation)
    }

    static func completes(translation: CGPoint, startedDirection: Direction) -> Bool {
        abs(translation.x) >= 40 && direction(translation: translation) == startedDirection
    }
}
