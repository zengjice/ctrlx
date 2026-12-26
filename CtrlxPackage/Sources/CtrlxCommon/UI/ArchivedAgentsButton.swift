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
            Label {
                Text("Archived Agents")
            } icon: {
                ToolbarBadgedSymbol(
                    symbol: .archivebox,
                    badge: badgeText.map { .count($0, tint: .secondary) }
                )
            }
        }
        .accessibilityValue(accessibilitySummary)
        .accessibilityIdentifier("archived-agents-open")
    }
}
