import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowModelSettings: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let instance: AgentWorkflowInstance?
    var launchSpec: AgentWorkflowAgentLaunchSpec?
    @Binding var selection: AgentModelSelection?
    @State private var choosing = false

    private var canChoose: Bool {
        instance != nil || launchSpec != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Model and effort…") { choosing = true }.disabled(!canChoose)
                .accessibilityIdentifier("workflow-model-open")
            if let selection {
                Text(selection.model + (selection.effort.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
                Button("Use current Agent settings") { self.selection = nil }
            } else if let launchSpec, instance == nil {
                Text("Uses the Agent's current model and effort. Launch preset (\(launchSpec.summaryText)) applies only when the Agent is first created; configure this step explicitly to switch back.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Uses the Agent's current model and effort.").font(.caption).foregroundStyle(.secondary)
            }
            Text("Applied before this step starts. The selection stays active until another step or you change it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $choosing) {
            if let instance {
                AgentWorkflowModelSelectionView(endpoint: endpoint, hostID: hostID, source: .instance(instance), initial: selection) {
                    selection = $0
                }
            } else if let launchSpec {
                AgentWorkflowModelSelectionView(endpoint: endpoint, hostID: hostID, source: .launchSpec(launchSpec), initial: selection) {
                    selection = $0
                }
            }
        }
    }
}

@MainActor
private struct AgentWorkflowModelSelectionView: View {
    enum Source {
        case instance(AgentWorkflowInstance)
        case launchSpec(AgentWorkflowAgentLaunchSpec)
    }

    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let source: Source
    let choose: (AgentModelSelection?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: AgentModelSelection
    @State private var models: [AgentModelOption] = []
    @State private var catalogWarning: String?
    @State private var unavailableReason: String?
    @State private var loaded = false
    @State private var loading = false
    @State private var error: String?

    init(endpoint: AgentWorkflowEndpoint, hostID: UUID, source: Source, initial: AgentModelSelection?, choose: @escaping (AgentModelSelection?) -> Void) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.source = source
        self.choose = choose
        self._selection = State(initialValue: initial ?? .init(model: "", effort: nil))
    }

    private var model: AgentModelOption? {
        models.first { $0.id == selection.model }
    }

    private var valid: Bool {
        guard let model else { return false }
        return selection.effort.map(model.efforts.contains) ?? true
    }

    private var inheritLabel: String {
        "Use current Agent settings"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Button(inheritLabel) { choose(nil)
                        dismiss()
                    }
                    .accessibilityIdentifier("workflow-model-inherit")
                    if loaded {
                        Picker("Model", selection: $selection.model) {
                            ForEach(models) { Text($0.name).tag($0.id) }
                            if model == nil, !selection.model.isEmpty {
                                Text("Unavailable · \(selection.model)").tag(selection.model)
                            }
                        }.accessibilityIdentifier("workflow-step-model")
                        if let model, !model.efforts.isEmpty {
                            Picker("Effort", selection: $selection.effort) {
                                Text("Use native setting").tag(String?.none)
                                ForEach(model.efforts, id: \.self) { Text($0).tag(Optional($0)) }
                            }.accessibilityIdentifier("workflow-step-effort")
                        }
                        if let warning = catalogWarning {
                            Text(warning).foregroundStyle(.orange)
                        }
                        if models.isEmpty, let reason = unavailableReason {
                            Text(reason).foregroundStyle(.secondary)
                        }
                    }
                    if loading {
                        ProgressView("Loading models…")
                    }
                    if let error {
                        Text(error).foregroundStyle(.red)
                    }
                    Button("Refresh models") { Task { await load(refresh: true) } }.disabled(loading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Step model")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.accessibilityIdentifier("workflow-model-cancel") }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use selection") { choose(selection)
                        dismiss()
                    }
                    .disabled(!valid || loading).accessibilityIdentifier("workflow-model-apply")
                }
            }
            .task { await load(refresh: false) }
            .onChange(of: selection.model) { _, _ in
                if let effort = selection.effort, model?.efforts.contains(effort) != true {
                    selection.effort = model?.defaultEffort
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 480, minHeight: 300)
        #endif
    }

    private func load(refresh: Bool) async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            switch source {
            case let .instance(instance):
                let response = try await endpoint.request(.models(instanceID: instance.id, refresh: refresh), hostID: hostID)
                guard let value = response.modelSnapshot, value.runtimeID == instance.processRuntimeID else {
                    throw AgentWorkflowError("The Agent changed. Refresh the Agent list before choosing a model.")
                }
                if selection.model.isEmpty {
                    selection = value.selection ?? value.models.first.map { .init(model: $0.id, effort: $0.defaultEffort) } ?? selection
                }
                models = value.models
                catalogWarning = value.catalogWarning
                unavailableReason = value.unavailableReason
                loaded = true
            case let .launchSpec(spec):
                let response = try await endpoint.request(
                    .launchCatalog(pluginID: spec.pluginID, providerID: spec.providerID, refresh: refresh),
                    hostID: hostID
                )
                guard let catalog = response.launchCatalog else {
                    throw AgentWorkflowError("The Host did not return a launch model catalog.")
                }
                let loadedModels = catalog.models ?? []
                if selection.model.isEmpty {
                    selection = spec.modelSelection
                        ?? loadedModels.first.map { .init(model: $0.id, effort: $0.defaultEffort) }
                        ?? selection
                }
                models = loadedModels
                catalogWarning = nil
                unavailableReason = catalog.modelsUnavailableReason
                loaded = true
            }
        } catch is CancellationError {
            return
        } catch { self.error = error.localizedDescription }
    }
}
