import SwiftUI

/// Toolbar trigger for a Room's archived Agent tabs.
/// Uses optional cached count so rendering never issues extra network requests.
public struct ArchivedAgentsButton: View {
    private let count: Int?
    private let action: () -> Void

    public init(count: Int? = nil, action: @escaping () -> Void) {
        self.count = count
        self.action = action
    }

    private var badgeText: String? {
        guard let count, count > 0 else { return nil }
        return count > 99 ? "99+" : "\(count)"
    }

    private var accessibilitySummary: String {
        guard let count, count > 0 else { return "" }
        return count == 1 ? "1 archived agent" : "\(count) archived agents"
    }

    public var body: some View {
        Button(action: action) {
            Label("Archived Agents", symbol: .archivebox)
        }
        .overlay(alignment: .topTrailing) {
            if let badgeText {
                Text(badgeText)
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 14, minHeight: 14)
                    .background(Color.secondary, in: Capsule())
                    .offset(x: 4, y: -4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityValue(accessibilitySummary)
        .accessibilityIdentifier("archived-agents-open")
    }
}
