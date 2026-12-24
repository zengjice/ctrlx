import CtrlxNetworking
import SwiftUI

/// Aggregated active and attention-needed workflow counts across visible panes.
public struct WorkflowEntrySummary: Equatable, Sendable {
    private struct RunKey: Hashable {
        let hostID: UUID
        let runID: UUID
    }

    public let activeCount: Int
    public let attentionCount: Int

    public init(activeCount: Int = 0, attentionCount: Int = 0) {
        self.activeCount = max(0, activeCount)
        self.attentionCount = min(max(0, attentionCount), max(0, activeCount))
    }

    public init(statuses: [AgentWorkflowPaneStatus]) {
        var activeByRun: [RunKey: Bool] = [:]
        for status in statuses where !status.status.isTerminal {
            let key = RunKey(hostID: status.hostID, runID: status.runID)
            let needsAttention = status.needsAttention || status.awaitingStepCompletion == true || status.stalled == true
            activeByRun[key] = (activeByRun[key] ?? false) || needsAttention
        }
        self.activeCount = activeByRun.count
        self.attentionCount = activeByRun.values.count { $0 }
    }

    public var hasAttention: Bool {
        attentionCount > 0
    }

    public var hasActive: Bool {
        activeCount > 0
    }

    public var badgeCount: Int {
        hasAttention ? attentionCount : activeCount
    }

    public var accessibilityValue: String {
        if attentionCount > 0, activeCount > attentionCount {
            "\(attentionCount) need attention, \(activeCount) active"
        } else if attentionCount > 0 {
            "\(attentionCount) need attention"
        } else if activeCount > 0 {
            "\(activeCount) active"
        } else {
            "No active workflows"
        }
    }
}

@MainActor
public struct WorkflowEntryButton: View {
    let summary: WorkflowEntrySummary
    let action: () -> Void

    public init(summary: WorkflowEntrySummary, action: @escaping () -> Void) {
        self.summary = summary
        self.action = action
    }

    private var badgeColor: Color {
        summary.hasAttention ? .orange : .accentColor
    }

    public var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 2) {
                Symbols.flowchart.image
                    .foregroundStyle(summary.hasActive ? badgeColor : .primary)
                if summary.badgeCount > 0 {
                    Text(summary.badgeCount > 99 ? "99+" : String(summary.badgeCount))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 3)
                        .foregroundStyle(.white)
                        .background(badgeColor, in: .capsule)
                        .fixedSize()
                }
            }
        }
        .accessibilityLabel("Workflows")
        .accessibilityValue(summary.accessibilityValue)
        .accessibilityIdentifier("workflows-open")
    }
}
