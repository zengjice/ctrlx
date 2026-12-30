import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowModelSettings: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    var projectID: UUID?
    let instance: AgentWorkflowInstance?
    var launchSpec: AgentWorkflowAgentLaunchSpec?
    var launchWorkingDirectory: String?
    var remoteHostStatus: AgentWorkflowProjectCatalog.HostStatus?
    @Binding var selection: AgentModelSelection?
    @State private var choosing = false

    static func followedWorkingDirectory(
        for roleID: UUID,
        in definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String],
        targetHostID: UUID? = nil,
        launchCatalogsByHostID: [UUID: AgentWorkflowLaunchCatalog] = [:]
    ) -> String? {
        let effectiveTargetHost = targetHostID ?? definition.hostID
        guard let source = definition.followDestinationSource(
            for: roleID,
            in: instances,
            targetHostIDOverride: targetHostID
        ) else {
            return nil
        }
        let isRemoteHost = effectiveTargetHost != definition.hostID
        switch source {
        case let .boundInstance(bound):
            if let targetHostID, bound.hostID != targetHostID {
                return nil
            }
            let trimmed = bound.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let .existingRoom(sessionRef, explicitDir):
            if let explicitDir, !explicitDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return explicitDir.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if isRemoteHost {
                if let matched = launchCatalogsByHostID[effectiveTargetHost]?.sessions.first(where: {
                    AgentWorkflowSessionReference($0.identity) == sessionRef
                }) {
                    let dir = matched.directory.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !dir.isEmpty { return dir }
                }
            } else if let dir = sessionDirectories[sessionRef]?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                return dir
            }
            if let live = instances.first(where: {
                $0.hostID == effectiveTargetHost
                    && AgentWorkflowSessionReference($0.workspacePane) == sessionRef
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
        sessionDirectories: [AgentWorkflowSessionReference: String],
        launchCatalogsByHostID: [UUID: AgentWorkflowLaunchCatalog] = [:]
    ) -> String? {
        guard let roleID, let spec = definition.launchSpec(for: roleID) else { return nil }
        let effectiveHostID = spec.hostID ?? definition.hostID
        if effectiveHostID != definition.hostID {
            if let explicit = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let workflowDir = definition.normalizedWorkingDirectoryInput {
                return workflowDir
            }
            switch spec.destination {
            case .existingRoom:
                if let selectedSession = spec.session {
                    if let matched = launchCatalogsByHostID[effectiveHostID]?.sessions.first(where: {
                        AgentWorkflowSessionReference($0.identity) == selectedSession
                    }) {
                        let dir = matched.directory.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !dir.isEmpty { return dir }
                    }
                    if let live = instances.first(where: {
                        $0.hostID == effectiveHostID
                            && AgentWorkflowSessionReference($0.workspacePane) == selectedSession
                            && !$0.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }) {
                        return live.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                return nil
            case .followBoundRole:
                return followedWorkingDirectory(
                    for: roleID,
                    in: definition,
                    instances: instances,
                    sessionDirectories: sessionDirectories,
                    targetHostID: effectiveHostID,
                    launchCatalogsByHostID: launchCatalogsByHostID
                )
            case .newRoom:
                return nil
            }
        }
        var effectiveSessionDirectories = sessionDirectories
        for instance in instances where instance.hostID == definition.hostID {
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
                AgentWorkflowModelSelectionView(
                    endpoint: endpoint,
                    hostID: hostID,
                    projectID: projectID,
                    remoteHostStatus: remoteHostStatus,
                    source: .instance(instance),
                    initial: selection
                ) {
                    selection = $0
                }
            } else if let launchSpec {
                AgentWorkflowModelSelectionView(
                    endpoint: endpoint,
                    hostID: hostID,
                    projectID: projectID,
                    remoteHostStatus: remoteHostStatus,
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
    let projectID: UUID?
    let remoteHostStatus: AgentWorkflowProjectCatalog.HostStatus?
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

    init(
        endpoint: AgentWorkflowEndpoint,
        hostID: UUID,
        projectID: UUID? = nil,
        remoteHostStatus: AgentWorkflowProjectCatalog.HostStatus? = nil,
        source: Source,
        initial: AgentModelSelection?,
        choose: @escaping (AgentModelSelection?) -> Void
    ) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.projectID = projectID
        self.remoteHostStatus = remoteHostStatus
        self.source = source
        self.choose = choose
        self._selection = State(initialValue: initial ?? .init(model: "", effort: nil))
    }

    static func modelLoadScopeKey(
        for source: Source,
        projectID: UUID? = nil,
        coordinatorHostID: UUID? = nil
    ) -> String {
        let projectKey = projectID?.uuidString ?? ""
        switch source {
        case let .instance(instance):
            return "instance|\(projectKey)|\(instance.hostID.uuidString)|\(instance.id.uuidString)|\(instance.processRuntimeID)|\(instance.conversationID)"
        case let .launchSpec(spec, workingDirectory):
            let effectiveHost = (spec.hostID ?? coordinatorHostID)?.uuidString ?? ""
            let trimmedProvider = spec.providerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let directoryKey = trimmedProvider.isEmpty
                ? (workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                : ""
            return "launch|\(projectKey)|\(effectiveHost)|\(spec.pluginID)|\(trimmedProvider)|\(directoryKey)"
        }
    }

    private var remoteStatusTaskKey: String {
        guard let status = remoteHostStatus else { return "" }
        return "\(status.hostID.uuidString)|\(status.isConnected)|\(status.isAuthorized)|\(status.supportsRemoteModels == true)"
    }

    private func remoteUnavailableError(for targetHostID: UUID) -> String? {
        guard targetHostID != hostID else { return nil }
        guard projectID != nil else {
            return "Choose a Project before loading models from a remote Host."
        }
        guard let status = remoteHostStatus, status.hostID == targetHostID else {
            return "Refresh the Project catalog to verify remote model support before loading models."
        }
        if !status.isConnected {
            return status.issue ?? "\(status.hostName) is offline."
        }
        if !status.isAuthorized {
            return status.issue ?? "Enable Project Workflow Delegation on \(status.hostName) in Settings → Remote Access."
        }
        if status.supportsRemoteModels != true {
            return "Update CtrlX on \(status.hostName) to load remote models and effort options."
        }
        return nil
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
                    } else if !selection.model.isEmpty {
                        LabeledContent("Saved model", value: selection.model + (selection.effort.map { " · \($0)" } ?? ""))
                            .accessibilityIdentifier("workflow-step-preserved-selection")
                        Text("Preserving the saved model and effort while remote model details are unavailable.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if loading {
                        ProgressView("Loading models…")
                    }
                    if let error {
                        Text(error).foregroundStyle(.red)
                    }
                    Button("Refresh models") { reloadToken += 1 }
                        .disabled(loading)
                        .accessibilityIdentifier("workflow-step-refresh-models")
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
            .task(id: "\(Self.modelLoadScopeKey(for: source, projectID: projectID, coordinatorHostID: hostID))|\(remoteStatusTaskKey)|\(reloadToken)") {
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
        let scopeKey = Self.modelLoadScopeKey(for: source, projectID: projectID, coordinatorHostID: hostID)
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
                let response: AgentWorkflowResponse
                if instance.hostID != hostID {
                    if let unavailable = remoteUnavailableError(for: instance.hostID) {
                        throw AgentWorkflowError(unavailable)
                    }
                    guard let projectID else {
                        throw AgentWorkflowError("Choose a Project before loading models from a remote Host.")
                    }
                    response = try await endpoint.request(
                        .remoteInstanceModels(
                            projectID: projectID,
                            targetHostID: instance.hostID,
                            instanceID: instance.id,
                            refresh: refresh,
                            expectedConversationID: instance.conversationID.isEmpty ? nil : instance.conversationID
                        ),
                        hostID: hostID
                    )
                } else {
                    response = try await endpoint.request(.models(instanceID: instance.id, refresh: refresh), hostID: hostID)
                }
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                guard
                    let value = response.modelSnapshot,
                    value.runtimeID == instance.processRuntimeID,
                    instance.conversationID.isEmpty || value.conversationID == nil || value.conversationID == instance.conversationID else {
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
                let effectiveTargetHost = spec.hostID ?? hostID
                let response: AgentWorkflowResponse
                if effectiveTargetHost != hostID {
                    if let unavailable = remoteUnavailableError(for: effectiveTargetHost) {
                        throw AgentWorkflowError(unavailable)
                    }
                    guard let projectID else {
                        throw AgentWorkflowError("Choose a Project before loading models from a remote Host.")
                    }
                    response = try await endpoint.request(
                        .remoteLaunchModelCatalog(
                            projectID: projectID,
                            targetHostID: effectiveTargetHost,
                            pluginID: spec.pluginID,
                            providerID: spec.providerID,
                            refresh: refresh,
                            workingDirectory: workingDirectory
                        ),
                        hostID: hostID
                    )
                } else {
                    response = try await endpoint.request(
                        .launchCatalog(
                            pluginID: spec.pluginID,
                            providerID: spec.providerID,
                            refresh: refresh,
                            workingDirectory: workingDirectory
                        ),
                        hostID: hostID
                    )
                }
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
            models = []
            loaded = false
            catalogWarning = nil
            unavailableReason = nil
            self.error = error.localizedDescription
        }
    }
}
