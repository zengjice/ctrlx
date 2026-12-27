import SwiftUI

/// Typography modifiers applying Apple's size-specific tracking and tabular
/// numeral conventions (*The Details of UI Typography*, WWDC 2020).
public extension View {
    /// Large metric/hero numeric display: tight negative tracking + tabular
    /// digits so live-updating values never jitter horizontally.
    func ctrlxDisplayMetricStyle() -> some View {
        font(.title2.weight(.semibold))
            .monospacedDigit()
            .tracking(-0.4)
    }

    /// Secondary numeric readout (percentages, byte counts, timestamps).
    func ctrlxNumericReadoutStyle() -> some View {
        monospacedDigit()
            .tracking(-0.1)
    }

    /// Small eyebrow/section label with subtle positive tracking for legibility.
    func ctrlxEyebrowStyle() -> some View {
        font(.caption.weight(.semibold))
            .tracking(0.3)
            .foregroundStyle(.secondary)
    }
}
