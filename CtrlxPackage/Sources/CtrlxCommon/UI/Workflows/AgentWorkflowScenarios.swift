import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowScenarios: View {
    let hostID: UUID
    let apply: (AgentWorkflowDefinition, AgentWorkflowScenario) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(AgentWorkflowScenario.Group.allCases, id: \.rawValue) { group in
                    Section(group.rawValue) {
                        ForEach(AgentWorkflowScenario.allCases.filter { $0.group == group }) { scenario in
                            NavigationLink {
                                AgentWorkflowScenarioPreview(hostID: hostID, scenario: scenario) { definition in
                                    apply(definition, scenario)
                                    dismiss()
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(scenario.title).font(.headline)
                                    Text(scenario.goal)
                                    Text("\(group == .analysis ? "1 role" : "2 roles") · \(scenario.impact)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 3)
                            }.accessibilityIdentifier("workflow-scenario-\(scenario.id)")
                        }
                    }
                }
            }
            .navigationTitle("Scenario templates")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 600, minHeight: 480, idealHeight: 650)
        #endif
    }
}

@MainActor
private struct AgentWorkflowScenarioPreview: View {
    let hostID: UUID
    let scenario: AgentWorkflowScenario
    let apply: (AgentWorkflowDefinition) -> Void
    @State private var commit = false
    @State private var publish = false
    @State private var draft: AgentWorkflowDefinition?
    @State private var issue: String?

    var body: some View {
        Form {
            Section {
                Text(scenario.goal)
                Text(scenario.taskHint).foregroundStyle(.secondary)
                if scenario.group == .development {
                    Toggle("Commit reviewed changes locally", isOn: $commit)
                    Text("No automatic merge, push, installation or deployment.").font(.caption)
                } else if scenario == .release {
                    Toggle("Publish after human approval", isOn: $publish)
                    Text(publish ? "Requires the publisher's Git commit and SHA-256 hashes of local artifacts. Review the exact candidate on the Host or a paired Viewer before publishing once." : "Stops after candidate verification. Nothing is published.")
                        .font(.caption)
                } else {
                    Text("Read-only instructions. The Agent retains its existing tool permissions.").font(.caption)
                }
            }
            if let draft {
                Section("Workflow map") {
                    Text(draft.agents.map(\.name).joined(separator: " · "))
                    AgentWorkflowDiagram(definition: draft)
                    if let loop = draft.loop {
                        Text("Review repeats after repairs for up to \(loop.maximumRounds) rounds. Reviewer approval goes directly to \(commit ? "Commit" : "Delivery").")
                    }
                    ForEach(draft.nodes) { node in
                        DisclosureGroup(node.name) { Text(verbatim: node.input.text).textSelection(.enabled) }
                    }
                }
                Section("Expected result") { Text(scenario.deliverable) }
                Button("Use template") { apply(draft) }
                    .accessibilityIdentifier("workflow-apply-scenario")
            } else if let issue {
                Text(issue).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(scenario.title)
        .onChange(of: [commit, publish], initial: true) {
            do {
                draft = try scenario.definition(hostID: hostID, commit: commit, publish: publish)
            } catch {
                draft = nil
                issue = error.localizedDescription
            }
        }
    }
}

extension AgentWorkflowNode.Kind {
    var stepSymbol: Symbols {
        switch self {
        case .agent: .terminal
        case .content: .docTextFill
        case .approval: .shield
        }
    }

    var stepTitle: String {
        switch self {
        case .agent: "Agent"
        case .content: "Content"
        case .approval: "Human approval"
        }
    }
}
