import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowScenarios: View {
    let hostID: UUID
    var existingConfigurations: [AgentWorkflowDefinitionSummary] = []
    var startExisting: ((AgentWorkflowDefinitionSummary) -> Void)?
    let apply: (AgentWorkflowDefinition, AgentWorkflowScenario?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(AgentWorkflowScenario.Group.allCases, id: \.rawValue) { group in
                    Section(group.rawValue) {
                        ForEach(AgentWorkflowScenario.allCases.filter { $0.group == group }) { scenario in
                            NavigationLink {
                                AgentWorkflowScenarioPreview(
                                    hostID: hostID,
                                    scenario: scenario,
                                    existing: existingConfigurations.first { $0.scenarioID == scenario.id },
                                    startExisting: startExisting.map { start in { saved in
                                        start(saved)
                                        dismiss()
                                    } }
                                ) { definition in
                                    apply(definition, scenario)
                                    dismiss()
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(scenario.title).font(.headline)
                                        if existingConfigurations.contains(where: { $0.scenarioID == scenario.id }) {
                                            Text("Saved").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(scenario.goal)
                                    Text("\(group == .analysis ? "1 role" : "2 roles") · \(scenario.impact)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 3)
                            }.accessibilityIdentifier("workflow-scenario-\(scenario.id)")
                        }
                    }
                }
                Section("General") {
                    NavigationLink {
                        AgentWorkflowReviewTemplatePreview(hostID: hostID) { definition in
                            apply(definition, nil)
                            dismiss()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Develop, review and repair").font(.headline)
                            Text("Prepare the worktree, develop, review, judge findings, repair and commit.")
                            Text("2 roles · Edits code & merges worktree")
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 3)
                    }.accessibilityIdentifier("workflow-review-template")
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
    let existing: AgentWorkflowDefinitionSummary?
    let startExisting: ((AgentWorkflowDefinitionSummary) -> Void)?
    let apply: (AgentWorkflowDefinition) -> Void
    @State private var commit = false
    @State private var publish = false
    @State private var requiresArtifacts = true
    @State private var draft: AgentWorkflowDefinition?
    @State private var issue: String?

    var body: some View {
        Form {
            if let existing, let startExisting {
                Section("Already saved") {
                    Text("You already have “\(existing.name)” saved on this Host. Reuse it to avoid duplicate configurations, or create a separate copy below.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Start saved “\(existing.name)”…") { startExisting(existing) }
                        .accessibilityIdentifier("workflow-start-existing-scenario")
                }
            }
            Section {
                Text(scenario.goal)
                Text(scenario.taskHint).foregroundStyle(.secondary)
                if scenario.group == .development {
                    Toggle("Commit reviewed changes locally", isOn: $commit)
                    Text("No automatic merge, push, installation or deployment.").font(.caption)
                } else if scenario == .release {
                    Toggle("Publish after human approval", isOn: $publish)
                    if publish {
                        Toggle("Verify local Git HEAD and artifact SHA-256", isOn: $requiresArtifacts)
                        Text(requiresArtifacts
                            ? "Requires a clean tracked Git tree, the publisher's Git HEAD and SHA-256 hashes of 1–32 local artifacts. Verifier blockers loop back to Prepare candidate."
                            : "Skips local file and Git manifest checks for remote or container releases while keeping mandatory human approval and single publication.")
                            .font(.caption)
                    } else {
                        Text("Stops after candidate verification. Nothing is published.")
                            .font(.caption)
                    }
                } else {
                    Text("Read-only instructions. The Agent retains its existing tool permissions.").font(.caption)
                }
            }
            if let draft {
                Section("Workflow map") {
                    Text(draft.agents.map(\.name).joined(separator: " · "))
                    AgentWorkflowDiagram(definition: draft)
                    if let loop = draft.loop {
                        let target = draft.nodes.first { $0.id == loop.exitNodeID }?.name ?? "next phase"
                        Text("Repeats for up to \(loop.maximumRounds) rounds. Approval exits directly to \(target).")
                    }
                    ForEach(Array(draft.nodes.enumerated()), id: \.element.id) { index, node in
                        DisclosureGroup {
                            Text(verbatim: node.input.text).textSelection(.enabled)
                        } label: {
                            AgentWorkflowStepPreviewHeader(index: index, node: node, definition: draft)
                        }
                    }
                }
                Section("Expected result") { Text(scenario.deliverable) }
                Button(existing == nil ? "Use template" : "Create new copy from template") { apply(draft) }
                    .accessibilityIdentifier("workflow-apply-scenario")
            } else if let issue {
                Text(issue).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(scenario.title)
        .onChange(of: [commit, publish, requiresArtifacts], initial: true) {
            do {
                draft = try scenario.definition(hostID: hostID, commit: commit, publish: publish, requiresArtifacts: publish ? requiresArtifacts : true)
                issue = nil
            } catch {
                draft = nil
                issue = error.localizedDescription
            }
        }
    }
}

@MainActor
private struct AgentWorkflowReviewTemplatePreview: View {
    let hostID: UUID
    let apply: (AgentWorkflowDefinition) -> Void
    @State private var draft: AgentWorkflowDefinition

    init(hostID: UUID, apply: @escaping (AgentWorkflowDefinition) -> Void) {
        self.hostID = hostID
        self.apply = apply
        var definition = AgentWorkflowDefinition(name: "Develop, review and repair", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
        AgentWorkflowReviewTemplate.apply(to: &definition)
        definition.template = .init(scenarioID: "review-loop", version: 1)
        self._draft = State(initialValue: definition)
    }

    var body: some View {
        Form {
            Section {
                Text("General-purpose workflow with a worktree Prepare step, initial development, a Review/Judge/Repair loop up to 100 rounds, and local Commit on approval.")
                Text("Includes worktree branch merging in Prepare. Prefer the scenario templates above when you want baseline preservation and optional commits.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Workflow map") {
                Text(draft.agents.map(\.name).joined(separator: " · "))
                AgentWorkflowDiagram(definition: draft)
                ForEach(Array(draft.nodes.enumerated()), id: \.element.id) { index, node in
                    DisclosureGroup {
                        Text(verbatim: node.input.text.isEmpty ? "Receives the initial task and Prepare output." : node.input.text).textSelection(.enabled)
                    } label: {
                        AgentWorkflowStepPreviewHeader(index: index, node: node, definition: draft)
                    }
                }
            }
            Button("Use template") { apply(draft) }
                .accessibilityIdentifier("workflow-apply-review-template")
        }
        .formStyle(.grouped)
        .navigationTitle("Develop, review and repair")
    }
}

struct AgentWorkflowStepPreviewHeader: View {
    let index: Int
    let node: AgentWorkflowNode
    let definition: AgentWorkflowDefinition

    private var subtitle: String {
        if node.kind != .agent {
            return node.kind.stepTitle
        }
        let role = definition.agents.first { $0.id == node.agentInstanceID }?.name ?? "Agent"
        let mode = node.completion == .explicit ? "Multi-turn" : "Auto"
        return "\(role) · \(mode)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(index + 1). \(node.name)")
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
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
