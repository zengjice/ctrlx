import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowAutoCreateRoleView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let role: AgentWorkflowParticipant
    let initial: AgentWorkflowAgentLaunchSpec?
    var workflowWorkingDirectory: String?
    var projectID: UUID?
    var availableHosts: [(id: UUID, name: String)] = []
    var launchCatalogsByHostID: [UUID: AgentWorkflowLaunchCatalog] = [:]
    var hostStatusesByID: [UUID: AgentWorkflowProjectCatalog.HostStatus] = [:]
    var followedWorkingDirectory: String?
    var followedWorkingDirectoryForHost: ((UUID) -> String?)?
    var allowsRemoval = true
    let onSave: (AgentWorkflowAgentLaunchSpec?) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var targetHostID: UUID?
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
    @State private var catalogRequestGeneration = 0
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
        projectID: UUID? = nil,
        hostID: UUID? = nil,
        pluginID: String,
        providerID: String?,
        effectiveDirectory: String?
    ) -> String {
        let directoryKey = (providerID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? ""
            : (effectiveDirectory ?? "")
        let prefix: String = if projectID != nil || hostID != nil {
            "\(projectID?.uuidString ?? "")|\(hostID?.uuidString ?? "")|"
        } else {
            ""
        }
        return "\(prefix)\(pluginID)|\(providerID ?? "")|\(directoryKey)"
    }

    static func modelLoadTaskID(
        projectID: UUID? = nil,
        hostID: UUID? = nil,
        pluginID: String,
        providerID: String?,
        effectiveDirectory: String?,
        reloadToken: Int
    ) -> String {
        "\(modelLoadScopeKey(projectID: projectID, hostID: hostID, pluginID: pluginID, providerID: providerID, effectiveDirectory: effectiveDirectory))|\(reloadToken)"
    }

    init(
        endpoint: AgentWorkflowEndpoint,
        hostID: UUID,
        role: AgentWorkflowParticipant,
        initial: AgentWorkflowAgentLaunchSpec?,
        workflowWorkingDirectory: String? = nil,
        projectID: UUID? = nil,
        availableHosts: [(id: UUID, name: String)] = [],
        launchCatalogsByHostID: [UUID: AgentWorkflowLaunchCatalog] = [:],
        hostStatusesByID: [UUID: AgentWorkflowProjectCatalog.HostStatus] = [:],
        followedWorkingDirectory: String? = nil,
        followedWorkingDirectoryForHost: ((UUID) -> String?)? = nil,
        allowsRemoval: Bool = true,
        onSave: @escaping (AgentWorkflowAgentLaunchSpec?) -> Void
    ) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.role = role
        self.initial = initial
        self.workflowWorkingDirectory = workflowWorkingDirectory
        self.projectID = projectID
        self.availableHosts = availableHosts
        self.launchCatalogsByHostID = launchCatalogsByHostID
        self.hostStatusesByID = hostStatusesByID
        self.followedWorkingDirectory = followedWorkingDirectory
        self.followedWorkingDirectoryForHost = followedWorkingDirectoryForHost
        self.allowsRemoval = allowsRemoval
        self.onSave = onSave
        self._targetHostID = State(initialValue: initial?.hostID)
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
            roomName: destination == .newRoom && !trimmedRoom.isEmpty ? trimmedRoom : nil,
            hostID: targetHostID
        )
    }

    private var normalizedWorkflowDirectory: String? {
        guard let trimmed = workflowWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private var effectiveTargetHostID: UUID {
        targetHostID ?? hostID
    }

    private var activeFollowedWorkingDirectory: String? {
        if let followedWorkingDirectoryForHost {
            return followedWorkingDirectoryForHost(effectiveTargetHostID)
        }
        return effectiveTargetHostID == hostID ? followedWorkingDirectory : nil
    }

    private var effectiveModelWorkingDirectory: String? {
        Self.effectiveModelWorkingDirectory(
            roleWorkingDirectory: workingDirectory,
            workflowWorkingDirectory: workflowWorkingDirectory,
            destination: destination,
            selectedSession: session,
            sessions: sessions,
            followedWorkingDirectory: activeFollowedWorkingDirectory
        )
    }

    private var effectiveTargetHostStatusKey: String {
        guard let status = hostStatusesByID[effectiveTargetHostID] else { return "" }
        return "\(status.isConnected)|\(status.isAuthorized)|\(status.supportsRemoteModels == true)"
    }

    private func remoteHostUnavailableMessage(for targetHost: UUID, requiringModelSupport: Bool) -> String {
        if let status = hostStatusesByID[targetHost] {
            if !status.isConnected {
                return status.issue ?? "\(status.hostName) is offline."
            }
            if !status.isAuthorized {
                return status.issue ?? "Enable Project Workflow Delegation on \(status.hostName) in Settings → Remote Access."
            }
            if requiringModelSupport, status.supportsRemoteModels != true {
                return "Update CtrlX on \(status.hostName) to load remote models and effort options."
            }
            if let issue = status.issue, !issue.isEmpty {
                return issue
            }
            return "\(status.hostName)'s launch catalog is unavailable. Refresh the Project catalog and try again."
        }
        let hostName = availableHosts.first(where: { $0.id == targetHost })?.name ?? "This remote Host"
        return requiringModelSupport
            ? "Could not verify remote model support on \(hostName). Refresh the Project catalog and try again."
            : "\(hostName)'s launch catalog is unavailable. Refresh the Project catalog and try again."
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
                    if availableHosts.count > 1 || targetHostID != nil {
                        Picker("Target Host", selection: $targetHostID) {
                            Text("Coordinator Host (default)").tag(UUID?.none)
                            ForEach(availableHosts, id: \.id) { host in
                                Text(host.name).tag(Optional(host.id))
                            }
                            if let targetHostID, !availableHosts.contains(where: { $0.id == targetHostID }) {
                                Text("Saved Host").tag(Optional(targetHostID))
                            }
                        }
                        .accessibilityIdentifier("workflow-autocreate-host")
                    }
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
        .task(id: effectiveTargetHostID) { await loadInitialCatalog() }
        .onChange(of: targetHostID) { oldValue, newValue in
            guard (oldValue ?? hostID) != (newValue ?? hostID) else { return }
            catalogRequestGeneration += 1
            modelRequestGeneration += 1
            catalog = nil
            providerID = nil
            session = nil
            loadedModelScopeKey = nil
            models = []
            modelsUnavailableReason = nil
            error = nil
        }
        .task(id: "\(Self.modelLoadTaskID(projectID: projectID, hostID: effectiveTargetHostID, pluginID: pluginID, providerID: providerID, effectiveDirectory: effectiveModelWorkingDirectory, reloadToken: modelReloadToken))|\(effectiveTargetHostStatusKey)") {
            guard !pluginID.isEmpty else {
                modelRequestGeneration += 1
                models = []
                loadedModelScopeKey = nil
                modelsUnavailableReason = nil
                return
            }
            await loadModels(refresh: modelReloadToken > 0)
        }
        .onChange(of: pluginID) { oldValue, newValue in
            guard !oldValue.isEmpty, oldValue != newValue else { return }
            providerID = nil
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
        let effectiveHostID = effectiveTargetHostID
        catalogRequestGeneration += 1
        let generation = catalogRequestGeneration
        if effectiveHostID != hostID {
            loadingCatalog = false
            if let remoteCatalog = launchCatalogsByHostID[effectiveHostID] {
                catalog = remoteCatalog
                error = nil
                if pluginID.isEmpty, let preferred = remoteCatalog.engines.first(where: { $0.unavailableReason == nil }) ?? remoteCatalog.engines.first {
                    pluginID = preferred.id
                    providerID = nil
                }
                if destination == .existingRoom, session == nil, let first = remoteCatalog.sessions.first {
                    session = AgentWorkflowSessionReference(first.identity)
                }
            } else {
                // Never fall back to Coordinator Host A's engines or rooms when remote Host B's catalog is missing.
                catalog = nil
                models = []
                loadedModelScopeKey = nil
                let message = remoteHostUnavailableMessage(for: effectiveHostID, requiringModelSupport: false)
                modelsUnavailableReason = message
                error = message
            }
            return
        }
        loadingCatalog = true
        error = nil
        defer {
            if generation == catalogRequestGeneration {
                loadingCatalog = false
            }
        }
        do {
            let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: false), hostID: hostID)
            try Task.checkCancellation()
            guard generation == catalogRequestGeneration, effectiveTargetHostID == hostID else { return }
            if let loaded = response.launchCatalog {
                catalog = loaded
                if pluginID.isEmpty, let preferred = loaded.engines.first(where: { $0.unavailableReason == nil }) ?? loaded.engines.first {
                    pluginID = preferred.id
                    providerID = nil
                }
                if destination == .existingRoom, session == nil, let first = loaded.sessions.first {
                    session = AgentWorkflowSessionReference(first.identity)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == catalogRequestGeneration else { return }
            self.error = error.localizedDescription
        }
    }

    private func loadModels(refresh: Bool) async {
        let effectiveHostID = effectiveTargetHostID
        let scopeKey = Self.modelLoadScopeKey(
            projectID: projectID,
            hostID: effectiveHostID,
            pluginID: pluginID,
            providerID: providerID,
            effectiveDirectory: effectiveModelWorkingDirectory
        )
        modelRequestGeneration += 1
        let generation = modelRequestGeneration
        if loadedModelScopeKey != scopeKey {
            loadedModelScopeKey = scopeKey
            // Invalidate stale candidates from the previous Host/directory/provider
            // while preserving any saved `modelID` / `effort` draft.
            models = []
        }
        if effectiveHostID != hostID {
            guard launchCatalogsByHostID[effectiveHostID] != nil else {
                loadingModels = false
                models = []
                modelsUnavailableReason = remoteHostUnavailableMessage(for: effectiveHostID, requiringModelSupport: false)
                return
            }
            guard let projectID else {
                loadingModels = false
                models = []
                modelsUnavailableReason = "Choose a Project before loading models from a remote Host."
                return
            }
            guard
                let status = hostStatusesByID[effectiveHostID],
                status.isConnected,
                status.isAuthorized,
                status.supportsRemoteModels == true else {
                loadingModels = false
                models = []
                modelsUnavailableReason = remoteHostUnavailableMessage(for: effectiveHostID, requiringModelSupport: true)
                return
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
                    .remoteLaunchModelCatalog(
                        projectID: projectID,
                        targetHostID: effectiveHostID,
                        pluginID: pluginID,
                        providerID: providerID,
                        refresh: refresh,
                        workingDirectory: effectiveModelWorkingDirectory
                    ),
                    hostID: hostID
                )
                try Task.checkCancellation()
                guard generation == modelRequestGeneration, effectiveTargetHostID == effectiveHostID else { return }
                guard let loaded = response.launchCatalog else {
                    models = []
                    modelsUnavailableReason = remoteHostUnavailableMessage(for: effectiveHostID, requiringModelSupport: true)
                    return
                }
                if !loaded.engines.isEmpty || !loaded.sessions.isEmpty {
                    catalog = AgentWorkflowLaunchCatalog(
                        engines: loaded.engines.isEmpty ? (catalog?.engines ?? []) : loaded.engines,
                        sessions: loaded.sessions.isEmpty ? (catalog?.sessions ?? []) : loaded.sessions,
                        models: loaded.models,
                        modelsUnavailableReason: loaded.modelsUnavailableReason
                    )
                }
                let postCatalogScopeKey = Self.modelLoadScopeKey(
                    projectID: projectID,
                    hostID: effectiveTargetHostID,
                    pluginID: pluginID,
                    providerID: providerID,
                    effectiveDirectory: effectiveModelWorkingDirectory
                )
                guard postCatalogScopeKey == scopeKey else {
                    models = []
                    modelsUnavailableReason = nil
                    return
                }
                models = loaded.models ?? []
                modelsUnavailableReason = loaded.modelsUnavailableReason
            } catch is CancellationError {
                return
            } catch {
                guard generation == modelRequestGeneration else { return }
                models = []
                modelsUnavailableReason = error.localizedDescription
            }
            return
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
            guard generation == modelRequestGeneration, effectiveTargetHostID == hostID else { return }
            if let loaded = response.launchCatalog {
                catalog = loaded
                let postCatalogScopeKey = Self.modelLoadScopeKey(
                    projectID: projectID,
                    hostID: effectiveTargetHostID,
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
            } else {
                models = []
                modelsUnavailableReason = "The Host did not return a launch model catalog."
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == modelRequestGeneration else { return }
            models = []
            modelsUnavailableReason = error.localizedDescription
        }
    }
}
