import Foundation

/// A shallow fan leaves the leading edge of every card clickable.
struct AgentNoteFanPosition: Equatable {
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
}
