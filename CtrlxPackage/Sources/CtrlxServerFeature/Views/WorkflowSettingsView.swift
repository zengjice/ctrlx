import SwiftUI

struct WorkflowSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        Form {
            Section {
                ForEach(AgentWorkflowRetryRule.allCases) { rule in
                    VStack(alignment: .leading, spacing: 8) {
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
                        DisclosureGroup {
                            WorkflowRetryAgentTypesView(rule: rule, agents: agentTypes(for: rule))
                        } label: {
                            HStack {
                                Text("Agent types")
                                Spacer()
                                Text(scopeDescription(for: rule)).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                        }
                        .accessibilityIdentifier("workflow-retry-types-\(rule.rawValue)")
                    }
                }
                Button("Restore Defaults") {
                    settings.workflowRetryRuleOverrides = [:]
                    settings.workflowRetryAgentTypes = [:]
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

    private func scopeDescription(for rule: AgentWorkflowRetryRule) -> String {
        guard let types = settings.workflowRetryAgentTypes(for: rule) else { return "All types (default)" }
        if types.isEmpty {
            return "No types selected"
        }
        return types.count == 1 ? "1 type selected" : "\(types.count) types selected"
    }

    private func agentTypes(for rule: AgentWorkflowRetryRule) -> [AppCoordinator.AgentPluginEntry] {
        let agents = coordinator.agentPluginList()
        let known = Set(agents.map(\.id))
        let unavailable = (settings.workflowRetryAgentTypes(for: rule) ?? []).subtracting(known).sorted()
        return agents + unavailable.map { .init(id: $0, name: $0) }
    }
}

struct WorkflowRetryAgentTypesView: View {
    let rule: AgentWorkflowRetryRule
    let agents: [AppCoordinator.AgentPluginEntry]
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("All types (default)", isOn: Binding(
                get: { settings.workflowRetryAgentTypes(for: rule) == nil },
                set: { settings.setWorkflowRetryAgentTypes($0 ? nil : [], for: rule) }
            ))
            .toggleStyle(.button)
            .accessibilityIdentifier("workflow-retry-all-types-\(rule.rawValue)")
            LazyVGrid(columns: [.init(.adaptive(minimum: 140), alignment: .leading)], alignment: .leading) {
                ForEach(agents) { agent in
                    Toggle(agent.name, isOn: Binding(
                        get: { settings.workflowRetryAgentTypes(for: rule)?.contains(agent.id) ?? true },
                        set: { settings.setWorkflowRetryAgentSelected($0, pluginID: agent.id, for: rule, allPluginIDs: Set(agents.map(\.id))) }
                    ))
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("workflow-retry-type-\(rule.rawValue)-\(agent.id)")
                }
            }
            if settings.workflowRetryAgentTypes(for: rule)?.isEmpty == true {
                Text("No Agent types selected. This rule will not trigger retries.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }
}
