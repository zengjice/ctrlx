import CtrlxServerCore
import CtrlxServerRuntime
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
                        WorkflowRetryLimitView(rule: rule)
                            .disabled(!settings.isWorkflowRetryEnabled(rule))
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
                    settings.workflowRetryLimits = [:]
                }
                .accessibilityIdentifier("workflow-retry-restore-defaults")
            } header: {
                Text("Automatic Retry")
            } footer: {
                Text("Applies to workflows, Orbie, Orbiters (including scheduled Bots), and verified delegated tasks on this Mac. Each rule has a retry limit (default 3) or unlimited retries. Delays repeat 10, 30, 60 seconds. Manual pauses, Stop Waiting, human terminal input, follow-ups, recorded command/file/tool activity, dispatched delegations, pending replies, unconfirmed submissions and expired authorization stop automatic retries. Authentication, permission and quota failures remain excluded. Unsupported location is disabled by default.")
            }
            .settingsAnchor(.workflowRetry)

            Section {
                Toggle(isOn: Binding(
                    get: { settings.workflowStallCheckInEnabled },
                    set: { settings.workflowStallCheckInEnabled = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Detect stalled workflow steps")
                        Text("Monitor running steps for prolonged silence and send structured progress check-ins when the Agent prompt is open.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("workflow-stall-enabled")

                HStack {
                    Text("Background-task silence (minutes)")
                    Spacer()
                    TextField(
                        "Background-task silence",
                        value: Binding(
                            get: { settings.workflowStallBackgroundMinutes },
                            set: { settings.workflowStallBackgroundMinutes = $0 }
                        ),
                        format: .number.grouping(.never)
                    )
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 72)
                    .accessibilityIdentifier("workflow-stall-background-minutes")
                    Stepper(
                        "Background-task silence",
                        value: Binding(
                            get: { settings.workflowStallBackgroundMinutes },
                            set: { settings.workflowStallBackgroundMinutes = $0 }
                        ),
                        in: AgentWorkflowStallConfiguration.minimumSilenceMinutes...AgentWorkflowStallConfiguration.maximumSilenceMinutes
                    )
                    .labelsHidden()
                }
                .disabled(!settings.workflowStallCheckInEnabled)

                HStack {
                    Text("General silence (minutes)")
                    Spacer()
                    TextField(
                        "General silence",
                        value: Binding(
                            get: { settings.workflowStallGeneralMinutes },
                            set: { settings.workflowStallGeneralMinutes = $0 }
                        ),
                        format: .number.grouping(.never)
                    )
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 72)
                    .accessibilityIdentifier("workflow-stall-general-minutes")
                    Stepper(
                        "General silence",
                        value: Binding(
                            get: { settings.workflowStallGeneralMinutes },
                            set: { settings.workflowStallGeneralMinutes = $0 }
                        ),
                        in: AgentWorkflowStallConfiguration.minimumSilenceMinutes...AgentWorkflowStallConfiguration.maximumSilenceMinutes
                    )
                    .labelsHidden()
                }
                .disabled(!settings.workflowStallCheckInEnabled)

                HStack {
                    Text("Max consecutive automatic check-ins")
                    Spacer()
                    TextField(
                        "Max consecutive automatic check-ins",
                        value: Binding(
                            get: { settings.workflowStallMaxCheckIns },
                            set: { settings.workflowStallMaxCheckIns = $0 }
                        ),
                        format: .number.grouping(.never)
                    )
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 72)
                    .accessibilityIdentifier("workflow-stall-max-checkins")
                    Stepper(
                        "Max consecutive automatic check-ins",
                        value: Binding(
                            get: { settings.workflowStallMaxCheckIns },
                            set: { settings.workflowStallMaxCheckIns = $0 }
                        ),
                        in: 0...AgentWorkflowStallConfiguration.maximumCheckIns
                    )
                    .labelsHidden()
                }
                .disabled(!settings.workflowStallCheckInEnabled)

                Button("Restore Defaults") {
                    settings.restoreWorkflowStallDefaults()
                }
                .accessibilityIdentifier("workflow-stall-restore-defaults")
            } header: {
                Text("Stall Detection & Progress Check-In")
            } footer: {
                Text("Automatic check-ins step up at 1x, 2x, 4x, and 6x the base silence interval (capped at 30 minutes unless your base silence is higher). Consecutive check-ins reset after verified independent progress or a confirmed manual Check progress, up to a safety limit of max(4x consecutive limit, 20) automatic check-ins per step in a round. Set max check-ins to 0 to alert without sending automatic messages. After the limit or if the Agent prompt is locked, CtrlX keeps the workflow running and alerts you to open the Agent tab.")
            }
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

struct WorkflowRetryLimitView: View {
    let rule: AgentWorkflowRetryRule
    @Environment(AppSettings.self) private var settings

    private var count: Binding<Int> {
        .init(
            get: { settings.workflowRetryLimit(for: rule) ?? AgentWorkflowRetryConfiguration.defaultLimit },
            set: { settings.setWorkflowRetryLimit($0, for: rule) }
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            Toggle("Unlimited retries", isOn: Binding(
                get: { settings.workflowRetryLimit(for: rule) == nil },
                set: { settings.setWorkflowRetryLimit($0 ? nil : AgentWorkflowRetryConfiguration.defaultLimit, for: rule) }
            ))
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("workflow-retry-unlimited-\(rule.rawValue)")
            Spacer()
            if settings.workflowRetryLimit(for: rule) != nil {
                Text("Retries")
                TextField("Retries", value: count, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 72)
                    .accessibilityLabel("\(rule.title) retry count")
                    .accessibilityIdentifier("workflow-retry-limit-\(rule.rawValue)")
                Stepper("Retries", value: count, in: 1...Int.max)
                    .labelsHidden()
                    .accessibilityIdentifier("workflow-retry-stepper-\(rule.rawValue)")
            }
        }
        .font(.caption)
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
