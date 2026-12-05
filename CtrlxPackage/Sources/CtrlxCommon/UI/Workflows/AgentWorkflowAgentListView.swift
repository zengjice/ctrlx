import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
struct AgentWorkflowAgentListView: View {
    let endpoint: AgentWorkflowEndpoint
    let pane: WorkspacePaneIdentity
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var overview: AgentWorkflowOverview?
    @State private var starting: AgentWorkflowDefinitionSummary?
    @State private var loading = false
    @State private var error: String?
    @Dependency(\.continuousClock) private var clock

    private var configurations: [AgentWorkflowDefinitionSummary] {
        guard let overview else { return [] }
        let id = AgentID(hostID: overview.hostID, paneID: pane.paneID)
        return overview.definitions.filter { $0.agentIDs?.contains(id) == true }
    }

    private var activeRuns: [AgentWorkflowRunSummary] {
        overview?.runs.filter { !$0.status.isTerminal } ?? []
    }

    private var currentRuns: [AgentWorkflowRunSummary] {
        guard let overview else { return [] }
        let id = AgentID(hostID: overview.hostID, paneID: pane.paneID)
        return activeRuns.filter { $0.agentIDs?.contains(id) == true }
    }

    private func blockingRun(_ definition: AgentWorkflowDefinitionSummary) -> AgentWorkflowRunSummary? {
        let agents = Set(definition.agentIDs ?? [])
        return activeRuns.first { $0.definitionID == definition.id || !agents.isDisjoint(with: $0.agentIDs ?? []) }
    }

    var body: some View {
        List {
            if let overview {
                Section("Current run") {
                    ForEach(currentRuns) { run in
                        AgentWorkflowListLink(destination: .run(route: endpoint.id, hostID: overview.hostID, id: run.id), navigation: navigation) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(run.name)
                                Text("\(run.status.title) · Round \(run.round)").font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("workflow-agent-run-\(run.id)")
                    }
                    if currentRuns.isEmpty {
                        Text("This Agent has no active workflow.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(configurations) { definition in
                        let blocking = blockingRun(definition)
                        Button { starting = definition } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(definition.name)
                                    Text(blocking.map { "Unavailable · \($0.name) · \($0.status.title)" } ?? "\(definition.nodeCount) steps · Start workflow")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Symbols.playFill.image
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(blocking == nil ? Color.primary : Color.secondary)
                        .disabled(blocking != nil || error != nil || !endpoint.isConnected)
                        .accessibilityIdentifier("workflow-agent-start-\(definition.id)")
                    }
                    if configurations.isEmpty {
                        Text("No saved workflows assign a role to this Agent.").foregroundStyle(.secondary)
                    }
                } header: { Text("Participating workflows") } footer: {
                    Text("An Agent can belong to only one active run. Paused runs still reserve their Agents. Select an available configuration to review its task and roles before starting.")
                }
            } else if !endpoint.isConnected {
                Text("Connect to the Host to list this Agent's workflows.").foregroundStyle(.secondary)
            } else if error == nil {
                ProgressView("Loading workflows…")
            }
            if overview != nil, !endpoint.isConnected {
                Section { Text("Host offline · showing the last received state").foregroundStyle(.secondary) }
            }
            if let error {
                Section { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            }
        }
        .navigationTitle("Agent workflows")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await refresh() } } label: { Label("Refresh", symbol: .arrowClockwise) }
                    .disabled(loading || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-agent-refresh")
            }
        }
        .refreshable { await refresh() }
        .sheet(item: $starting, onDismiss: { Task { await refresh() } }) { definition in
            if let overview {
                AgentWorkflowStartView(endpoint: endpoint, hostID: overview.hostID, definitionID: definition.id, navigation: navigation, openAgent: openAgent)
            }
        }
        .task(id: "\(scenePhase):\(endpoint.isConnected)") {
            guard scenePhase == .active, endpoint.isConnected else { return }
            while !Task.isCancelled {
                await refresh()
                do { try await clock.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func refresh() async {
        guard !loading, starting == nil else { return }
        loading = true
        defer { loading = false }
        do {
            let value = try await endpoint.overview(hostID: overview?.hostID)
            guard value.definitions.allSatisfy({ $0.agentIDs != nil }), value.runs.allSatisfy({ $0.agentIDs != nil }) else {
                throw AgentWorkflowError("Update the Host to list this Agent's participating workflows.")
            }
            try Task.checkCancellation()
            overview = value
            error = nil
        } catch is CancellationError {
            // Navigation and connection changes cancel the old read.
        } catch {
            if !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }
}
