import SwiftUI

@MainActor
public struct PendingAttentionButton: View {
    let count: Int
    let hasQuestions: Bool
    let action: () -> Void

    public init(count: Int, hasQuestions: Bool, action: @escaping () -> Void) {
        self.count = count
        self.hasQuestions = hasQuestions
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 2) {
                (hasQuestions ? Symbols.questionmarkCircle : .bellFill).image
                    .foregroundStyle(count > 0 ? Color.accentColor : .primary)
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 3)
                        .foregroundStyle(.white)
                        .background(Color.accentColor, in: .capsule)
                        .fixedSize()
                }
            }
        }
        .accessibilityLabel("Needs Attention")
        .accessibilityValue("\(count) need attention" + (hasQuestions ? " · Questions waiting" : ""))
        .accessibilityIdentifier("attention-open")
    }
}
