import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowModelSettings: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let instance: AgentWorkflowInstance?
    var launchSpec: AgentWorkflowAgentLaunchSpec?
    var launchWorkingDirectory: String?
    @Binding var selection: AgentModelSelection?
    @State private var choosing = false

    static func followedWorkingDirectory(
        for roleID: UUID,
        in definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String]
    ) -> String? {
        guard let source = definition.followDestinationSource(for: roleID, in: instances) else {
            return nil
        }
        switch source {
        case let .boundInstance(bound):
            let trimmed = bound.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let .existingRoom(sessionRef, explicitDir):
            if let explicitDir, !explicitDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return explicitDir.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let dir = sessionDirectories[sessionRef]?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                return dir
            }
            if let live = instances.first(where: {
                AgentWorkflowSessionReference($0.workspacePane) == sessionRef
                    && !$0.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                return live.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        case let .explicitDirectory(dir):
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func resolvedLaunchWorkingDirectory(
        for roleID: UUID?,
        in definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String]
    ) -> String? {
        guard let roleID, definition.launchSpec(for: roleID) != nil else { return nil }
        var effectiveSessionDirectories = sessionDirectories
        for instance in instances {
            let ref = AgentWorkflowSessionReference(instance.workspacePane)
            let existing = effectiveSessionDirectories[ref]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = instance.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            if existing == nil || existing?.isEmpty == true, !candidate.isEmpty {
                effectiveSessionDirectories[ref] = candidate
            }
        }
        let resolved = definition.resolvedWorkingDirectory(
            for: roleID,
            in: instances,
            sessionDirectories: effectiveSessionDirectories
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (resolved?.isEmpty == false) ? resolved : nil
    }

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
                AgentWorkflowModelSelectionView(
                    endpoint: endpoint,
                    hostID: hostID,
                    source: .launchSpec(launchSpec, workingDirectory: launchWorkingDirectory),
                    initial: selection
                ) {
                    selection = $0
                }
            }
        }
    }
}

@MainActor
private struct AgentWorkflowModelSelectionView: View {
    enum Source: Equatable {
        case instance(AgentWorkflowInstance)
        case launchSpec(AgentWorkflowAgentLaunchSpec, workingDirectory: String?)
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
    @State private var reloadToken = 0
    @State private var requestGeneration = 0
    @State private var loadedScopeKey: String?
    @State private var autoSeededSelection: AgentModelSelection?

    init(endpoint: AgentWorkflowEndpoint, hostID: UUID, source: Source, initial: AgentModelSelection?, choose: @escaping (AgentModelSelection?) -> Void) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.source = source
        self.choose = choose
        self._selection = State(initialValue: initial ?? .init(model: "", effort: nil))
    }

    static func modelLoadScopeKey(for source: Source) -> String {
        switch source {
        case let .instance(instance):
            return "instance|\(instance.id.uuidString)|\(instance.processRuntimeID)"
        case let .launchSpec(spec, workingDirectory):
            let trimmedProvider = spec.providerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let directoryKey = trimmedProvider.isEmpty
                ? (workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                : ""
            return "launch|\(spec.pluginID)|\(trimmedProvider)|\(directoryKey)"
        }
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
                        if let model, !model.efforts.isEmpty || (selection.effort?.isEmpty == false) {
                            Picker("Effort", selection: $selection.effort) {
                                Text("Use native setting").tag(String?.none)
                                ForEach(model.efforts, id: \.self) { Text($0).tag(Optional($0)) }
                                if let effort = selection.effort, !effort.isEmpty, !model.efforts.contains(effort) {
                                    Text("Unavailable · \(effort)").tag(Optional(effort))
                                }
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
                    Button("Refresh models") { reloadToken += 1 }.disabled(loading)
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
            .task(id: "\(Self.modelLoadScopeKey(for: source))|\(reloadToken)") {
                await load(refresh: reloadToken > 0)
            }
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
        let scopeKey = Self.modelLoadScopeKey(for: source)
        requestGeneration += 1
        let generation = requestGeneration
        if loadedScopeKey != scopeKey {
            loadedScopeKey = scopeKey
            models = []
            loaded = false
            catalogWarning = nil
            unavailableReason = nil
            if let seeded = autoSeededSelection, selection == seeded {
                selection = .init(model: "", effort: nil)
                autoSeededSelection = nil
            }
        }
        loading = true
        error = nil
        defer {
            if generation == requestGeneration {
                loading = false
            }
        }
        do {
            switch source {
            case let .instance(instance):
                let response = try await endpoint.request(.models(instanceID: instance.id, refresh: refresh), hostID: hostID)
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                guard let value = response.modelSnapshot, value.runtimeID == instance.processRuntimeID else {
                    throw AgentWorkflowError("The Agent changed. Refresh the Agent list before choosing a model.")
                }
                if selection.model.isEmpty {
                    let seeded = value.selection ?? value.models.first.map { .init(model: $0.id, effort: $0.defaultEffort) } ?? selection
                    selection = seeded
                    autoSeededSelection = seeded.model.isEmpty ? nil : seeded
                }
                models = value.models
                catalogWarning = value.catalogWarning
                unavailableReason = value.unavailableReason
                loaded = true
            case let .launchSpec(spec, workingDirectory):
                let response = try await endpoint.request(
                    .launchCatalog(
                        pluginID: spec.pluginID,
                        providerID: spec.providerID,
                        refresh: refresh,
                        workingDirectory: workingDirectory
                    ),
                    hostID: hostID
                )
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                guard let catalog = response.launchCatalog else {
                    throw AgentWorkflowError("The Host did not return a launch model catalog.")
                }
                let loadedModels = catalog.models ?? []
                if selection.model.isEmpty {
                    let seeded = spec.modelSelection
                        ?? loadedModels.first.map { .init(model: $0.id, effort: $0.defaultEffort) }
                        ?? selection
                    selection = seeded
                    autoSeededSelection = seeded.model.isEmpty ? nil : seeded
                }
                models = loadedModels
                catalogWarning = nil
                unavailableReason = catalog.modelsUnavailableReason
                loaded = true
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            self.error = error.localizedDescription
        }
    }
}
