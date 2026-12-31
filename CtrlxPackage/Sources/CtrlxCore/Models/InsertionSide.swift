import Foundation

package enum InsertionSide: Equatable, Sendable {
    case before
    case after

    package init(position: CGFloat, length: CGFloat) {
        self = position < length / 2 ? .before : .after
    }

    package static func tabEdge(position: CGFloat, length: CGFloat) -> Self? {
        let edge = min(16, length / 3)
        if position < edge {
            return .before
        }
        if position >= length - edge {
            return .after
        }
        return nil
    }
}
