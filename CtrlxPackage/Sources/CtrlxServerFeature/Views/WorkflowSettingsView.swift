import SwiftUI

struct WorkflowSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Form {
            Section {
                ForEach(AgentWorkflowRetryRule.allCases) { rule in
                    Toggle(isOn: Binding(
                        get: { settings.isWorkflowRetryEnabled(rule) },
                        set: { settings.setWorkflowRetryEnabled($0, for: rule) }
                    )) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rule.title)
                            Text(rule.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .accessibilityIdentifier("workflow-retry-\(rule.rawValue)")
                }
                Button("Restore Defaults") {
                    settings.workflowRetryRuleOverrides = [:]
                }
                .accessibilityIdentifier("workflow-retry-restore-defaults")
            } header: {
                Text("Automatic Retry")
            } footer: {
                Text("Applies to workflows run on this Mac. Verified failed steps retry after 10, 30 and 60 seconds, up to three times. Manual pauses, pending replies and unconfirmed submissions are not retried. Authentication, permission and quota failures remain excluded. Unsupported location is disabled by default.")
            }
            .settingsAnchor(.workflowRetry)
        }
        .formStyle(.grouped)
    }
}
