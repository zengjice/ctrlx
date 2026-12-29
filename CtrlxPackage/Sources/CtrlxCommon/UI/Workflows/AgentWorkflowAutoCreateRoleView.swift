import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowAutoCreateRoleView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let role: AgentWorkflowParticipant
    let initial: AgentWorkflowAgentLaunchSpec?
    var workflowWorkingDirectory: String?
    var followedWorkingDirectory: String?
    var allowsRemoval = true
    let onSave: (AgentWorkflowAgentLaunchSpec?) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var pluginID: String
    @State private var providerID: String?
    @State private var modelID: String
    @State private var effort: String?
    @State private var destination: AgentWorkflowAgentLaunchSpec.Destination
    @State private var session: AgentWorkflowSessionReference?
    @State private var workingDirectory: String
    @State private var roomName: String
    @State private var catalog: AgentWorkflowLaunchCatalog?
    @State private var models: [AgentModelOption] = []
    @State private var modelsUnavailableReason: String?
    @State private var loadingCatalog = false
    @State private var loadingModels = false
    @State private var modelReloadToken = 0
    @State private var loadedModelScopeKey: String?
    @State private var modelRequestGeneration = 0
    @State private var error: String?

    static func showsProviderPicker(
        providers: [AgentWorkflowLaunchCatalog.Engine.Provider],
        selectedProviderID: String?
    ) -> Bool {
        if !providers.isEmpty {
            return true
        }
        guard let selectedProviderID, !selectedProviderID.isEmpty else {
            return false
        }
        return true
    }

    static func effectiveModelWorkingDirectory(
        roleWorkingDirectory: String,
        workflowWorkingDirectory: String?,
        destination: AgentWorkflowAgentLaunchSpec.Destination,
        selectedSession: AgentWorkflowSessionReference?,
        sessions: [AgentWorkflowLaunchCatalog.Session],
        followedWorkingDirectory: String? = nil
    ) -> String? {
        let trimmedRole = roleWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRole.isEmpty {
            return trimmedRole
        }
        if let trimmedWorkflow = workflowWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedWorkflow.isEmpty {
            return trimmedWorkflow
        }
        switch destination {
        case .existingRoom:
            if let selectedSession,
               let matched = sessions.first(where: { AgentWorkflowSessionReference($0.identity) == selectedSession }) {
                let trimmedSessionDir = matched.directory.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedSessionDir.isEmpty {
                    return trimmedSessionDir
                }
            }
        case .followBoundRole:
            if let trimmedFollowed = followedWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmedFollowed.isEmpty {
                return trimmedFollowed
            }
        case .newRoom:
            break
        }
        return nil
    }

    static func modelLoadScopeKey(
        pluginID: String,
        providerID: String?,
        effectiveDirectory: String?
    ) -> String {
        let directoryKey = (providerID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? ""
            : (effectiveDirectory ?? "")
        return "\(pluginID)|\(providerID ?? "")|\(directoryKey)"
    }

    static func modelLoadTaskID(
        pluginID: String,
        providerID: String?,
        effectiveDirectory: String?,
        reloadToken: Int
    ) -> String {
        "\(modelLoadScopeKey(pluginID: pluginID, providerID: providerID, effectiveDirectory: effectiveDirectory))|\(reloadToken)"
    }

    init(
        endpoint: AgentWorkflowEndpoint,
        hostID: UUID,
        role: AgentWorkflowParticipant,
        initial: AgentWorkflowAgentLaunchSpec?,
        workflowWorkingDirectory: String? = nil,
        followedWorkingDirectory: String? = nil,
        allowsRemoval: Bool = true,
        onSave: @escaping (AgentWorkflowAgentLaunchSpec?) -> Void
    ) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.role = role
        self.initial = initial
        self.workflowWorkingDirectory = workflowWorkingDirectory
        self.followedWorkingDirectory = followedWorkingDirectory
        self.allowsRemoval = allowsRemoval
        self.onSave = onSave
        self._pluginID = State(initialValue: initial?.pluginID ?? "")
        self._providerID = State(initialValue: initial?.providerID)
        self._modelID = State(initialValue: initial?.modelSelection?.model ?? "")
        self._effort = State(initialValue: initial?.modelSelection?.effort)
        self._destination = State(initialValue: initial?.destination ?? .followBoundRole)
        self._session = State(initialValue: initial?.session)
        self._workingDirectory = State(initialValue: initial?.workingDirectory ?? "")
        self._roomName = State(initialValue: initial?.roomName ?? "")
    }

    private var engines: [AgentWorkflowLaunchCatalog.Engine] {
        catalog?.engines ?? []
    }

    private var sessions: [AgentWorkflowLaunchCatalog.Session] {
        catalog?.sessions ?? []
    }

    private var selectedEngine: AgentWorkflowLaunchCatalog.Engine? {
        engines.first { $0.id == pluginID }
    }

    private var selectedModel: AgentModelOption? {
        models.first { $0.id == modelID }
    }

    private var builtSpec: AgentWorkflowAgentLaunchSpec? {
        let trimmedPlugin = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPlugin.isEmpty else { return nil }
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelSelection: AgentModelSelection? = if !trimmedModel.isEmpty {
            AgentModelSelection(model: trimmedModel, effort: trimmedEffort?.isEmpty == false ? trimmedEffort : nil)
        } else {
            nil
        }
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRoom = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentWorkflowAgentLaunchSpec(
            pluginID: trimmedPlugin,
            providerID: providerID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? providerID : nil,
            modelSelection: modelSelection,
            destination: destination,
            session: destination == .existingRoom ? session : nil,
            workingDirectory: trimmedDir.isEmpty ? nil : trimmedDir,
            roomName: destination == .newRoom && !trimmedRoom.isEmpty ? trimmedRoom : nil
        )
    }

    private var normalizedWorkflowDirectory: String? {
        guard let trimmed = workflowWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var effectiveModelWorkingDirectory: String? {
        Self.effectiveModelWorkingDirectory(
            roleWorkingDirectory: workingDirectory,
            workflowWorkingDirectory: workflowWorkingDirectory,
            destination: destination,
            selectedSession: session,
            sessions: sessions,
            followedWorkingDirectory: followedWorkingDirectory
        )
    }

    private var validationError: String? {
        guard let spec = builtSpec else {
            return "Choose an Agent engine."
        }
        do {
            try spec.validate(fallbackWorkingDirectory: normalizedWorkflowDirectory)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Agent") {
                    if loadingCatalog && catalog == nil {
                        ProgressView("Loading engines…")
                    } else if engines.isEmpty && pluginID.isEmpty {
                        Text("No workflow-capable Agent engines are available on this Host.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Engine", selection: $pluginID) {
                            if pluginID.isEmpty {
                                Text("Choose an engine").tag("")
                            }
                            ForEach(engines) { engine in
                                Text(engine.name).tag(engine.id)
                            }
                            if !pluginID.isEmpty && selectedEngine == nil {
                                Text("Unavailable · \(pluginID)").tag(pluginID)
                            }
                        }
                        .accessibilityIdentifier("workflow-autocreate-engine")
                        if let issue = selectedEngine?.unavailableReason {
                            Text(issue).font(.caption).foregroundStyle(.orange)
                        }
                        let providers = selectedEngine?.providers ?? []
                        if Self.showsProviderPicker(providers: providers, selectedProviderID: providerID) {
                            Picker("Provider", selection: $providerID) {
                                Text("Engine default").tag(String?.none)
                                ForEach(providers) { provider in
                                    Text(provider.name).tag(Optional(provider.id))
                                }
                                if let providerID, !providers.contains(where: { $0.id == providerID }) {
                                    Text(AgentForkPanel.fallbackProviderDisplayName(for: providerID, pluginID: pluginID))
                                        .tag(Optional(providerID))
                                }
                            }
                            .accessibilityIdentifier("workflow-autocreate-provider")
                        }
                    }
                }

                if !pluginID.isEmpty {
                    Section("Model & effort") {
                        if selectedEngine?.supportsLaunchModelSelection != false {
                            Picker("Model", selection: $modelID) {
                                Text("Use engine default").tag("")
                                ForEach(models) { option in
                                    Text(option.name).tag(option.id)
                                }
                                if !modelID.isEmpty && selectedModel == nil {
                                    Text("Configured · \(modelID)").tag(modelID)
                                }
                            }
                            .accessibilityIdentifier("workflow-autocreate-model")
                            if let selectedModel, !selectedModel.efforts.isEmpty || (effort?.isEmpty == false) {
                                Picker("Effort", selection: $effort) {
                                    Text("Use engine default").tag(String?.none)
                                    ForEach(selectedModel.efforts, id: \.self) { level in
                                        Text(level).tag(Optional(level))
                                    }
                                    if let effort, !effort.isEmpty, !selectedModel.efforts.contains(effort) {
                                        Text("Configured · \(effort)").tag(Optional(effort))
                                    }
                                }
                                .accessibilityIdentifier("workflow-autocreate-effort")
                            } else if selectedModel == nil, let effort, !effort.isEmpty {
                                LabeledContent("Effort", value: effort)
                                    .accessibilityIdentifier("workflow-autocreate-preserved-effort")
                                Text("Preserving the saved effort setting while model details are unavailable.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if loadingModels {
                                ProgressView("Loading models…")
                            }
                            if let reason = modelsUnavailableReason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                            Button("Refresh models") { modelReloadToken += 1 }
                                .disabled(loadingModels)
                                .accessibilityIdentifier("workflow-autocreate-refresh-models")
                        } else {
                            Text("This engine uses its native default model on launch.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Destination") {
                    Picker("Room", selection: $destination) {
                        ForEach(AgentWorkflowAgentLaunchSpec.Destination.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .accessibilityIdentifier("workflow-autocreate-destination")

                    switch destination {
                    case .followBoundRole:
                        TextField("Working directory override (optional)", text: $workingDirectory)
                            .accessibilityIdentifier("workflow-autocreate-directory")
                        if let target = normalizedWorkflowDirectory {
                            Text("Defaults to the workflow target directory (\(target)) unless overridden above. Creates a fresh Agent tab in the bound role's Room.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Creates a fresh Agent tab in the bound role's Room and working directory when this role is first reached. The tab stays open after the run finishes.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    case .existingRoom:
                        Picker("Target Room", selection: $session) {
                            Text("Choose a Room").tag(AgentWorkflowSessionReference?.none)
                            ForEach(sessions) { item in
                                Text(item.name).tag(Optional(AgentWorkflowSessionReference(item.identity)))
                            }
                            if let session, !sessions.contains(where: { AgentWorkflowSessionReference($0.identity) == session }) {
                                Text("Unavailable Room").tag(Optional(session))
                            }
                        }
                        .accessibilityIdentifier("workflow-autocreate-room")
                        TextField("Working directory override (optional)", text: $workingDirectory)
                            .accessibilityIdentifier("workflow-autocreate-directory")
                        if let target = normalizedWorkflowDirectory {
                            Text("Defaults to the workflow target directory (\(target)) inside the selected Room unless overridden above.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Creates a fresh Agent tab inside the selected Room when this role is first reached.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    case .newRoom:
                        TextField("Room name (optional)", text: $roomName)
                            .accessibilityIdentifier("workflow-autocreate-room-name")
                        TextField(
                            normalizedWorkflowDirectory == nil ? "Working directory" : "Working directory (defaults to workflow target)",
                            text: $workingDirectory
                        )
                        .accessibilityIdentifier("workflow-autocreate-directory")
                        if let target = normalizedWorkflowDirectory {
                            Text("Leaves room creation in the workflow target directory (\(target)) when blank.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Creates a new Room and Agent tab in this directory when this role is first reached.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if let validationError {
                    Section {
                        Text(validationError).font(.caption).foregroundStyle(.secondary)
                    }
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }

                if allowsRemoval, initial != nil {
                    Section {
                        Button("Remove auto-create", role: .destructive) {
                            onSave(nil)
                            dismiss()
                        }
                        .accessibilityIdentifier("workflow-autocreate-remove")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Auto-create · \(role.name)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("workflow-autocreate-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let spec = builtSpec {
                            onSave(spec)
                            dismiss()
                        }
                    }
                    .disabled(builtSpec == nil || validationError != nil)
                    .accessibilityIdentifier("workflow-autocreate-save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 460, idealHeight: 560)
        #endif
        .task { await loadInitialCatalog() }
        .task(id: Self.modelLoadTaskID(
            pluginID: pluginID,
            providerID: providerID,
            effectiveDirectory: effectiveModelWorkingDirectory,
            reloadToken: modelReloadToken
        )) {
            guard !pluginID.isEmpty else {
                models = []
                loadedModelScopeKey = nil
                modelsUnavailableReason = nil
                return
            }
            await loadModels(refresh: modelReloadToken > 0)
        }
        .onChange(of: pluginID) { oldValue, newValue in
            guard !oldValue.isEmpty, oldValue != newValue else { return }
            providerID = selectedEngine?.defaultProviderID
            modelID = ""
            effort = nil
        }
        .onChange(of: providerID) { oldValue, newValue in
            guard oldValue != newValue, catalog != nil else { return }
            modelID = ""
            effort = nil
        }
        .onChange(of: modelID) { _, newValue in
            if newValue.isEmpty {
                effort = nil
            } else if let resolved = selectedModel, let current = effort, !resolved.efforts.contains(current) {
                effort = resolved.defaultEffort
            }
        }
        .onChange(of: destination) { _, newValue in
            if newValue == .existingRoom, session == nil, let first = sessions.first {
                session = AgentWorkflowSessionReference(first.identity)
            }
        }
    }

    private func loadInitialCatalog() async {
        guard !loadingCatalog else { return }
        loadingCatalog = true
        error = nil
        defer { loadingCatalog = false }
        do {
            let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: false), hostID: hostID)
            try Task.checkCancellation()
            if let loaded = response.launchCatalog {
                catalog = loaded
                if pluginID.isEmpty, let preferred = loaded.engines.first(where: { $0.unavailableReason == nil }) ?? loaded.engines.first {
                    pluginID = preferred.id
                    providerID = preferred.defaultProviderID
                }
                if destination == .existingRoom, session == nil, let first = loaded.sessions.first {
                    session = AgentWorkflowSessionReference(first.identity)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadModels(refresh: Bool) async {
        let scopeKey = Self.modelLoadScopeKey(
            pluginID: pluginID,
            providerID: providerID,
            effectiveDirectory: effectiveModelWorkingDirectory
        )
        modelRequestGeneration += 1
        let generation = modelRequestGeneration
        if loadedModelScopeKey != scopeKey {
            loadedModelScopeKey = scopeKey
            // Invalidate stale candidates from the previous directory/provider
            // while preserving any saved `modelID` / `effort` draft.
            models = []
        }
        loadingModels = true
        modelsUnavailableReason = nil
        defer {
            if generation == modelRequestGeneration {
                loadingModels = false
            }
        }
        do {
            let response = try await endpoint.request(
                .launchCatalog(
                    pluginID: pluginID,
                    providerID: providerID,
                    refresh: refresh,
                    workingDirectory: effectiveModelWorkingDirectory
                ),
                hostID: hostID
            )
            try Task.checkCancellation()
            guard generation == modelRequestGeneration else { return }
            if let loaded = response.launchCatalog {
                catalog = loaded
                let postCatalogScopeKey = Self.modelLoadScopeKey(
                    pluginID: pluginID,
                    providerID: providerID,
                    effectiveDirectory: effectiveModelWorkingDirectory
                )
                guard postCatalogScopeKey == scopeKey else {
                    // Merging `sessions` changed the effective directory (e.g.
                    // an existing Room's path just arrived); discard this
                    // provisional model list so `.task(id:)` loads the bound one.
                    models = []
                    modelsUnavailableReason = nil
                    return
                }
                models = loaded.models ?? []
                modelsUnavailableReason = loaded.modelsUnavailableReason
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == modelRequestGeneration else { return }
            modelsUnavailableReason = error.localizedDescription
        }
    }
}
