import SwiftUI

package struct DropInsertionIndicator: View {
    let axis: Axis

    package init(axis: Axis) {
        self.axis = axis
    }

    package var body: some View {
        Capsule().fill(Color.accentColor)
            .frame(width: axis == .horizontal ? 3 : nil, height: axis == .vertical ? 3 : nil)
            .padding(axis == .horizontal ? .vertical : .horizontal, axis == .horizontal ? 4 : 14)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
