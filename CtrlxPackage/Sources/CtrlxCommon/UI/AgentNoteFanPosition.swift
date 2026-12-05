import Foundation

/// A shallow fan leaves the leading edge of every card clickable.
struct AgentNoteFanPosition: Equatable {
    static let cardSize = CGSize(width: 184, height: 244)
    static let statusButtonSize: CGFloat = 44
    static let statusButtonInset: CGFloat = 7

    let x: Double
    let y: Double
    let angle: Double

    init(index: Int, count: Int, width: Double) {
        let center = Double(max(count - 1, 0)) / 2
        let normalized = center == 0 ? 0 : (Double(index) - center) / center
        let spacing = count <= 1 ? 0 : min(136, max(0, width - 256) / Double(count - 1))
        self.x = (Double(index) - center) * spacing
        self.y = normalized * normalized * 32
        self.angle = normalized * 12
    }

    /// Use the fan's stable centers instead of the raised card's overlapping hit area.
    static func index(atX x: Double, count: Int, width: Double) -> Int? {
        (0..<count).min {
            abs(x - width / 2 - Self(index: $0, count: count, width: width).x)
                < abs(x - width / 2 - Self(index: $1, count: count, width: width).x)
        }
    }

    /// Status controls keep their hit area even beneath another card's paper.
    static func index(at point: CGPoint, count: Int, size: CGSize) -> Int? {
        let button = CGRect(
            x: cardSize.width - statusButtonInset - statusButtonSize,
            y: cardSize.height - statusButtonInset - statusButtonSize,
            width: statusButtonSize, height: statusButtonSize
        )
        for index in 0..<count {
            let position = Self(index: index, count: count, width: size.width)
            let angle = position.angle * .pi / 180
            let x = point.x - size.width / 2 - position.x
            let y = point.y - size.height / 2 - position.y - cardSize.height / 2
            // Undo the card's bottom-anchored rotation.
            let local = CGPoint(
                x: x * cos(angle) + y * sin(angle) + cardSize.width / 2,
                y: -x * sin(angle) + y * cos(angle) + cardSize.height
            )
            if button.contains(local) {
                return index
            }
        }
        return index(atX: point.x, count: count, width: size.width)
    }
}
