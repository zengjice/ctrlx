import CtrlxNetworking
import os
import SwiftUI

@MainActor
struct AgentWorkflowStartView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let definitionID: UUID
    var expectedRevision: Int?
    var createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    var initialActiveRuns: [AgentWorkflowRunSummary]?
    var initialInputOverride: AgentWorkflowInput?
    var sourceRunID: UUID?
    var fromSplitSidebar = false
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var definition: AgentWorkflowDefinition?
    @State private var instances: [AgentWorkflowInstance] = []
    @State private var hasLoadedInstances = false
    @State private var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    @State private var refreshingSessionDirectories = false
    @State private var hasLoadedSessionDirectories = false
    @State private var sessionDirectoriesError: String?
    @State private var occupancy: AgentWorkflowOccupancy
    @State private var refreshingAgents = false
    @State private var refreshingOccupancy = false
    @State private var occupancyGeneration = 0
    @State private var occupancyRefreshRequest = 0
    @State private var agentError: String?
    @State private var choosingRoleAgent: AgentWorkflowParticipant?
    @State private var autoCreatingRole: AgentWorkflowParticipant?
    @State private var creatingRoleID: UUID?
    @State private var creation: AgentWorkflowAgentCreation?
    @State private var showingCreation = false
    @State private var loadingCreation = false
    @State private var createdAgent: AgentWorkflowCreatedAgent?
    @State private var creationError: String?
    @State private var input = AgentWorkflowInput()
    @State private var attachments: [UUID: AgentWorkflowAttachment] = [:]
    @State private var importedIDs: Set<UUID> = []
    @State private var importing = false
    @State private var activeImport: AgentWorkflowImageImport?
    @State private var busy = false
    @State private var expiresAt = Date().addingTimeInterval(86_400)
    @State private var pendingStart: ManageAgentWorkflows.Operation?
    @State private var startRejection: AgentWorkflowStartRejection?
    @State private var rejectedDirectoryFallback: AgentWorkflowDirectoryCheck?
    @State private var confirmedDirectoryFingerprint: String?
    @State private var loadRetry = 0
    @State private var error: String?

    init(
        endpoint: AgentWorkflowEndpoint,
        hostID: UUID,
        definitionID: UUID,
        expectedRevision: Int? = nil,
        createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)? = nil,
        initialActiveRuns: [AgentWorkflowRunSummary]? = nil,
        initialInputOverride: AgentWorkflowInput? = nil,
        sourceRunID: UUID? = nil,
        fromSplitSidebar: Bool = false,
        navigation: AgentWorkflowNavigation,
        openAgent: @escaping (AgentWorkflowInstance) -> Void
    ) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.definitionID = definitionID
        self.expectedRevision = expectedRevision
        self.createAgent = createAgent
        self.initialActiveRuns = initialActiveRuns
        self.initialInputOverride = initialInputOverride
        self.sourceRunID = sourceRunID
        self.fromSplitSidebar = fromSplitSidebar
        self.navigation = navigation
        self.openAgent = openAgent
        self._occupancy = State(initialValue: AgentWorkflowOccupancy(runs: initialActiveRuns))
    }

    private var blocksInitialStartForNewAgent: Bool {
        pendingStart == nil && createdAgent != nil
    }

    private var localDirectoryCheck: AgentWorkflowDirectoryCheck? {
        guard let definition else { return nil }
        return AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: instances,
            sessionDirectories: sessionDirectories,
            homeDirectory: endpoint.hostHomeDirectory
        )
    }

    private var directoryCheck: AgentWorkflowDirectoryCheck? {
        guard let local = localDirectoryCheck else { return nil }
        if let fallback = rejectedDirectoryFallback {
            return fallback
        }
        return local
    }

    private var needsSessionDirectories: Bool {
        guard let definition else { return false }
        return definition.agentInstanceIDs.contains { roleID in
            guard let spec = definition.launchSpec(for: roleID) else { return false }
            return spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                && definition.normalizedWorkingDirectoryInput == nil
                && (spec.destination == .existingRoom || spec.destination == .followBoundRole)
        }
    }

    private var requiresLegacyHostDirectoryVerification: Bool {
        guard !endpoint.supportsDirectoryGuard, let definition else { return false }
        return definition.normalizedWorkingDirectoryInput != nil
            || (AgentWorkflowDirectoryCheck.isStrictScenario(definition.template?.scenarioID) && definition.agentInstanceIDs.count > 1)
    }

    private var legacyHostDirectoryVerificationBlockMessage: String? {
        guard pendingStart == nil, requiresLegacyHostDirectoryVerification else { return nil }
        if !hasLoadedInstances || refreshingAgents || (needsSessionDirectories && (!hasLoadedSessionDirectories || refreshingSessionDirectories)) {
            if let agentError, !refreshingAgents {
                return "Could not verify role directories on this Host Mac (\(agentError)). Retry or update CtrlX on that Mac."
            }
            if needsSessionDirectories, let sessionDirectoriesError, !refreshingSessionDirectories {
                return "Could not verify Room directories on this Host Mac (\(sessionDirectoriesError)). Retry or update CtrlX on that Mac."
            }
            return "Checking role working directories before starting on this Host Mac…"
        }
        if let agentError {
            return "Could not verify role directories on this Host Mac (\(agentError)). Retry or update CtrlX on that Mac."
        }
        if needsSessionDirectories, let sessionDirectoriesError {
            return "Could not verify Room directories on this Host Mac (\(sessionDirectoriesError)). Retry or update CtrlX on that Mac."
        }
        if directoryCheck?.hasUnresolvedRoles == true {
            return "Could not confirm all participating role directories on this Host Mac. Refresh Agents, choose available Agents in the same directory, or update CtrlX on that Mac."
        }
        return nil
    }

    private var canClearDirectoryRejection: Bool {
        hasLoadedInstances
            && agentError == nil
            && (!needsSessionDirectories || (hasLoadedSessionDirectories && sessionDirectoriesError == nil))
            && localDirectoryCheck?.hasUnresolvedRoles == false
    }

    private var blocksStartForDirectoryMismatch: Bool {
        guard pendingStart == nil else { return false }
        if legacyHostDirectoryVerificationBlockMessage != nil {
            return true
        }
        if rejectedDirectoryFallback != nil {
            return true
        }
        guard let check = directoryCheck, check.requiresConfirmation else { return false }
        if !endpoint.supportsDirectoryGuard {
            return true
        }
        return confirmedDirectoryFingerprint != check.fingerprint
    }

    var body: some View {
        NavigationStack {
            Form {
                if let definition {
                    let currentDirectoryCheck = directoryCheck
                    if !definition.agents.isEmpty {
                        Section("Roles for this run") {
                            if let legacyBlock = legacyHostDirectoryVerificationBlockMessage {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(legacyBlock)
                                        .font(.caption).foregroundStyle(.orange)
                                        .accessibilityIdentifier("workflow-start-legacy-host-directory-pending")
                                    if !refreshingAgents, !refreshingSessionDirectories {
                                        Button("Retry directory check") {
                                            Task {
                                                _ = await refreshInstances()
                                                if needsSessionDirectories {
                                                    _ = await refreshSessionDirectories()
                                                }
                                            }
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(busy || importing || !endpoint.isConnected)
                                        .accessibilityIdentifier("workflow-start-retry-directory-check")
                                    }
                                }
                            } else if rejectedDirectoryFallback != nil {
                                Text("Could not confirm the latest role working directories. Refresh directories or choose another Agent before starting.")
                                    .font(.caption).foregroundStyle(.orange)
                                    .accessibilityIdentifier("workflow-start-directory-refresh-required")
                            } else if let currentDirectoryCheck, currentDirectoryCheck.hasWarning {
                                AgentWorkflowDirectoryWarningBanner(check: currentDirectoryCheck, context: .start)
                                if currentDirectoryCheck.requiresConfirmation {
                                    if endpoint.supportsDirectoryGuard {
                                        Toggle(
                                            "Run across different directories for this run",
                                            isOn: Binding(
                                                get: { confirmedDirectoryFingerprint == currentDirectoryCheck.fingerprint },
                                                set: { confirmedDirectoryFingerprint = $0 ? currentDirectoryCheck.fingerprint : nil }
                                            )
                                        )
                                        .disabled(busy || pendingStart != nil)
                                        .accessibilityIdentifier("workflow-start-confirm-directory-mismatch")
                                    } else {
                                        Text("Update CtrlX on this Host Mac to confirm cross-directory runs, or choose Agents in the same directory.")
                                            .font(.caption).foregroundStyle(.orange)
                                            .accessibilityIdentifier("workflow-start-legacy-host-directory-block")
                                    }
                                }
                            }
                            if currentDirectoryCheck?.hasWarning == true || startRejection?.directoryMismatch != nil || rejectedDirectoryFallback != nil {
                                Button("Refresh directories") {
                                    Task {
                                        let instancesOK = await refreshInstances(clearingDirectoryRejection: false)
                                        let sessionsOK = needsSessionDirectories
                                            ? await refreshSessionDirectories(clearingDirectoryRejection: false)
                                            : true
                                        if instancesOK, sessionsOK, canClearDirectoryRejection {
                                            rejectedDirectoryFallback = nil
                                            if startRejection?.directoryMismatch != nil {
                                                startRejection = nil
                                                confirmedDirectoryFingerprint = nil
                                            }
                                        }
                                    }
                                }
                                .buttonStyle(.borderless)
                                .disabled(busy || importing || refreshingAgents || refreshingSessionDirectories || pendingStart != nil || !endpoint.isConnected)
                                .accessibilityIdentifier("workflow-start-refresh-directories")
                            }
                            AgentWorkflowRoles(
                                definition: Binding(get: { self.definition ?? definition }, set: { self.definition = $0 }),
                                instances: instances,
                                occupancy: occupancy,
                                checkingOccupancy: refreshingOccupancy,
                                directoryCheck: currentDirectoryCheck,
                                sessionDirectories: sessionDirectories,
                                chooseAgent: { choosingRoleAgent = $0 },
                                configureAutoCreate: { role in
                                    guard !busy, !importing, pendingStart == nil else { return }
                                    autoCreatingRole = role
                                },
                                newAgent: createAgent == nil ? nil : { role in
                                    guard createdAgent == nil, !importing else { return }
                                    creatingRoleID = role.id
                                    creationError = nil
                                    showingCreation = true
                                }
                            )
                            .disabled(busy || pendingStart != nil)
                            if createdAgent != nil {
                                Text("Waiting for the new Agent to appear before starting. Complete any setup in its terminal, or choose another Agent.")
                                    .font(.caption).foregroundStyle(.orange)
                                    .accessibilityIdentifier("workflow-start-awaiting-new-agent")
                                Button("Choose another Agent") {
                                    createdAgent = nil
                                    creatingRoleID = nil
                                }
                                .buttonStyle(.borderless)
                                .disabled(busy || importing)
                                .accessibilityIdentifier("workflow-start-cancel-new-agent")
                            }
                            Text("Changes apply only to this run. The saved role assignments stay unchanged.")
                                .font(.caption).foregroundStyle(.secondary)
                            if let agentError {
                                Text(agentError).foregroundStyle(.red)
                            }
                        }
                    }
                    Section {
                        if let hint = definition.template?.taskHint, !hint.isEmpty {
                            Text(hint).font(.callout).foregroundStyle(.secondary)
                        }
                        AgentWorkflowImageInput(
                            endpoint: endpoint,
                            hostID: hostID,
                            title: "Task for this run",
                            text: $input.text,
                            ids: $input.attachmentIDs,
                            attachments: $attachments,
                            importedIDs: $importedIDs,
                            importing: $importing, activeImport: $activeImport,
                            totalImageCount: Set(definition.nodes.flatMap { $0.input.attachmentIDs }).union(input.attachmentIDs).count
                        )
                        .disabled(busy || pendingStart != nil)
                        if !input.text.isEmpty || !input.attachmentIDs.isEmpty {
                            Button("Clear task") {
                                input = .init()
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy || importing || pendingStart != nil)
                            .accessibilityIdentifier("workflow-start-clear-task")
                        }
                    } header: { Text("Initial task") } footer: { Text("Used for this run. The saved configuration stays available for the next task.") }
                    Section {
                        Text("\(definition.name) · \(definition.nodes.count) steps")
                        LabeledContent("Host", value: endpoint.name)
                        if let targetDir = definition.normalizedWorkingDirectoryInput {
                            LabeledContent("Target directory", value: targetDir)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("workflow-start-target-directory")
                        }
                        DisclosureGroup("Workflow map and actions") {
                            AgentWorkflowDiagram(definition: definition)
                            ForEach(Array(definition.nodes.enumerated()), id: \.element.id) { index, node in
                                DisclosureGroup {
                                    Text(verbatim: node.input.text).textSelection(.enabled)
                                } label: {
                                    AgentWorkflowStepPreviewHeader(index: index, node: node, definition: definition)
                                }
                            }
                        }
                        ForEach(definition.agents) { role in
                            if let agent = definition.instance(for: role.id, in: instances) {
                                LabeledContent(role.name, value: agent.workingDirectory).textSelection(.enabled)
                            } else if let spec = definition.launchSpec(for: role.id) {
                                let resolved = definition.resolvedWorkingDirectory(
                                    for: role.id,
                                    in: instances,
                                    sessionDirectories: sessionDirectories
                                )
                                let value = (resolved?.isEmpty == false)
                                    ? "\(spec.summaryText) · \(resolved!)"
                                    : "\(spec.summaryText) · directory resolved on Host"
                                LabeledContent(role.name, value: "Auto-create · \(value)").textSelection(.enabled)
                            }
                        }
                        DisclosureGroup("Run options") {
                            DatePicker("Authorization expires", selection: $expiresAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                                .disabled(busy || pendingStart != nil)
                        }
                        if pendingStart != nil {
                            Text("The start has not been confirmed. Retry checks the same task and request; you can also check Runs.")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("workflow-start-unconfirmed")
                        }
                    }
                } else if error == nil {
                    ProgressView("Loading task…")
                }
                if let startRejection {
                    Section {
                        Text(startRejection.message).foregroundStyle(.red).textSelection(.enabled)
                            .accessibilityIdentifier("workflow-start-rejection")
                        ForEach(startRejection.conflicts) { conflict in
                            NavigationLink {
                                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: conflict.id, openAgent: openAgent)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(conflict.run.name)
                                    Text(conflict.agentNames.joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text("\(conflict.run.status.title) · View workflow")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("workflow-start-conflict-\(conflict.id)")
                        }
                    } header: { Text("Workflow not started") } footer: {
                        if !startRejection.conflicts.isEmpty {
                            Text("Paused workflows still reserve their Agents. Open the workflow to continue or end it, or choose other Agents for this run.")
                        }
                    }
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                        if definition == nil {
                            Button("Retry") { loadRetry += 1 }
                                .disabled(!endpoint.isConnected)
                                .accessibilityIdentifier("workflow-start-retry-load")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Start workflow")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(pendingStart == nil ? "Start" : "Retry") {
                        if let definition {
                            start(definition)
                        }
                    }
                    #if os(macOS)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(pendingStart == nil ? "Start workflow (⌘↩)" : "Retry start (⌘↩)")
                    #endif
                    .disabled(definition == nil || busy || importing || !endpoint.isConnected || blocksInitialStartForNewAgent || blocksStartForDirectoryMismatch)
                    .accessibilityIdentifier("workflow-start-confirm")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(importing ? "Stop upload" : "Close") {
                        if importing {
                            if activeImport == nil {
                                importing = false
                            }
                            activeImport = nil
                        } else {
                            close()
                        }
                    }.disabled(busy)
                        .accessibilityIdentifier("workflow-start-close")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 600, minHeight: 400, idealHeight: 560)
        #endif
        .interactiveDismissDisabled(busy || importing || !importedIDs.isEmpty || pendingStart != nil)
        .sheet(item: $autoCreatingRole) { role in
            if let definition {
                AgentWorkflowAutoCreateRoleView(
                    endpoint: endpoint,
                    hostID: hostID,
                    role: role,
                    initial: definition.launchSpec(for: role.id),
                    workflowWorkingDirectory: definition.workingDirectory,
                    allowsRemoval: false
                ) { spec in
                    if creatingRoleID == role.id {
                        createdAgent = nil
                        creatingRoleID = nil
                    }
                    updateRoleAssignment(for: role.id) { $0.setLaunchSpec(spec, for: role.id) }
                }
            }
        }
        .sheet(item: $choosingRoleAgent) { role in
            if let definition {
                AgentWorkflowAgentPicker(
                    instances: instances,
                    definition: definition,
                    purpose: .role(role.id),
                    occupancy: occupancy,
                    checkingOccupancy: refreshingOccupancy,
                    refreshing: refreshingAgents,
                    error: agentError,
                    refresh: {
                        occupancyRefreshRequest += 1
                        _ = await refreshInstances()
                    }
                ) { instance in
                    if creatingRoleID == role.id {
                        createdAgent = nil
                        creatingRoleID = nil
                    }
                    updateRoleAssignment(for: role.id) { $0.bind(instance.target, to: role.id) }
                }
            }
        }
        .sheet(isPresented: $showingCreation, onDismiss: {
            creation = nil
            if createdAgent == nil {
                creatingRoleID = nil
            }
        }) {
            VStack {
                if let creation {
                    AgentWorkflowNewAgentView(creation: creation, preferredSession: definition?.creationSession, workflowName: definition?.name ?? "") {
                        createdAgent = $0
                        showingCreation = false
                    }
                } else if let creationError {
                    VStack(spacing: 12) {
                        Text(creationError).textSelection(.enabled)
                        Button("Close") { showingCreation = false }
                    }.padding()
                } else {
                    ProgressView("Loading Agent launch options…").padding()
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 480, minHeight: 600, idealHeight: 620)
            #endif
            .task {
                guard let createAgent, !loadingCreation else { return }
                loadingCreation = true
                creationError = nil
                defer { loadingCreation = false }
                do {
                    let options = try await createAgent(hostID)
                    try Task.checkCancellation()
                    creation = options
                } catch {
                    if !Task.isCancelled {
                        creationError = error.localizedDescription
                    }
                }
            }
        }
        .task(id: createdAgent) {
            guard createdAgent != nil else { return }
            for _ in 0..<10 {
                _ = await refreshInstances()
                guard createdAgent != nil, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .task(id: activeImport?.id) {
            guard let activeImport else { return }
            await activeImport.perform()
        }
        .onChange(of: directoryCheck?.fingerprint) { _, newFingerprint in
            if confirmedDirectoryFingerprint != newFingerprint {
                confirmedDirectoryFingerprint = nil
            }
        }
        .task(id: needsSessionDirectories) {
            guard needsSessionDirectories else { return }
            _ = await refreshSessionDirectories(clearingDirectoryRejection: false)
        }
        .task(id: "\(definition?.agents.isEmpty ?? true):\(occupancyRefreshRequest)") {
            guard definition?.agents.isEmpty == false else { return }
            await refreshOccupancy()
        }
        .task(id: loadRetry) {
            error = nil
            hasLoadedInstances = false
            hasLoadedSessionDirectories = false
            sessionDirectoriesError = nil
            rejectedDirectoryFallback = nil
            do {
                let response = try await endpoint.request(.definition(definitionID), hostID: hostID)
                guard let value = response.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
                guard expectedRevision == nil || expectedRevision == value.revision else {
                    throw AgentWorkflowError("The configuration changed. Reopen it to review the latest revision before starting.")
                }
                let effectiveInput: AgentWorkflowInput
                if let initialInputOverride {
                    effectiveInput = initialInputOverride
                } else if let sourceRunID {
                    let frozen = try await endpoint.request(.runDefinition(sourceRunID), hostID: hostID)
                    guard let sourceDefinition = frozen.definition else {
                        throw AgentWorkflowError("The previous run's initial task is unavailable.")
                    }
                    effectiveInput = sourceDefinition.initialInput
                } else {
                    effectiveInput = value.initialInput
                }
                let attachmentIDs = Set(value.nodes.flatMap(\.input.attachmentIDs)).union(effectiveInput.attachmentIDs)
                let metadata = try await endpoint.attachments(Array(attachmentIDs), hostID: hostID)
                try Task.checkCancellation()
                definition = value
                input = effectiveInput
                attachments = Dictionary(uniqueKeysWithValues: metadata.map { ($0.id, $0) })
                if value.agents.isEmpty {
                    hasLoadedInstances = true
                } else {
                    _ = await refreshInstances(clearingDirectoryRejection: false)
                }
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    @discardableResult
    private func refreshInstances(clearingDirectoryRejection: Bool = true) async -> Bool {
        guard !refreshingAgents else { return false }
        refreshingAgents = true
        defer { refreshingAgents = false }
        do {
            let values = try await endpoint.instances(hostID: hostID)
            try Task.checkCancellation()
            instances = values
            hasLoadedInstances = true
            if let target = createdAgent, let instance = values.first(where: { target.matches($0) }) {
                if let creatingRoleID {
                    updateRoleAssignment(for: creatingRoleID) { $0.bind(instance.target, to: creatingRoleID) }
                }
                creatingRoleID = nil
                createdAgent = nil
            }
            agentError = nil
            if
                clearingDirectoryRejection,
                startRejection?.directoryMismatch != nil || rejectedDirectoryFallback != nil,
                canClearDirectoryRejection {
                startRejection = nil
                rejectedDirectoryFallback = nil
                confirmedDirectoryFingerprint = nil
            }
            return true
        } catch {
            if !Task.isCancelled {
                agentError = error.localizedDescription
            }
            return false
        }
    }

    @discardableResult
    private func refreshSessionDirectories(clearingDirectoryRejection: Bool = true) async -> Bool {
        guard !refreshingSessionDirectories else { return false }
        refreshingSessionDirectories = true
        defer { refreshingSessionDirectories = false }
        do {
            let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: true), hostID: hostID)
            try Task.checkCancellation()
            var map: [AgentWorkflowSessionReference: String] = [:]
            for session in response.launchCatalog?.sessions ?? [] {
                let ref = AgentWorkflowSessionReference(session.identity)
                if map[ref] == nil {
                    map[ref] = session.directory
                }
            }
            sessionDirectories = map
            hasLoadedSessionDirectories = true
            sessionDirectoriesError = nil
            if
                clearingDirectoryRejection,
                startRejection?.directoryMismatch != nil || rejectedDirectoryFallback != nil,
                canClearDirectoryRejection {
                startRejection = nil
                rejectedDirectoryFallback = nil
                confirmedDirectoryFingerprint = nil
            }
            return true
        } catch {
            if !Task.isCancelled {
                sessionDirectoriesError = error.localizedDescription
            }
            return false
        }
    }

    private func updateRoleAssignment(for roleID: UUID, _ mutate: (inout AgentWorkflowDefinition) -> Void) {
        guard var updated = definition else { return }
        let previousAgentID = updated.instance(for: roleID, in: instances)?.agentID ?? updated.agentTargets?[roleID]?.agentID
        let previousSpec = updated.launchSpec(for: roleID)
        mutate(&updated)
        let currentAgentID = updated.instance(for: roleID, in: instances)?.agentID ?? updated.agentTargets?[roleID]?.agentID
        let currentSpec = updated.launchSpec(for: roleID)
        definition = updated
        if previousAgentID != currentAgentID || previousSpec != currentSpec {
            startRejection = nil
            rejectedDirectoryFallback = nil
            confirmedDirectoryFingerprint = nil
        }
    }

    private func refreshOccupancy() async {
        occupancyGeneration += 1
        let generation = occupancyGeneration
        refreshingOccupancy = true
        defer {
            if occupancyGeneration == generation {
                refreshingOccupancy = false
            }
        }
        do {
            let runs = try await endpoint.runs(hostID: hostID)
            try Task.checkCancellation()
            guard occupancyGeneration == generation else { return }
            occupancy = AgentWorkflowOccupancy(runs: runs)
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled, occupancyGeneration == generation {
                occupancy = .unknown
            }
        }
    }

    private func start(_ definition: AgentWorkflowDefinition) {
        guard !busy, !importing, !blocksInitialStartForNewAgent, !blocksStartForDirectoryMismatch else { return }
        let confirmedFingerprint: String? = if
            let check = directoryCheck,
            check.requiresConfirmation,
            endpoint.supportsDirectoryGuard,
            confirmedDirectoryFingerprint == check.fingerprint {
            check.fingerprint
        } else {
            nil
        }
        let attempt = pendingStart ?? .start(
            definitionID: definition.id,
            expectedRevision: definition.revision,
            requestID: UUID(),
            authorizationExpiresAt: expiresAt,
            initialInput: input,
            roleBindings: definition.agentTargets,
            roleLaunchSpecs: definition.agentLaunchSpecs,
            confirmedDirectoryFingerprint: confirmedFingerprint
        )
        pendingStart = attempt
        startRejection = nil
        rejectedDirectoryFallback = nil
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await navigation.startRun(
                    attempt,
                    endpoint: endpoint,
                    hostID: hostID,
                    configurationID: definition.id,
                    sourceRunID: sourceRunID,
                    fromSplitSidebar: fromSplitSidebar
                )
                pendingStart = nil
                confirmedDirectoryFingerprint = nil
                rejectedDirectoryFallback = nil
                // Run-owned images are retained; remove only discarded draft images.
                await discard(importedIDs.subtracting(Set(input.attachmentIDs)))
                importedIDs.removeAll()
                dismiss()
            } catch let rejection as AgentWorkflowStartRejection {
                pendingStart = nil
                confirmedDirectoryFingerprint = nil
                startRejection = rejection
                if let hostMismatch = rejection.directoryMismatch {
                    rejectedDirectoryFallback = hostMismatch
                    let instancesOK = await refreshInstances(clearingDirectoryRejection: false)
                    let sessionsOK = needsSessionDirectories
                        ? await refreshSessionDirectories(clearingDirectoryRejection: false)
                        : true
                    if instancesOK, sessionsOK, localDirectoryCheck?.hasUnresolvedRoles == false {
                        rejectedDirectoryFallback = nil
                    }
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func close() {
        busy = true
        Task {
            // An unconfirmed start may already own the images on the Host.
            if pendingStart == nil {
                await discard(importedIDs)
            }
            importedIDs.removeAll()
            busy = false
            dismiss()
        }
    }

    private func discard(_ ids: Set<UUID>) async {
        let values = Array(ids)
        for offset in stride(from: 0, to: values.count, by: AgentWorkflowWire.maximumAttachments) {
            let end = min(values.count, offset + AgentWorkflowWire.maximumAttachments)
            do { _ = try await endpoint.request(.discardAttachments(Array(values[offset..<end])), hostID: hostID) }
            catch { Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads").debug("Could not discard draft images: \(error.localizedDescription)") }
        }
    }
}
