import SwiftUI

/// Control-ownership toggle shared by Browser and Simulator.
/// Shows explicit Controlling vs View Only state so touch users never rely on
/// macOS hover tooltips to know whether input reaches the Host surface.
struct RemoteControlButton: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let title: String
    let isControlled: Bool
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                (isControlled ? Symbols.handTapFill : Symbols.eye).image
                    .font(.caption.weight(.semibold))
                Text(isControlled ? "Controlling" : "View Only")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(isControlled ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            #if os(iOS)
                .frame(minHeight: 36)
            #endif
                .background(
                    Capsule()
                        .fill(isControlled ? CtrlxColors.brandCopperFill : Color.secondary.opacity(contrast == .increased ? 0.22 : 0.12))
                )
                .overlay {
                    if contrast == .increased {
                        Capsule()
                            .strokeBorder(isControlled ? Color.clear : Color.primary.opacity(0.45), lineWidth: 1.25)
                    }
                }
            #if os(iOS)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.ctrlxPressable(pressedScale: 0.96))
        .disabled(isDisabled)
        .help("\(isControlled ? "Controlling" : "Read Only") · \(title)")
        .accessibilityLabel(title)
        .accessibilityValue(isControlled ? "Controlling" : "Read Only")
    }
}
