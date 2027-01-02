import CtrlxNetworking
import Dependencies
import os
import SwiftUI

@MainActor
struct AgentWorkflowStartView: View {
    enum PresentationStyle {
        case sheet
        case embedded(
            onOpenDetails: () -> Void,
            onEdit: () -> Void,
            onDeleted: (() -> Void)?
        )

        var isEmbedded: Bool {
            if case .embedded = self {
                return true
            }
            return false
        }
    }

    @MainActor
    final private class LateImportGuard {
        var abandonLateImports = false
    }

    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let definitionID: UUID
    var expectedRevision: Int?
    var createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    var initialActiveRuns: [AgentWorkflowRunSummary]?
    var initialInputOverride: AgentWorkflowInput?
    var preboundAgent: AgentWorkflowTarget?
    var sourceRunID: UUID?
    var fromSplitSidebar = false
    var presentationStyle: PresentationStyle = .sheet
    var reloadToken = 0
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isWorkflowWorkspaceVisible) private var isWorkflowWorkspaceVisible
    @Environment(\.agentWorkflowNow) private var now
    @Environment(WorkspaceRoomStore.self) private var roomStore: WorkspaceRoomStore?
    @Dependency(\.continuousClock) private var clock
    @State private var definition: AgentWorkflowDefinition?
    @State private var savedDefinition: AgentWorkflowDefinition?
    @State private var initialPreparedDefinition: AgentWorkflowDefinition?
    @State private var initialPreparedUnfilledRoleIDs: Set<UUID> = []
    @State private var presetCommit = false
    @State private var presetAcceptance = false
    @State private var presetPublish = false
    @State private var presetRequiresArtifacts = true
    @State private var presetMaxRoundsText = ""
    @State private var selectedStartRoomID: UUID?
    @State private var initialPreparedStartRoomID: UUID?
    @State private var preboundUngroupedRoomNotice = false
    @State private var startRoomReloadGeneration = 0
    @State private var duplicatingDraft: AgentWorkflowDefinition?
    @State private var duplicateSheetID = UUID()
    @State private var blockedByPrebindConflict = false
    @State private var didPreloadOccupancyInInitialLoad = false
    @State private var savedInitialInput = AgentWorkflowInput()
    @State private var taskInputModified = false
    @State private var modifiedRoleIDs: Set<UUID> = []
    @State private var explicitSelectedAgentIDsByRoleID: [UUID: AgentID] = [:]
    @State private var isRestoringState = false
    @State private var sheetRegistrationID = UUID()
    @State private var autoCreateSheetID = UUID()
    @State private var creationSheetID = UUID()
    @State private var lateImportGuard = LateImportGuard()
    @State private var instances: [AgentWorkflowInstance] = []
    @State private var roomCatalog: AgentWorkflowRoomCatalog?
    @State private var hasLoadedInstances = false
    @State private var launchCatalog: AgentWorkflowLaunchCatalog?
    @State private var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    @State private var refreshingSessionDirectories = false
    @State private var hasLoadedSessionDirectories = false
    @State private var sessionDirectoriesError: String?
    @State private var occupancy: AgentWorkflowOccupancy
    @State private var recentWorkflowRuns: [AgentWorkflowRecentRun]
    @State private var refreshingAgents = false
    @State private var instancesRefreshGeneration: UInt64 = 0
    @State private var refreshingOccupancy = false
    @State private var occupancyGeneration = 0
    @State private var occupancyRefreshRequest = 0
    @State private var occupancyHydrationRoleID: UUID?
    @State private var agentError: String?
    @State private var selectedRoomID: String?
    @State private var roomFillNotice: String?
    @State private var roomFillUnavailableEngineNotice: String?
    @State private var unfilledRoleIDs: Set<UUID> = []
    @State private var roleEditGeneration = 0
    @State private var autoCreatingRemaining = false
    @State private var choosingRoleAgent: AgentWorkflowParticipant?
    @State private var autoCreatingRole: AgentWorkflowParticipant?
    @State private var creatingRoleID: UUID?
    @State private var creatingRoomID: UUID?
    @State private var creation: AgentWorkflowAgentCreation?
    @State private var showingCreation = false
    @State private var loadingCreation = false
    @State private var createdAgent: AgentWorkflowCreatedAgent?
    @State private var createdAgentRoomID: UUID?
    @State private var creationError: String?
    @State private var input = AgentWorkflowInput()
    @State private var attachments: [UUID: AgentWorkflowAttachment] = [:]
    @State private var importedIDs: Set<UUID> = []
    @State private var importing = false
    @State private var activeImport: AgentWorkflowImageImport?
    @State private var busy = false
    @State private var isDiscardingSheet = false
    @State private var isDismissingSheet = false
    @State private var deletingDefinition = false
    @State private var confirmingDeleteDefinition = false
    @State private var expiresAt = Date().addingTimeInterval(86_400)
    @State private var expiresAtModified = false
    @State private var pendingStart: ManageAgentWorkflows.Operation?
    @State private var pendingConflictTakeover: AgentWorkflowNavigation.StoredStartDraft?
    @State private var startRejection: AgentWorkflowStartRejection?
    @State private var rejectedDirectoryFallback: AgentWorkflowDirectoryCheck?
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
        preboundAgent: AgentWorkflowTarget? = nil,
        sourceRunID: UUID? = nil,
        fromSplitSidebar: Bool = false,
        presentationStyle: PresentationStyle = .sheet,
        reloadToken: Int = 0,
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
        self.preboundAgent = preboundAgent
        self.sourceRunID = sourceRunID
        self.fromSplitSidebar = fromSplitSidebar
        self.presentationStyle = presentationStyle
        self.reloadToken = reloadToken
        self.navigation = navigation
        self.openAgent = openAgent
        self._occupancy = State(initialValue: AgentWorkflowOccupancy(runs: initialActiveRuns))
        self._recentWorkflowRuns = State(
            initialValue: initialActiveRuns.map { AgentWorkflowRecentRunLoader.allBaselineRuns(from: $0) } ?? []
        )
    }

    private var draftKey: AgentWorkflowNavigation.StartDraftKey {
        AgentWorkflowNavigation.StartDraftKey(route: endpoint.id, hostID: hostID, definitionID: definitionID)
    }

    private var blocksInitialStartForNewAgent: Bool {
        pendingStart == nil && createdAgent != nil
    }

    private var unassignedRoleIDs: Set<UUID> {
        unfilledRoleIDs
    }

    private var blocksStartForUnassignedRoles: Bool {
        pendingStart == nil && !unfilledRoleIDs.isEmpty
    }

    private var blocksStartForPrebindConflict: Bool {
        pendingStart == nil && blockedByPrebindConflict
    }

    private var blocksStartForMissingRoom: Bool {
        pendingStart == nil && selectedStartRoomID == nil
    }

    private var effectiveHomeDirectoriesByHostID: [UUID: String] {
        var map = roomCatalog?.homeDirectoriesByHostID ?? [:]
        if map[hostID] == nil, let localHome = endpoint.hostHomeDirectory, !localHome.isEmpty {
            map[hostID] = localHome
        }
        return map
    }

    private var allowedAgentIDs: Set<AgentID>? {
        guard let roomID = selectedStartRoomID, let room = roomStore?.room(id: roomID) else { return nil }
        return Set(room.members.map(\.agentID))
    }

    private var scopedInstances: [AgentWorkflowInstance] {
        guard selectedStartRoomID != nil else { return [] }
        if let allowed = allowedAgentIDs {
            return instances.filter { allowed.contains($0.agentID) }
        }
        return instances
    }

    private var isReadOnlyBuiltIn: Bool {
        savedDefinition?.isReadOnlyBuiltIn == true
    }

    private var builtInScenario: AgentWorkflowScenario? {
        guard isReadOnlyBuiltIn else { return nil }
        return savedDefinition?.builtInScenario
    }

    private var defaultBuiltInMaxRounds: Int? {
        guard let scenario = builtInScenario else { return nil }
        return scenario.defaultMaximumRounds(publish: presetPublish)
    }

    private var presetMaxRoundsValidation: AgentWorkflowRoundLimitValidation? {
        guard defaultBuiltInMaxRounds != nil else { return nil }
        return AgentWorkflowRoundLimitInput.validate(presetMaxRoundsText, minimum: 1)
    }

    private var hasInvalidPresetMaxRounds: Bool {
        guard let validation = presetMaxRoundsValidation else { return false }
        return validation.value == nil
    }

    private var presetMaxRoundsOverride: Int? {
        guard let defaultMax = defaultBuiltInMaxRounds, let value = presetMaxRoundsValidation?.value else {
            return nil
        }
        return value == defaultMax ? nil : value
    }

    private var hasPresetMaxRoundsDraftChanges: Bool {
        guard let defaultMax = defaultBuiltInMaxRounds else { return false }
        if hasInvalidPresetMaxRounds {
            return true
        }
        if let value = presetMaxRoundsValidation?.value {
            return value != defaultMax
        }
        return false
    }

    private var blocksStartForInvalidPresetMaxRounds: Bool {
        pendingStart == nil && hasInvalidPresetMaxRounds
    }

    private var blocksStartForUnsupportedPresetMaxRounds: Bool {
        pendingStart == nil && presetMaxRoundsOverride != nil && !endpoint.supportsPresetMaxRounds
    }

    private var currentPresetOptions: AgentWorkflowPresetOptions? {
        guard let scenario = builtInScenario else { return nil }
        let options: AgentWorkflowPresetOptions
        if scenario.group == .development {
            options = AgentWorkflowPresetOptions(
                commit: presetCommit ? true : nil,
                acceptance: presetAcceptance ? true : nil,
                maximumRounds: presetMaxRoundsOverride
            )
        } else if scenario == .release {
            options = AgentWorkflowPresetOptions(
                publish: presetPublish ? true : nil,
                requiresArtifacts: presetPublish ? (presetRequiresArtifacts ? nil : false) : nil,
                maximumRounds: presetPublish ? presetMaxRoundsOverride : nil
            )
        } else {
            return nil
        }
        return options.isEmpty ? nil : options
    }

    private var rolesModifiedFromSaved: Bool {
        guard let definition, let savedDefinition else { return false }
        let baselineUnfilled: Set<UUID> = savedDefinition.usesRoles == true
            ? Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: savedDefinition, instances: instances))
            : []
        return definition.agentTargets != savedDefinition.agentTargets
            || definition.agentLaunchSpecs != savedDefinition.agentLaunchSpecs
            || unfilledRoleIDs != baselineUnfilled
    }

    private var rolesModifiedFromInitial: Bool {
        guard let definition else { return false }
        let baseline = initialPreparedDefinition ?? savedDefinition
        guard let baseline else { return false }
        return definition.agentTargets != baseline.agentTargets
            || definition.agentLaunchSpecs != baseline.agentLaunchSpecs
            || unfilledRoleIDs != initialPreparedUnfilledRoleIDs
    }

    private var hasUncommittedDraftChanges: Bool {
        guard definition != nil else { return !importedIDs.isEmpty }
        return taskInputModified
            || input != savedInitialInput
            || !importedIDs.isEmpty
            || rolesModifiedFromInitial
            || expiresAtModified
            || currentPresetOptions != nil
            || hasPresetMaxRoundsDraftChanges
            || selectedStartRoomID != initialPreparedStartRoomID
    }

    private var activeFocusRequestID: Int {
        guard presentationStyle.isEmbedded, isWorkflowWorkspaceVisible else { return 0 }
        guard let pending = navigation.pendingTaskFocus, pending.key == draftKey else { return 0 }
        return pending.id
    }

    private var roomGroups: [AgentWorkflowRoomGroup] {
        let preferredDir: String? = if let selectedRoomID, selectedRoomID.hasPrefix("dir:") {
            selectedRoomID.split(separator: ":", maxSplits: 2).dropFirst(2).first.map(String.init)
        } else {
            nil
        }
        return AgentWorkflowRoomGroup.buildDirectoryGroups(
            instances: scopedInstances,
            occupancy: occupancy,
            homeDirectory: endpoint.hostHomeDirectory,
            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
            preferredDirectoryNormalized: preferredDir
        )
    }

    private var selectedRoomGroup: AgentWorkflowRoomGroup? {
        guard let selectedRoomID else { return nil }
        return roomGroups.first { $0.id == selectedRoomID }
    }

    private var effectivePinnedAnchorAgentID: AgentID? {
        guard
            let preboundAgent,
            let currentDef = definition ?? savedDefinition,
            let entryID = AgentWorkflowRoleMatcher.entryRoleID(in: currentDef) else { return nil }
        let currentEntryAgentID = currentDef.agentTargets?[entryID]?.agentID
            ?? currentDef.instance(for: entryID, in: scopedInstances)?.agentID
        guard currentEntryAgentID == preboundAgent.agentID else { return nil }
        return preboundAgent.agentID
    }

    private var lockedDirectoriesByHostID: [UUID: String] {
        guard let definition else { return [:] }
        return AgentWorkflowCandidatePriority.referenceDirectoriesByHostID(
            definition: definition,
            instances: scopedInstances,
            directoryCheck: directoryCheck,
            pinnedAnchorAgentID: effectivePinnedAnchorAgentID,
            homeDirectory: endpoint.hostHomeDirectory,
            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID
        ).mapValues(\.normalized)
    }

    private var quickFillRoomGroups: [AgentWorkflowRoomGroup] {
        let locked = lockedDirectoriesByHostID
        guard !locked.isEmpty else { return roomGroups }
        return roomGroups.filter { group in
            let groupHostID = targetHostID(for: group)
            guard let lockedDir = locked[groupHostID] else { return true }
            return group.normalizedDirectory == lockedDir
        }
    }

    private var sameDirectorySuggestions: [UUID: AgentWorkflowInstance] {
        guard let definition, occupancy.isKnown else { return [:] }
        var suggestions: [UUID: AgentWorkflowInstance] = [:]
        for role in AgentWorkflowRoleMatcher.activeRoles(in: definition) {
            if
                let suggestion = AgentWorkflowRoleMatcher.sameDirectorySuggestion(
                    for: role.id,
                    definition: definition,
                    instances: scopedInstances,
                    occupancy: occupancy,
                    sessionDirectories: sessionDirectories,
                    homeDirectory: endpoint.hostHomeDirectory,
                    homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                    recentRuns: recentWorkflowRuns,
                    allowedAgentIDs: allowedAgentIDs
                ) {
                suggestions[role.id] = suggestion
            }
        }
        return suggestions
    }

    private var localDirectoryCheck: AgentWorkflowDirectoryCheck? {
        guard let definition else { return nil }
        return AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: scopedInstances,
            sessionDirectories: sessionDirectories,
            homeDirectory: endpoint.hostHomeDirectory,
            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID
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
                return "Could not verify role folders on this Host Mac (\(agentError)). Retry or update CtrlX on that Mac."
            }
            if needsSessionDirectories, let sessionDirectoriesError, !refreshingSessionDirectories {
                return "Could not verify Host folders on this Host Mac (\(sessionDirectoriesError)). Retry or update CtrlX on that Mac."
            }
            return "Checking role working folders before starting on this Host Mac…"
        }
        if let agentError {
            return "Could not verify role folders on this Host Mac (\(agentError)). Retry or update CtrlX on that Mac."
        }
        if needsSessionDirectories, let sessionDirectoriesError {
            return "Could not verify Host folders on this Host Mac (\(sessionDirectoriesError)). Retry or update CtrlX on that Mac."
        }
        if directoryCheck?.hasUnresolvedRoles == true {
            return "Could not confirm all participating role folders on this Host Mac. Refresh Agents, choose available Agents in the same folder, or update CtrlX on that Mac."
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
        guard let check = directoryCheck else { return false }
        return check.blocksStart
    }

    private var isDiscardingDraft: Bool {
        navigation.isDiscardingActiveDraft || isDiscardingSheet
    }

    private var startDisabled: Bool {
        definition == nil
            || busy
            || deletingDefinition
            || importing
            || !endpoint.isConnected
            || isDiscardingDraft
            || blocksInitialStartForNewAgent
            || blocksStartForMissingRoom
            || blocksStartForDirectoryMismatch
            || blocksStartForUnassignedRoles
            || blocksStartForPrebindConflict
            || blocksStartForInvalidPresetMaxRounds
            || blocksStartForUnsupportedPresetMaxRounds
    }

    private var usePopoverPicker: Bool {
        #if os(macOS)
            return presentationStyle.isEmbedded
        #else
            return false
        #endif
    }

    var body: some View {
        attachDraftLifecycle(attachSheetsAndDialogs(rootContent))
    }

    @ViewBuilder private var rootContent: some View {
        switch presentationStyle {
        case .sheet:
            NavigationStack {
                VStack(spacing: 0) {
                    if navigation.queuedExternalNavigation != nil {
                        queuedNotificationBanner
                        Divider()
                    }
                    formContent
                        .disabled(isDiscardingDraft)
                }
                .navigationTitle("Start workflow")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        startButton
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
                        }
                        .disabled(busy || isDiscardingDraft)
                        .accessibilityIdentifier("workflow-start-close")
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 500, idealWidth: 620, minHeight: 420, idealHeight: 580)
            #endif
            .interactiveDismissDisabled(busy || importing || !importedIDs.isEmpty || pendingStart != nil || isDiscardingDraft)

        case let .embedded(onOpenDetails, onEdit, _):
            VStack(spacing: 0) {
                embeddedHeader(onOpenDetails: onOpenDetails, onEdit: onEdit)
                Divider()
                if navigation.queuedExternalNavigation != nil {
                    queuedNotificationBanner
                    Divider()
                }
                formContent
                    .disabled(isDiscardingDraft)
            }
        }
    }

    private func attachSheetsAndDialogs<Content: View>(_ content: Content) -> some View {
        content
            .sheet(item: $autoCreatingRole, onDismiss: {
                navigation.unregisterInternalSheet(autoCreateSheetID)
                navigation.flushQueuedExternalNavigationIfClean()
            }) { role in
                if let definition {
                    AgentWorkflowAutoCreateRoleView(
                        endpoint: endpoint,
                        hostID: hostID,
                        role: role,
                        initial: definition.launchSpec(for: role.id),
                        workflowWorkingDirectory: definition.workingDirectory,
                        roomID: selectedStartRoomID,
                        availableHosts: (roomCatalog?.hosts ?? []).map { ($0.hostID, $0.hostName) },
                        launchCatalogsByHostID: roomCatalog?.launchCatalogsByHostID ?? [:],
                        hostStatusesByID: roomCatalog?.hostStatusesByHostID ?? [:],
                        availableForkRoles: forkRoleOptions(in: definition, excluding: role.id),
                        availableForkAgents: scopedInstances,
                        lockedWorkingDirectoryByHostID: AgentWorkflowCandidatePriority.referenceDirectoriesByHostID(
                            definition: definition,
                            instances: scopedInstances,
                            directoryCheck: directoryCheck,
                            pinnedAnchorAgentID: effectivePinnedAnchorAgentID,
                            excludingRoleID: role.id,
                            homeDirectory: endpoint.hostHomeDirectory,
                            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID
                        ).mapValues(\.normalized),
                        homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                        followedWorkingDirectory: AgentWorkflowModelSettings.followedWorkingDirectory(
                            for: role.id,
                            in: definition,
                            instances: scopedInstances,
                            sessionDirectories: sessionDirectories,
                            targetHostID: definition.launchSpec(for: role.id)?.hostID ?? hostID,
                            launchCatalogsByHostID: roomCatalog?.launchCatalogsByHostID ?? [:]
                        ),
                        followedWorkingDirectoryForHost: { targetHostID in
                            AgentWorkflowModelSettings.followedWorkingDirectory(
                                for: role.id,
                                in: definition,
                                instances: scopedInstances,
                                sessionDirectories: sessionDirectories,
                                targetHostID: targetHostID,
                                launchCatalogsByHostID: roomCatalog?.launchCatalogsByHostID ?? [:]
                            )
                        },
                        allowsRemoval: false
                    ) { spec in
                        explicitSelectedAgentIDsByRoleID.removeValue(forKey: role.id)
                        updateRoleAssignment(for: role.id) { $0.setLaunchSpec(spec, for: role.id) }
                    }
                    .onAppear { navigation.registerInternalSheet(autoCreateSheetID, route: endpoint.id, blocksAutoDismiss: true) }
                }
            }
            .sheet(item: $duplicatingDraft, onDismiss: {
                navigation.unregisterInternalSheet(duplicateSheetID)
                navigation.flushQueuedExternalNavigationIfClean()
            }) { draft in
                AgentWorkflowEditor(
                    endpoint: endpoint,
                    definition: draft,
                    isNew: true,
                    createAgent: createAgent,
                    initialActiveRuns: initialActiveRuns,
                    initialInstances: hasLoadedInstances ? instances : nil
                )
                .onAppear { navigation.registerInternalSheet(duplicateSheetID, route: endpoint.id, blocksAutoDismiss: true) }
            }
            .sheet(item: $choosingRoleAgent) { role in
                if let definition {
                    AgentWorkflowAgentPicker(
                        instances: scopedInstances,
                        definition: definition,
                        purpose: .role(role.id),
                        occupancy: occupancy,
                        checkingOccupancy: refreshingOccupancy,
                        sessions: launchCatalog?.sessions ?? [],
                        sessionDirectories: sessionDirectories,
                        homeDirectory: endpoint.hostHomeDirectory,
                        homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                        roomID: selectedStartRoomID,
                        allowedAgentIDs: allowedAgentIDs,
                        explicitSelectedAgentID: explicitSelectedAgentIDsByRoleID[role.id],
                        preferredRoomID: selectedRoomID,
                        savedDefinition: savedDefinition,
                        historyAnchorAgentID: effectiveHistoryAnchorAgentID(for: role.id),
                        recentRuns: recentWorkflowRuns,
                        hostNamesByHostID: roomCatalog?.hostNamesByHostID ?? [:],
                        isPopover: false,
                        refreshing: refreshingAgents,
                        error: agentError,
                        refresh: {
                            await refreshForPicker(roleID: role.id)
                        },
                        onAutoCreate: {
                            guard !busy, !importing, pendingStart == nil else { return }
                            autoCreatingRole = role
                        },
                        onNewAgent: (createAgent == nil || selectedStartRoomID == nil) ? nil : {
                            beginNewAgentCreation(for: role.id)
                        }
                    ) { instance in
                        explicitSelectedAgentIDsByRoleID[role.id] = instance.agentID
                        updateRoleAssignment(for: role.id) { $0.bind(instance.target, to: role.id) }
                    }
                }
            }
            .sheet(isPresented: $showingCreation, onDismiss: {
                creation = nil
                if createdAgent == nil {
                    creatingRoleID = nil
                    creatingRoomID = nil
                }
                navigation.unregisterInternalSheet(creationSheetID)
                navigation.flushQueuedExternalNavigationIfClean()
            }) {
                VStack {
                    if let creation {
                        let lockedPref = lockedDirectoryForNewAgent(excluding: creatingRoleID)
                        AgentWorkflowNewAgentView(
                            creation: creation,
                            preferredSession: definition?.creationSession,
                            preferredDirectory: lockedPref.map { $0.raw ?? $0.normalized },
                            workflowName: definition?.name ?? ""
                        ) {
                            createdAgent = $0
                            createdAgentRoomID = creatingRoomID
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
                .onAppear { navigation.registerInternalSheet(creationSheetID, route: endpoint.id, blocksAutoDismiss: true) }
                .task {
                    guard let createAgent, !loadingCreation else { return }
                    loadingCreation = true
                    creationError = nil
                    defer { loadingCreation = false }
                    do {
                        guard let roomID = creatingRoomID ?? selectedStartRoomID else {
                            throw AgentWorkflowError("Choose a Room before creating a new Agent.")
                        }
                        if let roomStore {
                            try await verifyRoomReadyForNewAgent(roomID: roomID, roomStore: roomStore)
                        }
                        let options = try await createAgent(hostID)
                        try Task.checkCancellation()
                        creation = AgentWorkflowAgentCreation(
                            hostID: options.hostID,
                            sessions: options.sessions,
                            agents: options.agents,
                            directorySource: options.directorySource
                        ) { session, request in
                            guard selectedStartRoomID == roomID else {
                                throw AgentWorkflowError("The selected Room changed. Reopen New Agent from the current Room.")
                            }
                            if let locked = lockedDirectoryForNewAgent(excluding: creatingRoleID) {
                                let requestedNorm = AgentWorkflowDirectoryPath.normalize(
                                    request.workingDirectory ?? "",
                                    homeDirectory: endpoint.hostHomeDirectory
                                )
                                guard !requestedNorm.isEmpty, requestedNorm == locked.normalized else {
                                    let display = AgentWorkflowDirectoryPath.boundedForDisplay(
                                        locked.raw ?? locked.normalized,
                                        maxUTF8Bytes: 120
                                    )
                                    throw AgentWorkflowError("Choose the locked working directory '\(display)' to match the other workflow roles, or clear existing roles first.")
                                }
                            }
                            if let roomStore {
                                try await verifyRoomReadyForNewAgent(roomID: roomID, roomStore: roomStore)
                            }
                            return try await options.launch(session, request)
                        }
                    } catch {
                        if !Task.isCancelled {
                            creationError = error.localizedDescription
                        }
                    }
                }
            }
            .confirmationDialog("Delete this configuration?", isPresented: $confirmingDeleteDefinition) {
                if let definition, case let .embedded(_, _, onDeleted) = presentationStyle {
                    Button("Delete configuration", role: .destructive) {
                        deleteEmbeddedDefinition(definition, onDeleted: onDeleted)
                    }
                    .disabled(busy || deletingDefinition || !endpoint.isConnected)
                }
            } message: {
                Text("Existing runs keep their saved configuration and results.")
            }
            .alert(
                "Replace draft with pending start?",
                isPresented: Binding(
                    get: { pendingConflictTakeover != nil },
                    set: {
                        if !$0 {
                            pendingConflictTakeover = nil
                        }
                    }
                )
            ) {
                Button("Discard Draft & Load Retry", role: .destructive) {
                    guard let expectedRequestID = pendingConflictTakeover?.pendingStartRequestID else {
                        pendingConflictTakeover = nil
                        return
                    }
                    pendingConflictTakeover = nil
                    if
                        let latest = navigation.unconfirmedStartStore.draft(for: draftKey),
                        latest.hasUnconfirmedStart,
                        latest.pendingStartRequestID == expectedRequestID {
                        adoptExternalUnconfirmedStart(latest)
                        error = "Loaded the pending unconfirmed start. Review and retry it."
                    } else if navigation.unconfirmedStartStore.draft(for: draftKey)?.hasUnconfirmedStart == true {
                        error = "The pending start changed in another window. Your draft was kept; click Start again to review the latest pending request."
                    } else {
                        error = "The pending start already finished. Review your draft before starting."
                    }
                }
                .accessibilityIdentifier("workflow-conflict-confirm-adopt")
                Button("Keep Editing", role: .cancel) {
                    pendingConflictTakeover = nil
                }
                .accessibilityIdentifier("workflow-conflict-keep-editing")
            } message: {
                Text("Another window already has an unconfirmed start for this workflow. Loading it to retry will discard your unsaved task edits, role changes, and draft images in this window.")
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
    }

    private func attachDraftLifecycle<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: hasUncommittedDraftChanges) { _, _ in
                syncActiveStartDraft()
                syncInternalSheetRegistration()
                navigation.flushQueuedExternalNavigationIfClean()
            }
            .onChange(of: pendingStart != nil) { _, _ in
                syncActiveStartDraft()
                syncInternalSheetRegistration()
                navigation.flushQueuedExternalNavigationIfClean()
            }
            .onChange(of: importing) { _, isImporting in
                if isImporting {
                    lateImportGuard.abandonLateImports = false
                }
                syncActiveStartDraft()
                syncInternalSheetRegistration()
                navigation.flushQueuedExternalNavigationIfClean()
            }
            .onChange(of: busy) { _, _ in
                syncActiveStartDraft()
                syncInternalSheetRegistration()
                navigation.flushQueuedExternalNavigationIfClean()
            }
            .onChange(of: input) { _, _ in
                if !isRestoringState, definition != nil {
                    taskInputModified = input != savedInitialInput
                }
                syncActiveStartDraft()
            }
            .onChange(of: importedIDs) { _, _ in
                syncActiveStartDraft()
            }
            .onChange(of: definition?.agentTargets) { _, _ in
                syncActiveStartDraft()
            }
            .onChange(of: definition?.agentLaunchSpecs) { _, _ in
                syncActiveStartDraft()
            }
            .onChange(of: unfilledRoleIDs) { _, _ in
                syncActiveStartDraft()
            }
            .onChange(of: selectedRoomID) { _, _ in
                syncActiveStartDraft()
            }
            .onChange(of: expiresAt) { _, _ in
                syncActiveStartDraft()
            }
            .onChange(of: expiresAtModified) { _, _ in
                syncActiveStartDraft()
                syncInternalSheetRegistration()
            }
            .onChange(of: isWorkflowWorkspaceVisible) { _, visible in
                if presentationStyle.isEmbedded, !visible {
                    navigation.clearTaskFocus(for: draftKey)
                }
            }
            .onChange(of: navigation.draftResetToken) { _, _ in
                guard presentationStyle.isEmbedded, pendingStart == nil else { return }
                resetEmbeddedDraftAfterConfirmedDiscard()
            }
            .onChange(of: navigation.internalSheetDismissToken(for: endpoint.id)) { _, _ in
                autoCreatingRole = nil
                choosingRoleAgent = nil
                showingCreation = false
                duplicatingDraft = nil
            }
            .onChange(of: navigation.resolvedStartRequestVersion) { _, _ in
                guard
                    case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = pendingStart,
                    navigation.isStartRequestResolved(requestID) else { return }
                clearResolvedExternalPendingStart()
            }
            .onChange(of: navigation.discardedAttachmentsVersion) { _, _ in
                stripExternallyDiscardedAttachments()
            }
            .onChange(of: navigation.hasInternalSheet) { wasShowing, isShowing in
                guard presentationStyle.isEmbedded, wasShowing, !isShowing else { return }
                syncActiveStartDraft()
            }
            .onAppear {
                isDismissingSheet = false
                syncActiveStartDraft()
                syncInternalSheetRegistration()
            }
            .onDisappear {
                // Keep persisted embedded draft and unconfirmed pendingStart intact across
                // transient disappearances (iOS Tab switches, conflict Run push/pop) and
                // across sheet dismissals so unconfirmed starts remain idempotently retryable.
                navigation.unregisterInternalSheet(autoCreateSheetID)
                navigation.unregisterInternalSheet(creationSheetID)
                navigation.unregisterInternalSheet(duplicateSheetID)
                if presentationStyle.isEmbedded {
                    persistEmbeddedDraftState()
                    navigation.clearTaskFocus(for: draftKey)
                } else {
                    persistUnconfirmedSheetStartIfNeeded()
                    let preserveForRemovedHost = navigation.isRouteAvailable?(endpoint.id) == false
                    navigation.unregisterInternalSheet(sheetRegistrationID, preserveSheetDraft: preserveForRemovedHost)
                    navigation.flushQueuedExternalNavigationIfClean()
                }
            }
            .task(id: startRoomReloadGeneration) {
                guard startRoomReloadGeneration > 0, definition != nil else { return }
                _ = await refreshInstances(clearingDirectoryRejection: true)
            }
            .task(id: needsSessionDirectories) {
                guard needsSessionDirectories else { return }
                _ = await refreshSessionDirectories(clearingDirectoryRejection: false, refreshHost: true)
            }
            .task(id: "\(definition?.id.uuidString ?? ""):\(definition?.agents.isEmpty ?? true):\(needsSessionDirectories)") {
                guard definition?.agents.isEmpty == false, !needsSessionDirectories, launchCatalog == nil else { return }
                _ = await refreshOptionalLaunchCatalog()
            }
            .task(id: "\(definition?.agents.isEmpty ?? true):\(occupancyRefreshRequest)") {
                guard definition?.agents.isEmpty == false else { return }
                if occupancyRefreshRequest == 0, didPreloadOccupancyInInitialLoad {
                    didPreloadOccupancyInInitialLoad = false
                    return
                }
                await refreshOccupancy()
            }
            .task(id: "\(loadRetry):\(reloadToken)") {
                await loadInitialState()
            }
    }

    private var startButton: some View {
        Button(pendingStart == nil ? "Start" : "Retry") {
            if let definition {
                start(definition)
            }
        }
        #if os(macOS)
        .keyboardShortcut(.return, modifiers: .command)
        .help(pendingStart == nil ? "Start workflow (⌘↩)" : "Retry start (⌘↩)")
        #endif
        .disabled(startDisabled)
        .accessibilityIdentifier("workflow-start-confirm")
    }

    private static func definitionHeaderSummary(definition: AgentWorkflowDefinition, hostName: String) -> String {
        if let loop = definition.loop {
            let unit = loop.maximumRounds == 1 ? "round" : "rounds"
            return "\(definition.nodes.count) steps · Up to \(loop.maximumRounds) \(unit) · \(hostName)"
        }
        return "\(definition.nodes.count) steps · \(hostName)"
    }

    private func setUserPresetCommit(_ isEnabled: Bool) {
        guard presetCommit != isEnabled else { return }
        presetCommit = isEnabled
        rebuildBuiltInDefinition()
        syncActiveStartDraft()
        syncInternalSheetRegistration()
    }

    private func setUserPresetAcceptance(_ isEnabled: Bool) {
        guard presetAcceptance != isEnabled else { return }
        presetAcceptance = isEnabled
        rebuildBuiltInDefinition()
        syncActiveStartDraft()
        syncInternalSheetRegistration()
    }

    private func setUserPresetPublish(_ isPublishing: Bool) {
        guard presetPublish != isPublishing else { return }
        presetPublish = isPublishing
        if builtInScenario == .release {
            if isPublishing {
                let defaultMax = AgentWorkflowScenario.release.defaultMaximumRounds(publish: true) ?? 10
                presetMaxRoundsText = String(defaultMax)
            } else {
                presetMaxRoundsText = ""
            }
        }
        rebuildBuiltInDefinition()
        syncActiveStartDraft()
        syncInternalSheetRegistration()
    }

    private func setUserPresetRequiresArtifacts(_ requiresArtifacts: Bool) {
        guard presetRequiresArtifacts != requiresArtifacts else { return }
        presetRequiresArtifacts = requiresArtifacts
        rebuildBuiltInDefinition()
        syncActiveStartDraft()
        syncInternalSheetRegistration()
    }

    private func setUserPresetMaxRoundsText(_ text: String) {
        guard presetMaxRoundsText != text else { return }
        presetMaxRoundsText = text
        if !hasInvalidPresetMaxRounds {
            rebuildBuiltInDefinition()
        }
        syncActiveStartDraft()
        syncInternalSheetRegistration()
    }

    private func presetMaxRoundsStepperValue(defaultMax: Int) -> Binding<Int> {
        Binding(
            get: {
                if let parsed = presetMaxRoundsValidation?.value {
                    return parsed
                }
                return defaultMax
            },
            set: { next in
                let clamped = min(max(next, 1), AgentWorkflowLoop.maximumAllowedRounds)
                setUserPresetMaxRoundsText(String(clamped))
            }
        )
    }

    @ViewBuilder
    private func presetMaxRoundsControls(defaultMax: Int, disabled: Bool, resetDisabled: Bool) -> some View {
        HStack(spacing: 8) {
            if presetMaxRoundsOverride != nil || hasInvalidPresetMaxRounds {
                Button("Reset") {
                    setUserPresetMaxRoundsText(String(defaultMax))
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(resetDisabled)
                .accessibilityIdentifier("workflow-start-preset-max-rounds-reset")
            }
            TextField(
                "",
                text: Binding(
                    get: { presetMaxRoundsText },
                    set: { setUserPresetMaxRoundsText($0) }
                ),
                prompt: Text("\(defaultMax)")
            )
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 64, maxWidth: 96)
                .disabled(disabled)
            #if os(iOS)
                .keyboardType(.numberPad)
            #endif
                .accessibilityLabel("Max rounds")
                .accessibilityIdentifier("workflow-start-preset-max-rounds-field")
            Stepper("", value: presetMaxRoundsStepperValue(defaultMax: defaultMax), in: 1...AgentWorkflowLoop.maximumAllowedRounds)
                .labelsHidden()
                .disabled(disabled)
                .accessibilityLabel("Adjust max rounds")
                .accessibilityIdentifier("workflow-start-preset-max-rounds-stepper")
        }
    }

    private func embeddedHeader(onOpenDetails: @escaping () -> Void, onEdit: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(definition?.name ?? "Start workflow")
                    .font(.headline)
                    .lineLimit(1)
                if let definition {
                    Text(Self.definitionHeaderSummary(definition: definition, hostName: endpoint.name))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("workflow-start-header-summary")
                }
            }
            Spacer(minLength: 8)
            Button("Details") { onOpenDetails() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(definition == nil || busy || isDiscardingDraft)
                .accessibilityIdentifier("workflow-open-configuration-details")
            if isReadOnlyBuiltIn {
                Button("Duplicate") {
                    if let savedDefinition {
                        duplicatingDraft = savedDefinition.duplicated(applying: currentPresetOptions)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(definition == nil || busy || !endpoint.isConnected || pendingStart != nil || isDiscardingDraft || hasInvalidPresetMaxRounds)
                .accessibilityIdentifier("workflow-duplicate-configuration")
            } else {
                Button("Edit") { onEdit() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(definition == nil || busy || !endpoint.isConnected || pendingStart != nil || isDiscardingDraft)
                    .accessibilityIdentifier("workflow-edit-configuration")
            }
            startButton
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var queuedNotificationBanner: some View {
        AgentWorkflowQueuedNotificationBanner(
            externalTag: navigation.queuedExternalNavigation?.externalTag,
            hasUnconfirmedStart: pendingStart != nil,
            disabled: busy || isDiscardingDraft,
            onOpen: { beginConfirmQueuedNotification() },
            onStay: { navigation.dismissQueuedExternalNavigation() }
        )
    }

    private var formContent: some View {
        Form {
            if let definition {
                let currentDirectoryCheck = directoryCheck
                Section("Room") {
                    if (roomStore?.rooms.isEmpty == false) || selectedStartRoomID != nil {
                        Picker(
                            "Room",
                            selection: Binding(
                                get: { selectedStartRoomID },
                                set: { selectStartRoom($0) }
                            )
                        ) {
                            Text("Choose a Room").tag(UUID?.none)
                            ForEach(roomStore?.rooms ?? []) { room in
                                Text(room.name).tag(Optional(room.id))
                            }
                            if let selectedStartRoomID, roomStore?.room(id: selectedStartRoomID) == nil {
                                Text("Selected Room").tag(Optional(selectedStartRoomID))
                            }
                        }
                        .disabled(busy || importing || pendingStart != nil)
                        .accessibilityIdentifier("workflow-start-room")
                        if selectedStartRoomID == nil {
                            Text("Choose a Room to run this workflow. Only Agents in the selected Room can participate.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("workflow-start-room-required")
                        }
                    } else {
                        Text("Create a Room first before starting a workflow.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-start-no-rooms")
                    }
                    if preboundUngroupedRoomNotice {
                        Text("This Agent does not belong to a Room yet. Add it to a Room or choose a Room and its Agents below before starting.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-start-prebound-ungrouped")
                    }
                    if roomStore?.isReadOnlyCache == true {
                        Text("Room storage is offline (read-only cache). Existing local Room Agents can run; creating or forking Agents will pause until reconnected.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let scenario = builtInScenario {
                    let hasOptions = scenario.group == .development || scenario == .release
                    if hasOptions {
                        Section("Preset options") {
                            if scenario.group == .development {
                                let supportsAcceptanceOption = endpoint.supportsAcceptance && (savedDefinition?.revision ?? 0) >= 9
                                Toggle(
                                    "Acceptance testing (Design & Verify test cases)",
                                    isOn: Binding(
                                        get: { presetAcceptance },
                                        set: { setUserPresetAcceptance($0) }
                                    )
                                )
                                .disabled(busy || pendingStart != nil || !endpoint.supportsEnhancements || !supportsAcceptanceOption)
                                .accessibilityIdentifier("workflow-start-preset-acceptance")
                                Toggle(
                                    "Commit reviewed changes locally",
                                    isOn: Binding(
                                        get: { presetCommit },
                                        set: { setUserPresetCommit($0) }
                                    )
                                )
                                .disabled(busy || pendingStart != nil || !endpoint.supportsEnhancements)
                                .accessibilityIdentifier("workflow-start-preset-commit")
                                if endpoint.supportsEnhancements, !supportsAcceptanceOption {
                                    Text("Update CtrlX on this Host Mac to use acceptance testing (Design & Verify test cases).")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .accessibilityIdentifier("workflow-start-preset-acceptance-unsupported")
                                }
                            } else if scenario == .release {
                                Toggle(
                                    "Publish after human approval",
                                    isOn: Binding(
                                        get: { presetPublish },
                                        set: { setUserPresetPublish($0) }
                                    )
                                )
                                    .disabled(busy || pendingStart != nil || !endpoint.supportsEnhancements)
                                    .accessibilityIdentifier("workflow-start-preset-publish")
                                if presetPublish {
                                    Toggle(
                                        "Verify local Git HEAD and artifact SHA-256",
                                        isOn: Binding(
                                            get: { presetRequiresArtifacts },
                                            set: { setUserPresetRequiresArtifacts($0) }
                                        )
                                    )
                                        .disabled(busy || pendingStart != nil || !endpoint.supportsEnhancements)
                                        .accessibilityIdentifier("workflow-start-preset-requires-artifacts")
                                }
                            }
                            if let defaultMax = defaultBuiltInMaxRounds {
                                let resetDisabled = busy || pendingStart != nil || !endpoint.supportsEnhancements
                                let maxRoundsDisabled = resetDisabled || !endpoint.supportsPresetMaxRounds
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Max rounds")
                                                .fixedSize(horizontal: true, vertical: false)
                                            Text("Default: \(defaultMax)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 4)
                                        presetMaxRoundsControls(defaultMax: defaultMax, disabled: maxRoundsDisabled, resetDisabled: resetDisabled)
                                    }
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(spacing: 6) {
                                            Text("Max rounds")
                                            Text("(Default: \(defaultMax))")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        presetMaxRoundsControls(defaultMax: defaultMax, disabled: maxRoundsDisabled, resetDisabled: resetDisabled)
                                    }
                                }
                                if let validationError = presetMaxRoundsValidation?.errorMessage(requiresIncrease: false) {
                                    Text(validationError)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("workflow-start-preset-max-rounds-error")
                                }
                                if endpoint.supportsEnhancements, !endpoint.supportsPresetMaxRounds {
                                    Text("Update CtrlX on \(endpoint.name) to customize max rounds for built-in workflows.")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("workflow-start-preset-max-rounds-unsupported")
                                }
                            }
                            if !endpoint.supportsEnhancements {
                                Text("Update CtrlX on this Host Mac to use built-in preset options.")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            Text("Applies to this run only. The built-in preset defaults stay unchanged.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !definition.agents.isEmpty {
                    Section {
                        if let catalog = roomCatalog {
                            let hostIssues = catalog.hosts.filter { !$0.isConnected || !$0.isAuthorized || $0.issue != nil }
                            if !hostIssues.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(hostIssues) { host in
                                        let detail = host.issue ?? (
                                            !host.isConnected
                                                ? "\(host.hostName) is offline."
                                                : "Enable Room Workflow Delegation on \(host.hostName) in Settings → Remote Access."
                                        )
                                        Label(detail, symbol: .exclamationmarkTriangle)
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .accessibilityIdentifier("workflow-start-room-host-issues")
                            }
                        }
                        roomQuickFillBar(definition: definition)
                        if let legacyBlock = legacyHostDirectoryVerificationBlockMessage {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(legacyBlock)
                                    .font(.caption).foregroundStyle(.orange)
                                    .accessibilityIdentifier("workflow-start-legacy-host-directory-pending")
                                if !refreshingAgents, !refreshingSessionDirectories {
                                    Button("Retry folder check") {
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
                            Text("Could not confirm the latest role working folders. Refresh folders or choose another Agent before starting.")
                                .font(.caption).foregroundStyle(.orange)
                                .accessibilityIdentifier("workflow-start-directory-refresh-required")
                        } else if let currentDirectoryCheck, currentDirectoryCheck.hasWarning {
                            AgentWorkflowDirectoryWarningBanner(check: currentDirectoryCheck, context: .start)
                        }
                        if currentDirectoryCheck?.hasWarning == true || startRejection?.directoryMismatch != nil || rejectedDirectoryFallback != nil {
                            Button("Refresh folders") {
                                Task {
                                    let instancesOK = await refreshInstances(clearingDirectoryRejection: false)
                                    let sessionsOK = needsSessionDirectories
                                        ? await refreshSessionDirectories(clearingDirectoryRejection: false)
                                        : true
                                    if instancesOK, sessionsOK, canClearDirectoryRejection {
                                        rejectedDirectoryFallback = nil
                                        if startRejection?.directoryMismatch != nil {
                                            startRejection = nil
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
                            instances: scopedInstances,
                            occupancy: occupancy,
                            checkingOccupancy: refreshingOccupancy,
                            directoryCheck: currentDirectoryCheck,
                            sessionDirectories: sessionDirectories,
                            sessions: launchCatalog?.sessions ?? [],
                            homeDirectory: endpoint.hostHomeDirectory,
                            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                            roomID: selectedStartRoomID,
                            allowedAgentIDs: allowedAgentIDs,
                            explicitSelectedAgentIDsByRoleID: explicitSelectedAgentIDsByRoleID,
                            preferredRoomID: selectedRoomID,
                            savedDefinition: savedDefinition,
                            historyAnchorAgentID: { effectiveHistoryAnchorAgentID(for: $0) },
                            recentRuns: recentWorkflowRuns,
                            hostNamesByHostID: roomCatalog?.hostNamesByHostID ?? [:],
                            compact: true,
                            unassignedRoleIDs: unassignedRoleIDs,
                            sameDirectorySuggestions: sameDirectorySuggestions,
                            applySameDirectorySuggestion: { roleID, instance in
                                explicitSelectedAgentIDsByRoleID[roleID] = instance.agentID
                                updateRoleAssignment(for: roleID) { $0.bind(instance.target, to: roleID) }
                            },
                            usePopoverPicker: usePopoverPicker,
                            refreshingPicker: refreshingAgents,
                            pickerError: agentError,
                            refreshPicker: { roleID in
                                await refreshForPicker(roleID: roleID)
                            },
                            selectAgentInline: { roleID, instance in
                                explicitSelectedAgentIDsByRoleID[roleID] = instance.agentID
                                updateRoleAssignment(for: roleID) { $0.bind(instance.target, to: roleID) }
                            },
                            chooseAgent: { choosingRoleAgent = $0 },
                            configureAutoCreate: { role in
                                guard !busy, !importing, pendingStart == nil else { return }
                                autoCreatingRole = role
                            },
                            newAgent: (createAgent == nil || selectedStartRoomID == nil) ? nil : { role in
                                beginNewAgentCreation(for: role.id)
                            },
                            onClearRole: { roleID in
                                clearRoleAssignment(for: roleID)
                            }
                        )
                        .disabled(busy || pendingStart != nil)
                        if createdAgent != nil {
                            Text("Waiting for the new Agent to appear before starting. Complete any setup in its terminal, or choose another Agent.")
                                .font(.caption).foregroundStyle(.orange)
                                .accessibilityIdentifier("workflow-start-awaiting-new-agent")
                            Button("Choose another Agent") {
                                clearPendingNewAgentCreation()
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
                    } header: {
                        HStack {
                            Text("Roles for this run")
                            Spacer()
                            if AgentWorkflowRoleMatcher.activeRoles(in: definition).count == 2 {
                                Button {
                                    swapActiveRoles()
                                } label: {
                                    Label("Swap", symbol: .arrowUpArrowDown)
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .disabled(busy || importing || pendingStart != nil)
                                .accessibilityIdentifier("workflow-start-swap-roles")
                            }
                            if AgentWorkflowRoleMatcher.activeRoles(in: definition).contains(where: {
                                definition.agentTargets?[$0.id] != nil || definition.launchSpec(for: $0.id) != nil
                            }) {
                                Button("Clear roles") {
                                    clearAllActiveRoles()
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                                .disabled(busy || importing || pendingStart != nil)
                                .accessibilityIdentifier("workflow-start-clear-roles")
                            }
                            if rolesModifiedFromSaved {
                                Button("Reset") {
                                    resetRoleAssignments()
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                                .disabled(busy || importing || pendingStart != nil)
                                .accessibilityIdentifier("workflow-start-reset-roles")
                            }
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
                        totalImageCount: Set(definition.nodes.flatMap { $0.input.attachmentIDs }).union(input.attachmentIDs).count,
                        isVisible: presentationStyle.isEmbedded ? isWorkflowWorkspaceVisible : true,
                        focusRequestToken: activeFocusRequestID,
                        onFocusConsumed: { id in navigation.consumeTaskFocus(id: id) },
                        shouldDiscardLateCancelledImport: { lateImportGuard.abandonLateImports },
                        onDiscardLateCancelledImport: { id in
                            Task { await discard([id]) }
                        }
                    )
                    .disabled(busy || pendingStart != nil || isDiscardingDraft)
                    if !input.text.isEmpty || !input.attachmentIDs.isEmpty {
                        Button("Clear task") {
                            input = .init()
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy || importing || pendingStart != nil || isDiscardingDraft)
                        .accessibilityIdentifier("workflow-start-clear-task")
                    }
                } header: { Text("Initial task") } footer: { Text("Used for this run. The saved configuration stays available for the next task.") }
                Section {
                    if !presentationStyle.isEmbedded {
                        if let loop = definition.loop {
                            let unit = loop.maximumRounds == 1 ? "round" : "rounds"
                            Text("\(definition.name) · \(definition.nodes.count) steps · Up to \(loop.maximumRounds) \(unit)")
                                .accessibilityIdentifier("workflow-start-sheet-summary")
                        } else {
                            Text("\(definition.name) · \(definition.nodes.count) steps")
                                .accessibilityIdentifier("workflow-start-sheet-summary")
                        }
                        LabeledContent("Host", value: endpoint.name)
                    }
                    if let targetDir = definition.normalizedWorkingDirectoryInput {
                        LabeledContent("Target folder", value: targetDir)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("workflow-start-target-directory")
                    }
                    DisclosureGroup("Workflow map and actions") {
                        AgentWorkflowDiagram(definition: definition)
                        if let loop = definition.loop {
                            let unit = loop.maximumRounds == 1 ? "round" : "rounds"
                            LabeledContent("Loop", value: "Up to \(loop.maximumRounds) \(unit)")
                                .accessibilityIdentifier("workflow-start-loop-summary")
                        }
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
                                : "\(spec.summaryText) · folder resolved on Host"
                            LabeledContent(role.name, value: "Auto-create · \(value)").textSelection(.enabled)
                        }
                    }
                    DisclosureGroup("Run options") {
                        DatePicker(
                            "Authorization expires",
                            selection: Binding(
                                get: { expiresAt },
                                set: { newValue in
                                    if newValue != expiresAt {
                                        expiresAt = newValue
                                        expiresAtModified = true
                                    }
                                }
                            ),
                            in: Date()...,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .disabled(busy || pendingStart != nil)
                    }
                }
                if !definition.isReadOnlyBuiltIn, case let .embedded(_, _, onDeleted) = presentationStyle, onDeleted != nil {
                    Section {
                        Button("Delete configuration", role: .destructive) {
                            confirmingDeleteDefinition = true
                        }
                        .disabled(busy || deletingDefinition || !endpoint.isConnected || pendingStart != nil)
                        .accessibilityIdentifier("workflow-delete-configuration")
                    }
                }
                if pendingStart != nil {
                    Section {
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
    }

    private func roomQuickFillBar(definition: AgentWorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("Folder", symbol: .folder)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Menu {
                    Button {
                        selectedRoomID = nil
                        roomFillNotice = nil
                        roomFillUnavailableEngineNotice = nil
                    } label: {
                        if selectedRoomID == nil {
                            Label("All Folders (custom)", symbol: .checkmark)
                        } else {
                            Text("All Folders (custom)")
                        }
                    }
                    if !quickFillRoomGroups.isEmpty {
                        Divider()
                        let showHosts = showsHostNamesInRoomMenu
                        ForEach(quickFillRoomGroups) { group in
                            Button {
                                applyRoomQuickFill(group)
                            } label: {
                                let title = Self.roomSelectionTitle(
                                    for: group,
                                    includeHostName: showHosts,
                                    coordinatorHostID: hostID,
                                    coordinatorHostName: endpoint.name,
                                    roomCatalog: roomCatalog
                                )
                                let roomHome = Self.homeDirectory(
                                    for: group,
                                    coordinatorHostID: hostID,
                                    coordinatorHomeDirectory: endpoint.hostHomeDirectory,
                                    roomCatalog: roomCatalog
                                )
                                let label = Self.roomMenuLabel(
                                    for: group,
                                    title: title,
                                    homeDirectory: roomHome,
                                    occupancyIsKnown: occupancy.isKnown
                                )
                                if selectedRoomID == group.id {
                                    Label(label, symbol: .checkmark)
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedRoomGroup.map { roomSelectionTitle(for: $0) } ?? "All Folders")
                            .font(.caption.weight(.medium))
                        Symbols.chevronDown.image
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(busy || importing || pendingStart != nil || !occupancy.isKnown || quickFillRoomGroups.isEmpty)
                .accessibilityIdentifier("workflow-start-room-picker")

                Spacer(minLength: 4)
                if !occupancy.isKnown {
                    Text(refreshingOccupancy ? "Checking availability…" : "Availability unverified")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("workflow-start-occupancy-unknown")
                }
            }

            if blockedByPrebindConflict, pendingStart == nil {
                HStack(spacing: 8) {
                    Text("This Agent is bound to an unused role in the saved configuration. Edit the workflow to reassign it.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("workflow-start-prebind-conflict-notice")
                    Spacer(minLength: 4)
                    Button("Use saved roles") {
                        resetRoleAssignments()
                        blockedByPrebindConflict = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy || importing || isDiscardingDraft)
                    .accessibilityIdentifier("workflow-start-use-saved-roles")
                }
            }

            if let roomFillNotice {
                HStack(spacing: 8) {
                    Text(roomFillNotice)
                        .font(.caption)
                        .foregroundStyle(unfilledRoleIDs.isEmpty ? Color.secondary : Color.orange)
                        .accessibilityIdentifier("workflow-start-room-fill-notice")
                    Spacer(minLength: 4)
                    if !unfilledRoleIDs.isEmpty, let room = selectedRoomGroup {
                        let roomHostID = targetHostID(for: room)
                        let catalogPending = roomHostID != hostID ? (roomCatalog == nil) : (launchCatalog == nil)
                        let canAutoCreateAny = catalogPending || canAutoCreateRemaining(in: room, definition: definition)
                        if canAutoCreateAny {
                            Button("Auto-create remaining") {
                                Task { await autoCreateRemainingRoles(in: room) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(busy || importing || autoCreatingRemaining || pendingStart != nil)
                            .accessibilityIdentifier("workflow-start-autocreate-remaining")
                        }
                    }
                }
            }
            if let roomFillUnavailableEngineNotice {
                Text(roomFillUnavailableEngineNotice)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("workflow-start-autocreate-unavailable")
            }
        }
    }

    static func targetHostID(
        for room: AgentWorkflowRoomGroup,
        coordinatorHostID: UUID,
        roomCatalog: AgentWorkflowRoomCatalog?
    ) -> UUID {
        if let instanceHostID = room.instances.first?.hostID {
            return instanceHostID
        }
        if let ref = room.sessionReference, let roomCatalog {
            for (remoteHostID, remoteCatalog) in roomCatalog.launchCatalogsByHostID
                where remoteCatalog.sessions.contains(where: { AgentWorkflowSessionReference($0.identity) == ref }) {
                return remoteHostID
            }
        }
        return coordinatorHostID
    }

    static func enginesForAutoCreate(
        roomHostID: UUID,
        coordinatorHostID: UUID,
        localLaunchCatalog: AgentWorkflowLaunchCatalog?,
        roomCatalog: AgentWorkflowRoomCatalog?
    ) -> [AgentWorkflowLaunchCatalog.Engine]? {
        if roomHostID != coordinatorHostID {
            guard
                let status = roomCatalog?.hostStatus(for: roomHostID),
                status.isConnected,
                status.isAuthorized else {
                return nil
            }
            return status.launchCatalog?.engines
        }
        return localLaunchCatalog?.engines
    }

    static func showsHostNamesInRoomMenu(
        rooms: [AgentWorkflowRoomGroup],
        coordinatorHostID: UUID,
        roomCatalog: AgentWorkflowRoomCatalog?
    ) -> Bool {
        if let roomCatalog, roomCatalog.hosts.count > 1 {
            return true
        }
        return rooms.contains {
            targetHostID(for: $0, coordinatorHostID: coordinatorHostID, roomCatalog: roomCatalog) != coordinatorHostID
        }
    }

    static func homeDirectory(
        for room: AgentWorkflowRoomGroup,
        coordinatorHostID: UUID,
        coordinatorHomeDirectory: String?,
        roomCatalog: AgentWorkflowRoomCatalog?
    ) -> String? {
        let roomHostID = targetHostID(
            for: room,
            coordinatorHostID: coordinatorHostID,
            roomCatalog: roomCatalog
        )
        if let hostHome = roomCatalog?.homeDirectoriesByHostID[roomHostID], !hostHome.isEmpty {
            return hostHome
        }
        return roomHostID == coordinatorHostID ? coordinatorHomeDirectory : nil
    }

    static func roomSelectionTitle(
        for room: AgentWorkflowRoomGroup,
        includeHostName: Bool,
        coordinatorHostID: UUID,
        coordinatorHostName: String,
        roomCatalog: AgentWorkflowRoomCatalog?
    ) -> String {
        guard includeHostName else { return room.name }
        let roomHostID = targetHostID(
            for: room,
            coordinatorHostID: coordinatorHostID,
            roomCatalog: roomCatalog
        )
        let resolvedHostName: String?
        if
            let name = roomCatalog?.hostNamesByHostID[roomHostID]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty {
            resolvedHostName = name
        } else if roomHostID == coordinatorHostID {
            let trimmed = coordinatorHostName.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedHostName = trimmed.isEmpty ? nil : trimmed
        } else {
            resolvedHostName = nil
        }
        return resolvedHostName.map { "\($0) · \(room.name)" } ?? room.name
    }

    static func roomMenuLabel(
        for room: AgentWorkflowRoomGroup,
        title: String,
        homeDirectory: String?,
        occupancyIsKnown: Bool
    ) -> String {
        let dirText = AgentWorkflowRoomGroup.shortenedDisplayPath(room.directory, homeDirectory: homeDirectory)
        let suffix = occupancyIsKnown ? " (\(room.readyFreeCount) ready)" : ""
        return dirText.map { "\(title) · \($0)\(suffix)" } ?? "\(title)\(suffix)"
    }

    private var showsHostNamesInRoomMenu: Bool {
        Self.showsHostNamesInRoomMenu(
            rooms: roomGroups,
            coordinatorHostID: hostID,
            roomCatalog: roomCatalog
        )
    }

    private func roomSelectionTitle(for room: AgentWorkflowRoomGroup) -> String {
        Self.roomSelectionTitle(
            for: room,
            includeHostName: showsHostNamesInRoomMenu,
            coordinatorHostID: hostID,
            coordinatorHostName: endpoint.name,
            roomCatalog: roomCatalog
        )
    }

    private func roomHomeDirectory(for room: AgentWorkflowRoomGroup) -> String? {
        Self.homeDirectory(
            for: room,
            coordinatorHostID: hostID,
            coordinatorHomeDirectory: endpoint.hostHomeDirectory,
            roomCatalog: roomCatalog
        )
    }

    private func targetHostID(for room: AgentWorkflowRoomGroup) -> UUID {
        Self.targetHostID(for: room, coordinatorHostID: hostID, roomCatalog: roomCatalog)
    }

    private func enginesForAutoCreate(for room: AgentWorkflowRoomGroup) -> [AgentWorkflowLaunchCatalog.Engine]? {
        Self.enginesForAutoCreate(
            roomHostID: targetHostID(for: room),
            coordinatorHostID: hostID,
            localLaunchCatalog: launchCatalog,
            roomCatalog: roomCatalog
        )
    }

    private func canAutoCreateRemaining(in room: AgentWorkflowRoomGroup, definition: AgentWorkflowDefinition) -> Bool {
        let roomHostID = targetHostID(for: room)
        guard let engines = enginesForAutoCreate(for: room), !engines.isEmpty else { return false }
        let baseline = savedDefinition ?? definition
        return unfilledRoleIDs.contains { roleID in
            AgentWorkflowRoleMatcher.autoCreateSpec(
                for: roleID,
                originalDefinition: baseline,
                instances: scopedInstances,
                room: room,
                engines: engines,
                targetHostID: roomHostID == hostID ? nil : roomHostID,
                coordinatorHostID: hostID,
                preferredWorkingDirectory: room.directory
            ) != nil
        }
    }

    private func applyRoomQuickFill(_ room: AgentWorkflowRoomGroup) {
        guard var updated = definition, pendingStart == nil else { return }
        if let lockedDir = lockedDirectoriesByHostID[targetHostID(for: room)], room.normalizedDirectory != lockedDir {
            roomFillNotice = "Clear roles first to switch to a different working directory."
            return
        }
        switch AgentWorkflowRoleMatcher.plan(
            for: updated,
            originalDefinition: savedDefinition,
            room: room,
            instances: scopedInstances,
            occupancy: occupancy,
            homeDirectory: roomHomeDirectory(for: room),
            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
            recentRuns: recentWorkflowRuns,
            allowedAgentIDs: allowedAgentIDs,
            explicitSelectedAgentIDsByRoleID: explicitSelectedAgentIDsByRoleID
        ) {
        case .occupancyUnknown:
            roomFillNotice = "Agent availability is still being verified. Choose Agents manually or retry."
            return
        case let .planned(plan):
            let previous = updated
            roleEditGeneration &+= 1
            clearPendingNewAgentCreation()
            AgentWorkflowRoleMatcher.apply(plan, to: &updated, instances: scopedInstances)
            explicitSelectedAgentIDsByRoleID = explicitSelectedAgentIDsByRoleID.filter { roleID, agentID in
                updated.agentTargets?[roleID]?.agentID == agentID
            }
            if blockedByPrebindConflict, entryRoleBindingChanged(from: previous, to: updated) {
                blockedByPrebindConflict = false
            }
            definition = updated
            selectedRoomID = room.id
            unfilledRoleIDs = Set(plan.unfilledRoleIDs)
            reconcileModifiedRoleIDs()
            roomFillUnavailableEngineNotice = nil
            startRejection = nil
            rejectedDirectoryFallback = nil
            let roomDisplayName = roomSelectionTitle(for: room)
            if plan.isComplete {
                roomFillNotice = "Matched \(plan.appliedBindingsCount)/\(plan.totalActiveRoleCount) roles in \(roomDisplayName)."
            } else {
                roomFillNotice = "Matched \(plan.appliedBindingsCount)/\(plan.totalActiveRoleCount) roles in \(roomDisplayName). \(plan.unfilledRoleIDs.count) role(s) still need an Agent."
                let roomHostID = targetHostID(for: room)
                let catalogKnown = roomHostID != hostID ? (roomCatalog != nil) : (launchCatalog != nil)
                if catalogKnown, !canAutoCreateRemaining(in: room, definition: updated) {
                    roomFillUnavailableEngineNotice = "No available engine for automatic creation — choose an Agent manually or Reset."
                }
            }
        }
    }

    private func autoCreateRemainingRoles(in room: AgentWorkflowRoomGroup) async {
        guard pendingStart == nil else { return }
        let ticket = AgentWorkflowRoleMatcher.AutoCreateTicket(roomID: room.id, generation: roleEditGeneration)
        autoCreatingRemaining = true
        defer { autoCreatingRemaining = false }
        let initialRoomHostID = targetHostID(for: room)
        if initialRoomHostID != hostID {
            if roomCatalog == nil, let roomID = selectedStartRoomID {
                if
                    let response = try? await endpoint.request(.roomCatalog(roomID: roomID), hostID: hostID),
                    let fetched = response.roomCatalog {
                    roomCatalog = fetched
                }
            }
        } else if launchCatalog == nil {
            _ = await refreshOptionalLaunchCatalog()
        }
        guard
            !Task.isCancelled,
            roleEditGeneration == ticket.generation,
            selectedRoomID == ticket.roomID,
            pendingStart == nil else { return }
        guard var updated = definition else {
            roomFillUnavailableEngineNotice = "No available engine for automatic creation — choose an Agent manually or Reset."
            return
        }
        let baseline = savedDefinition ?? updated
        let latestRoom: AgentWorkflowRoomGroup
        if let exact = roomGroups.first(where: { $0.id == ticket.roomID }) {
            latestRoom = exact
        } else if let sessionID = room.sessionReference?.sessionID {
            let matches = roomGroups.filter { $0.sessionReference?.sessionID == sessionID }
            latestRoom = matches.count == 1 ? matches[0] : room
        } else {
            latestRoom = room
        }
        if selectedRoomID == ticket.roomID, latestRoom.id != ticket.roomID {
            selectedRoomID = latestRoom.id
        }
        let latestRoomHostID = targetHostID(for: latestRoom)
        guard let engines = enginesForAutoCreate(for: latestRoom), !engines.isEmpty else {
            roomFillUnavailableEngineNotice = "No available engine for automatic creation — choose an Agent manually or Reset."
            return
        }
        let resolvedTicket = AgentWorkflowRoleMatcher.AutoCreateTicket(
            roomID: latestRoom.id,
            generation: ticket.generation
        )
        let previous = updated
        let outcome = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: resolvedTicket,
            currentRoomID: selectedRoomID,
            currentGeneration: roleEditGeneration,
            unfilledRoleIDs: unfilledRoleIDs,
            room: latestRoom,
            originalDefinition: baseline,
            instances: scopedInstances,
            engines: engines,
            targetHostID: latestRoomHostID == hostID ? nil : latestRoomHostID,
            coordinatorHostID: hostID,
            preferredWorkingDirectory: latestRoom.directory,
            to: &updated
        )
        guard outcome.applied else { return }
        createdAgent = nil
        creatingRoleID = nil
        roleEditGeneration &+= 1
        if blockedByPrebindConflict, entryRoleBindingChanged(from: previous, to: updated) {
            blockedByPrebindConflict = false
        }
        definition = updated
        unfilledRoleIDs = outcome.stillUnfilled
        reconcileModifiedRoleIDs()
        startRejection = nil
        rejectedDirectoryFallback = nil
        if outcome.stillUnfilled.isEmpty {
            roomFillNotice = "Configured \(latestRoom.name) (\(outcome.filledCount) auto-created)."
            roomFillUnavailableEngineNotice = nil
        } else {
            roomFillUnavailableEngineNotice = "Could not auto-create \(outcome.stillUnfilled.count) role(s) because their engine is unavailable. Choose an Agent manually."
        }
    }

    private func clearRoleAssignment(for roleID: UUID) {
        guard var updated = definition, pendingStart == nil else { return }
        roleEditGeneration &+= 1
        if creatingRoleID == roleID {
            clearPendingNewAgentCreation()
        }
        explicitSelectedAgentIDsByRoleID.removeValue(forKey: roleID)
        AgentWorkflowRoleMatcher.clearAssignment(for: roleID, in: &updated)
        definition = updated
        if updated.agentInstanceIDs.contains(roleID) {
            unfilledRoleIDs.insert(roleID)
        }
        let anyRemainingAssigned = AgentWorkflowRoleMatcher.activeRoles(in: updated).contains {
            updated.agentTargets?[$0.id] != nil || updated.launchSpec(for: $0.id) != nil
        }
        if !anyRemainingAssigned {
            selectedRoomID = nil
            roomFillNotice = nil
            roomFillUnavailableEngineNotice = nil
        }
        reconcileModifiedRoleIDs()
        startRejection = nil
        rejectedDirectoryFallback = nil
    }

    private func clearAllActiveRoles() {
        guard var updated = definition, pendingStart == nil else { return }
        roleEditGeneration &+= 1
        createdAgent = nil
        creatingRoleID = nil
        explicitSelectedAgentIDsByRoleID.removeAll()
        _ = AgentWorkflowRoleMatcher.clearAllActiveRoles(in: &updated)
        definition = updated
        selectedRoomID = nil
        roomFillNotice = nil
        roomFillUnavailableEngineNotice = nil
        unfilledRoleIDs = Set(AgentWorkflowRoleMatcher.activeRoles(in: updated).map(\.id))
        reconcileModifiedRoleIDs()
        startRejection = nil
        rejectedDirectoryFallback = nil
    }

    private func swapActiveRoles() {
        guard let previous = definition, var updated = definition, pendingStart == nil else { return }
        guard AgentWorkflowRoleMatcher.swapTwoActiveRoles(in: &updated) else { return }
        roleEditGeneration &+= 1
        clearPendingNewAgentCreation()
        explicitSelectedAgentIDsByRoleID.removeAll()
        if blockedByPrebindConflict, entryRoleBindingChanged(from: previous, to: updated) {
            blockedByPrebindConflict = false
        }
        definition = updated
        // Recompute unfilled roles and actual delta against savedDefinition cleanly after swap.
        unfilledRoleIDs = Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: updated, instances: scopedInstances))
        reconcileModifiedRoleIDs()
        startRejection = nil
        rejectedDirectoryFallback = nil
    }

    private func resetRoleAssignments() {
        guard var updated = definition, let savedDefinition, pendingStart == nil else { return }
        roleEditGeneration &+= 1
        clearPendingNewAgentCreation()
        explicitSelectedAgentIDsByRoleID.removeAll()
        AgentWorkflowRoleMatcher.resetRoles(in: &updated, to: savedDefinition)
        if let allowed = allowedAgentIDs, var targets = updated.agentTargets {
            targets = targets.filter { allowed.contains($0.value.agentID) }
            updated.agentTargets = targets.isEmpty ? nil : targets
        }
        definition = updated
        selectedRoomID = nil
        roomFillNotice = nil
        roomFillUnavailableEngineNotice = nil
        unfilledRoleIDs = (updated.usesRoles == true || hasLoadedInstances)
            ? Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: updated, instances: scopedInstances))
            : []
        reconcileModifiedRoleIDs()
        startRejection = nil
        rejectedDirectoryFallback = nil
    }

    private func reconcileModifiedRoleIDs() {
        guard let definition, let savedDefinition else { return }
        modifiedRoleIDs = Set(definition.agents.map(\.id)).filter { roleID in
            definition.agentTargets?[roleID] != savedDefinition.agentTargets?[roleID]
                || definition.launchSpec(for: roleID) != savedDefinition.launchSpec(for: roleID)
                || unfilledRoleIDs.contains(roleID)
        }
    }

    private func syncInternalSheetRegistration() {
        guard !presentationStyle.isEmbedded, !isDismissingSheet else { return }
        navigation.registerInternalSheet(
            sheetRegistrationID,
            route: endpoint.id,
            blocksAutoDismiss: hasUncommittedDraftChanges || pendingStart != nil || importing || busy || isDiscardingSheet
        )
        syncSheetStartDraft()
    }

    private func syncSheetStartDraft() {
        guard !presentationStyle.isEmbedded else { return }
        guard !isDismissingSheet, !isDiscardingDraft else {
            navigation.unregisterSheetStartDraft(sheetRegistrationID)
            return
        }
        let activePending = unresolvedPendingStart
        let hasUncommitted = hasUncommittedDraftChanges || importing || busy
        let hasUnconfirmed = activePending != nil
        guard hasUncommitted || hasUnconfirmed else {
            navigation.unregisterSheetStartDraft(sheetRegistrationID)
            return
        }
        let activePendingRequestID: UUID? = if case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = activePending {
            requestID
        } else {
            nil
        }
        let active = AgentWorkflowNavigation.ActiveStartDraft(
            route: endpoint.id,
            hostID: hostID,
            definitionID: definitionID,
            hasUncommittedChanges: hasUncommitted,
            hasUnconfirmedStart: hasUnconfirmed,
            ownerID: sheetRegistrationID,
            pendingStartRequestID: activePendingRequestID
        )
        let stored: AgentWorkflowNavigation.StoredStartDraft? = definition.map {
            makeStoredStartDraft(definition: $0, pendingStart: activePending)
        }
        navigation.registerSheetStartDraft(sheetRegistrationID, draft: active, stored: stored)
    }

    private var unresolvedPendingStart: ManageAgentWorkflows.Operation? {
        guard let pendingStart else { return nil }
        if
            case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = pendingStart,
            navigation.isStartRequestResolved(requestID) {
            return nil
        }
        return pendingStart
    }

    private func makeStoredStartDraft(
        definition: AgentWorkflowDefinition,
        pendingStart: ManageAgentWorkflows.Operation?
    ) -> AgentWorkflowNavigation.StoredStartDraft {
        .init(
            input: input,
            taskInputModified: taskInputModified || input != savedInitialInput,
            attachments: attachments,
            importedIDs: importedIDs,
            roleTargets: definition.agentTargets,
            roleLaunchSpecs: definition.agentLaunchSpecs,
            modifiedRoleIDs: modifiedRoleIDs,
            unfilledRoleIDs: unfilledRoleIDs,
            selectedRoomID: selectedRoomID,
            roomFillNotice: roomFillNotice,
            roomFillUnavailableEngineNotice: roomFillUnavailableEngineNotice,
            expiresAt: expiresAt,
            expiresAtModified: expiresAtModified,
            presetOptions: currentPresetOptions,
            presetMaxRoundsText: hasPresetMaxRoundsDraftChanges ? presetMaxRoundsText : nil,
            startRoomID: selectedStartRoomID,
            pendingStart: pendingStart
        )
    }

    private func persistUnconfirmedSheetStartIfNeeded() {
        guard !presentationStyle.isEmbedded, let definition, let activePending = unresolvedPendingStart else { return }
        navigation.storeStartDraft(
            makeStoredStartDraft(definition: definition, pendingStart: activePending),
            for: draftKey
        )
    }

    private func beginConfirmQueuedNotification() {
        guard !busy, !isDiscardingDraft else { return }
        if presentationStyle.isEmbedded {
            guard let claimed = navigation.claimQueuedExternalNavigationForConfirmation() else { return }
            if unresolvedPendingStart == nil {
                lateImportGuard.abandonLateImports = true
                activeImport = nil
                importing = false
            }
            Task { await navigation.completeConfirmedNavigation(claimed) }
            return
        }
        isDiscardingSheet = true
        syncInternalSheetRegistration()
        Task { await handleConfirmQueuedNotification() }
    }

    private func handleConfirmQueuedNotification() async {
        defer { isDiscardingSheet = false }
        let activePending = unresolvedPendingStart
        if activePending == nil {
            lateImportGuard.abandonLateImports = true
            activeImport = nil
            importing = false
        }
        if activePending != nil {
            persistUnconfirmedSheetStartIfNeeded()
        } else if !importedIDs.isEmpty {
            let ids = importedIDs
            let protectedSavedIDs = Set(savedInitialInput.attachmentIDs)
            importedIDs.removeAll()
            input.attachmentIDs.removeAll { ids.contains($0) && !protectedSavedIDs.contains($0) }
            await discard(ids)
        }
        isDismissingSheet = true
        navigation.unregisterInternalSheet(sheetRegistrationID)
        dismiss()
        await navigation.confirmQueuedExternalNavigation()
    }

    private func resetEmbeddedDraftAfterConfirmedDiscard() {
        isRestoringState = true
        defer { isRestoringState = false }
        lateImportGuard.abandonLateImports = true
        activeImport = nil
        importing = false
        roleEditGeneration &+= 1
        applyPresetOptions(nil)
        selectedStartRoomID = initialPreparedStartRoomID
        explicitSelectedAgentIDsByRoleID.removeAll()
        preboundUngroupedRoomNotice = false
        if let savedDefinition {
            definition = savedDefinition
            unfilledRoleIDs = (savedDefinition.usesRoles == true || hasLoadedInstances)
                ? Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: savedDefinition, instances: scopedInstances))
                : []
        } else {
            unfilledRoleIDs.removeAll()
        }
        input = savedInitialInput
        taskInputModified = false
        modifiedRoleIDs.removeAll()
        importedIDs.removeAll()
        selectedRoomID = nil
        roomFillNotice = nil
        roomFillUnavailableEngineNotice = nil
        initialPreparedDefinition = nil
        initialPreparedUnfilledRoleIDs.removeAll()
        blockedByPrebindConflict = false
        expiresAt = Date().addingTimeInterval(86_400)
        expiresAtModified = false
        startRejection = nil
        rejectedDirectoryFallback = nil
        pendingConflictTakeover = nil
        loadRetry &+= 1
    }

    private var isCurrentQuickStartActive: Bool {
        navigation.path.last == .configuration(route: endpoint.id, hostID: hostID, id: definitionID)
            && navigation.configurationPresentation == .quickStart
    }

    private func clearResolvedExternalPendingStart(syncNavigation: Bool = true) {
        let resolvedRequestID: UUID? = if case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = pendingStart {
            requestID
        } else {
            nil
        }
        let wasConfirmed = resolvedRequestID.map { navigation.isStartRequestConfirmed($0) } == true
        let ownedDraftAttachments = importedIDs.subtracting(Set(savedInitialInput.attachmentIDs))
        pendingStart = nil
        importedIDs.removeAll()
        if !ownedDraftAttachments.isEmpty {
            input.attachmentIDs.removeAll { ownedDraftAttachments.contains($0) }
            for id in ownedDraftAttachments {
                attachments.removeValue(forKey: id)
            }
        }
        if isReadOnlyBuiltIn, wasConfirmed {
            applyPresetOptions(nil)
            rebuildBuiltInDefinition()
        }
        if let resolvedRequestID, navigation.localStartDraft(for: draftKey)?.pendingStartRequestID == resolvedRequestID {
            navigation.storeStartDraft(nil, for: draftKey)
        }
        if syncNavigation {
            if !presentationStyle.isEmbedded || !navigation.hasInternalSheet {
                syncActiveStartDraft()
            }
            syncInternalSheetRegistration()
        }
    }

    private func stripExternallyDiscardedAttachments() {
        let discarded = navigation.unconfirmedStartStore.discardedAttachmentIDs
            .subtracting(Set(savedInitialInput.attachmentIDs))
        guard !discarded.isEmpty else { return }
        let affected = !importedIDs.isDisjoint(with: discarded)
            || input.attachmentIDs.contains { discarded.contains($0) }
        guard affected else { return }
        importedIDs.subtract(discarded)
        input.attachmentIDs.removeAll { discarded.contains($0) }
        for id in discarded {
            attachments.removeValue(forKey: id)
        }
        if !presentationStyle.isEmbedded || !navigation.hasInternalSheet {
            syncActiveStartDraft()
        }
        syncInternalSheetRegistration()
    }

    private var shouldSuppressEmbeddedDraftRegistrationForActiveSheet: Bool {
        presentationStyle.isEmbedded
            && navigation.hasInternalSheet
            && navigation.activeStartDraft == nil
    }

    private func handleConflictingExternalUnconfirmedStart(_ existing: AgentWorkflowNavigation.StoredStartDraft) {
        if hasUncommittedDraftChanges || !importedIDs.isEmpty {
            pendingConflictTakeover = existing
            error = "An unconfirmed start for this workflow is already pending in another window. Keep editing or confirm replacing this draft to retry that request."
        } else {
            adoptExternalUnconfirmedStart(existing)
            error = "An unconfirmed start for this workflow is already pending. Review and retry it instead of starting a duplicate."
        }
    }

    private func adoptExternalUnconfirmedStart(_ existing: AgentWorkflowNavigation.StoredStartDraft) {
        let orphanedLocalImports = importedIDs
            .subtracting(existing.importedIDs)
            .subtracting(Set(savedInitialInput.attachmentIDs))
        isRestoringState = true
        defer { isRestoringState = false }
        applyPresetOptions(existing.presetOptions, maxRoundsText: existing.presetMaxRoundsText)
        let previousRoomID = selectedStartRoomID
        selectedStartRoomID = existing.startRoomID
        if var base = savedDefinition ?? definition {
            if base.isReadOnlyBuiltIn, let rebuilt = Self.expandedBuiltInDefinition(from: base, options: existing.presetOptions) {
                base = rebuilt
            }
            let roleIDs = Set(base.agents.map(\.id))
            let draftModifiedRoles = existing.modifiedRoleIDs.union(roleIDs)
            let mergedRoles = AgentWorkflowRoleMatcher.mergeDraftRoles(
                draftTargets: draftModifiedRoles.isEmpty ? nil : existing.roleTargets,
                draftLaunchSpecs: draftModifiedRoles.isEmpty ? nil : existing.roleLaunchSpecs,
                modifiedRoleIDs: draftModifiedRoles,
                unfilledRoleIDs: existing.unfilledRoleIDs,
                into: base
            )
            definition = mergedRoles.definition
            unfilledRoleIDs = base.usesRoles == true
                ? mergedRoles.unfilledRoleIDs.union(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: mergedRoles.definition, instances: scopedInstances))
                : mergedRoles.unfilledRoleIDs
            modifiedRoleIDs = existing.modifiedRoleIDs
                .intersection(roleIDs)
                .filter { roleID in
                    mergedRoles.definition.agentTargets?[roleID] != base.agentTargets?[roleID]
                        || mergedRoles.definition.launchSpec(for: roleID) != base.launchSpec(for: roleID)
                        || mergedRoles.unfilledRoleIDs.contains(roleID)
                }
        }
        if previousRoomID != existing.startRoomID {
            clearPendingNewAgentCreation()
            showingCreation = false
            roomCatalog = nil
            startRoomReloadGeneration &+= 1
        }
        input = existing.input
        taskInputModified = existing.taskInputModified || existing.input != savedInitialInput
        importedIDs = existing.importedIDs
        for (id, item) in existing.attachments {
            attachments[id] = item
        }
        selectedRoomID = existing.selectedRoomID
        roomFillNotice = existing.roomFillNotice
        roomFillUnavailableEngineNotice = existing.roomFillUnavailableEngineNotice
        expiresAt = existing.expiresAt
        expiresAtModified = existing.expiresAtModified
        pendingStart = existing.pendingStart
        startRejection = nil
        rejectedDirectoryFallback = nil
        if !orphanedLocalImports.isEmpty {
            Task { await discard(orphanedLocalImports) }
        }
        syncActiveStartDraft()
        syncInternalSheetRegistration()
    }

    private func persistEmbeddedDraftState() {
        guard presentationStyle.isEmbedded, let definition, !isDiscardingDraft else { return }
        guard !navigation.isProtectedRemovedHostDraft(for: draftKey) else { return }
        let activePending = unresolvedPendingStart
        if pendingStart != nil, activePending == nil {
            let wasConfirmed: Bool = if case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = pendingStart {
                navigation.isStartRequestConfirmed(requestID)
            } else {
                false
            }
            clearResolvedExternalPendingStart(syncNavigation: false)
            if wasConfirmed {
                return
            }
        }
        guard isCurrentQuickStartActive || activePending != nil else { return }
        if hasUncommittedDraftChanges || activePending != nil {
            navigation.storeStartDraft(
                makeStoredStartDraft(definition: definition, pendingStart: activePending),
                for: draftKey
            )
        } else {
            navigation.storeStartDraft(nil, for: draftKey)
        }
    }

    private func syncActiveStartDraft() {
        if !presentationStyle.isEmbedded {
            syncSheetStartDraft()
            return
        }
        guard !isDiscardingDraft else { return }
        guard !navigation.isProtectedRemovedHostDraft(for: draftKey) else { return }
        guard !shouldSuppressEmbeddedDraftRegistrationForActiveSheet else { return }
        guard isCurrentQuickStartActive else {
            if pendingStart != nil {
                persistEmbeddedDraftState()
            }
            return
        }
        persistEmbeddedDraftState()
        guard definition != nil || !importedIDs.isEmpty || pendingStart != nil || importing || busy else { return }
        let activePendingRequestID: UUID? = if case let .start(_, _, requestID, _, _, _, _, _, _, _, _, _, _) = unresolvedPendingStart {
            requestID
        } else {
            nil
        }
        navigation.activeStartDraft = .init(
            route: endpoint.id,
            hostID: hostID,
            definitionID: definitionID,
            hasUncommittedChanges: hasUncommittedDraftChanges || importing || busy,
            hasUnconfirmedStart: pendingStart != nil,
            pendingStartRequestID: activePendingRequestID
        )
        let key = draftKey
        let lateImportGuard = lateImportGuard
        let localImportedIDs = importedIDs
        let protectedSavedIDs = Set(savedInitialInput.attachmentIDs)
        navigation.pendingStartDraftCleanup = { [endpoint, hostID, navigation, lateImportGuard, localImportedIDs, protectedSavedIDs] in
            lateImportGuard.abandonLateImports = true
            let draftIDs = (navigation.localStartDraft(for: key)?.importedIDs ?? []).union(localImportedIDs)
            navigation.storeStartDraft(nil, for: key)
            // Never discard attachments owned by the saved definition or by another
            // window's shared unconfirmed start for this configuration.
            let sharedUnconfirmedIDs = navigation.unconfirmedStartStore.draft(for: key)?.importedIDs ?? []
            let ids = draftIDs
                .subtracting(sharedUnconfirmedIDs)
                .subtracting(protectedSavedIDs)
            guard !ids.isEmpty else { return }
            let values = Array(ids)
            for offset in stride(from: 0, to: values.count, by: AgentWorkflowWire.maximumAttachments) {
                let end = min(values.count, offset + AgentWorkflowWire.maximumAttachments)
                let batch = Array(values[offset..<end])
                do {
                    _ = try await endpoint.request(.discardAttachments(batch), hostID: hostID)
                    navigation.markAttachmentsDiscarded(Set(batch))
                } catch {
                    Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads").debug("Could not discard draft images: \(error.localizedDescription)")
                }
            }
        }
    }

    private func loadInitialState() async {
        lateImportGuard.abandonLateImports = false
        error = nil
        hasLoadedInstances = false
        hasLoadedSessionDirectories = false
        sessionDirectoriesError = nil
        rejectedDirectoryFallback = nil
        do {
            let response = try await endpoint.request(.definition(definitionID), hostID: hostID)
            guard let value = response.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
            let initialSharedUnconfirmed = navigation.unconfirmedStartStore.draft(for: draftKey)
            let initialRestoringUnconfirmedFromSheet = !presentationStyle.isEmbedded && initialSharedUnconfirmed?.hasUnconfirmedStart == true
            guard initialRestoringUnconfirmedFromSheet || expectedRevision == nil || expectedRevision == value.revision else {
                throw AgentWorkflowError("The configuration changed. Reopen it to review the latest revision before starting.")
            }
            let effectiveInput: AgentWorkflowInput
            var sourceRunRoomID: UUID?
            if let sourceRunID {
                sourceRunRoomID = initialActiveRuns?.first(where: { $0.id == sourceRunID })?.roomID
                if sourceRunRoomID == nil {
                    sourceRunRoomID = (try? await endpoint.request(.run(sourceRunID), hostID: hostID))?.run?.summary.roomID
                }
            }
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
            let preFetchDraft: AgentWorkflowNavigation.StoredStartDraft? = if presentationStyle.isEmbedded {
                navigation.localStartDraft(for: draftKey) ?? navigation.unconfirmedStartStore.draft(for: draftKey)
            } else if initialRestoringUnconfirmedFromSheet {
                navigation.unconfirmedStartStore.draft(for: draftKey)
            } else {
                nil
            }
            let cachedAttachments = preFetchDraft?.attachments ?? attachments
            let preFetchShouldRestoreInput = preFetchDraft.map { $0.taskInputModified || !$0.importedIDs.isEmpty || $0.hasUnconfirmedStart } ?? false
            let draftInputIDs = preFetchShouldRestoreInput ? (preFetchDraft?.input.attachmentIDs ?? []) : []
            let attachmentIDs = Set(value.nodes.flatMap(\.input.attachmentIDs))
                .union(effectiveInput.attachmentIDs)
                .union(Set(draftInputIDs).subtracting(cachedAttachments.keys))
            let metadata = try await endpoint.attachments(Array(attachmentIDs), hostID: hostID)
            try Task.checkCancellation()

            let resolvedInitialRoomID: UUID?
            let resolvedPreboundUngrouped: Bool
            if let preFetchDraft, let draftRoomID = preFetchDraft.startRoomID {
                resolvedInitialRoomID = draftRoomID
                resolvedPreboundUngrouped = false
            } else if let preboundAgent {
                if let owningRoom = roomStore?.room(containing: preboundAgent.agentID) {
                    resolvedInitialRoomID = owningRoom.id
                    resolvedPreboundUngrouped = false
                } else if roomStore != nil {
                    resolvedInitialRoomID = nil
                    resolvedPreboundUngrouped = true
                } else {
                    resolvedInitialRoomID = nil
                    resolvedPreboundUngrouped = false
                }
            } else if let sourceRunRoomID, roomStore == nil || roomStore?.room(id: sourceRunRoomID) != nil {
                resolvedInitialRoomID = sourceRunRoomID
                resolvedPreboundUngrouped = false
            } else if let roomStore {
                let boundAgentIDs = Set(
                    AgentWorkflowRoleMatcher.activeRoles(in: value).compactMap { value.agentTargets?[$0.id]?.agentID }
                )
                let matchingRoomIDs = Set(boundAgentIDs.compactMap { roomStore.room(containing: $0)?.id })
                if !boundAgentIDs.isEmpty, matchingRoomIDs.count == 1, boundAgentIDs.allSatisfy({ roomStore.room(containing: $0) != nil }) {
                    resolvedInitialRoomID = matchingRoomIDs.first
                } else if roomStore.rooms.count == 1 {
                    resolvedInitialRoomID = roomStore.rooms.first?.id
                } else {
                    resolvedInitialRoomID = nil
                }
                resolvedPreboundUngrouped = false
            } else {
                resolvedInitialRoomID = nil
                resolvedPreboundUngrouped = false
            }

            var preloadedInstances: [AgentWorkflowInstance]?
            var preloadedRoomCatalog: AgentWorkflowRoomCatalog?
            var preloadedInstancesError: String?
            var preloadedOccupancy: AgentWorkflowOccupancy?
            var preloadedRecentRuns: [AgentWorkflowRecentRun]?
            var didAttemptPreloadInstances = false
            let shouldPreloadInstancesForPrebind = preboundAgent != nil
                && !resolvedPreboundUngrouped
                && resolvedInitialRoomID != nil
                && !value.agents.isEmpty
                && !presentationStyle.isEmbedded
                && navigation.unconfirmedStartStore.draft(for: draftKey)?.hasUnconfirmedStart != true
            let shouldPreloadInstancesForLegacyDraft = !shouldPreloadInstancesForPrebind
                && value.usesRoles != true
                && !value.agents.isEmpty
                && !hasLoadedInstances
                && preFetchDraft != nil
            if shouldPreloadInstancesForPrebind {
                didAttemptPreloadInstances = true
                async let instancesResult: Result<([AgentWorkflowInstance], AgentWorkflowRoomCatalog?), Error> = {
                    do {
                        return .success(try await fetchCatalogInstances(forRoomID: resolvedInitialRoomID))
                    } catch {
                        return .failure(error)
                    }
                }()
                async let runsResult: Result<[AgentWorkflowRunSummary], Error> = {
                    do {
                        return try .success(await endpoint.runs(hostID: hostID))
                    } catch {
                        return .failure(error)
                    }
                }()
                let (loadedInstances, loadedRuns) = await (instancesResult, runsResult)
                try Task.checkCancellation()
                switch loadedInstances {
                case let .success(loaded):
                    preloadedInstances = loaded.0
                    preloadedRoomCatalog = loaded.1
                case let .failure(error):
                    if error is CancellationError {
                        throw CancellationError()
                    }
                    preloadedInstancesError = error.localizedDescription
                }
                switch loadedRuns {
                case let .success(runs):
                    let freshOccupancy = AgentWorkflowOccupancy(runs: runs)
                    preloadedOccupancy = freshOccupancy
                    let allBaseline = AgentWorkflowRecentRunLoader.allBaselineRuns(from: runs)
                    if let preloadedInstances, freshOccupancy.isKnown, let preboundAgent {
                        let candidateResolved = value.usesRoles != true
                            ? value.resolvingAgents(in: preloadedInstances)
                            : value
                        let activeRoles = AgentWorkflowRoleMatcher.activeRoles(in: candidateResolved)
                        let activeRoleIDs = Set(activeRoles.map(\.id))
                        let inactiveAgentIDs = Set(
                            candidateResolved.agents
                                .filter { !activeRoleIDs.contains($0.id) }
                                .compactMap { inactive -> AgentID? in
                                    candidateResolved.agentTargets?[inactive.id]?.agentID
                                        ?? candidateResolved.instance(for: inactive.id, in: preloadedInstances)?.agentID
                                }
                        )
                        if !inactiveAgentIDs.contains(preboundAgent.agentID) {
                            let entryID = AgentWorkflowRoleMatcher.entryRoleID(in: candidateResolved)
                            let peerRoleCount = activeRoles.filter {
                                $0.id != entryID && candidateResolved.launchSpec(for: $0.id) == nil
                            }.count
                            let hydratedAnchored = try await AgentWorkflowRecentRunLoader.load(
                                for: candidateResolved,
                                runs: runs,
                                instances: preloadedInstances,
                                occupancy: freshOccupancy,
                                anchorAgentIDs: [preboundAgent.agentID],
                                peerRoleCount: peerRoleCount,
                                sleep: { [clock] duration in try await clock.sleep(for: duration) },
                                fetchRunDefinition: { [endpoint, hostID] runID in
                                    try await endpoint.request(.runDefinition(runID), hostID: hostID).definition
                                }
                            )
                            let hydratedMap = Dictionary(
                                hydratedAnchored.map { ($0.runID, $0) },
                                uniquingKeysWith: { first, _ in first }
                            )
                            preloadedRecentRuns = allBaseline.map { hydratedMap[$0.runID] ?? $0 }
                        } else {
                            preloadedRecentRuns = allBaseline
                        }
                    } else {
                        preloadedRecentRuns = allBaseline
                    }
                case let .failure(error):
                    if error is CancellationError {
                        throw CancellationError()
                    }
                    preloadedOccupancy = .unknown
                    preloadedRecentRuns = []
                }
            } else if shouldPreloadInstancesForLegacyDraft {
                didAttemptPreloadInstances = true
                do {
                    let loaded = try await fetchCatalogInstances(forRoomID: resolvedInitialRoomID)
                    try Task.checkCancellation()
                    preloadedInstances = loaded.0
                    preloadedRoomCatalog = loaded.1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    preloadedInstancesError = error.localizedDescription
                }
            }

            // Re-evaluate live form state and shared unconfirmed starts AFTER all awaits
            // so delayed attachment metadata or catalog reads can never overwrite edits or starts made in-flight.
            if unresolvedPendingStart != nil {
                for item in metadata {
                    attachments[item.id] = item
                }
                return
            }
            let latestLocalDraft = navigation.localStartDraft(for: draftKey)
            let latestSharedUnconfirmed = navigation.unconfirmedStartStore.draft(for: draftKey)
            let restoringUnconfirmedFromSheet = !presentationStyle.isEmbedded && latestSharedUnconfirmed?.hasUnconfirmedStart == true
            guard restoringUnconfirmedFromSheet || expectedRevision == nil || expectedRevision == value.revision else {
                throw AgentWorkflowError("The configuration changed. Reopen it to review the latest revision before starting.")
            }
            let persisted: AgentWorkflowNavigation.StoredStartDraft?
            if presentationStyle.isEmbedded, let liveDefinition = definition {
                if hasUncommittedDraftChanges || !importedIDs.isEmpty || importing {
                    persisted = makeStoredStartDraft(definition: liveDefinition, pendingStart: nil)
                } else {
                    persisted = nil
                }
            } else if presentationStyle.isEmbedded {
                persisted = latestLocalDraft ?? latestSharedUnconfirmed
            } else if restoringUnconfirmedFromSheet {
                persisted = latestSharedUnconfirmed
            } else {
                persisted = nil
            }
            let shouldRestoreInput = persisted.map { $0.taskInputModified || !$0.importedIDs.isEmpty || $0.hasUnconfirmedStart } ?? false

            isRestoringState = true
            if let preloadedInstances {
                instances = preloadedInstances
                roomCatalog = preloadedRoomCatalog
                mergeRoomSessionDirectories(from: preloadedRoomCatalog)
                hasLoadedInstances = true
                agentError = nil
            } else if let preloadedInstancesError {
                agentError = preloadedInstancesError
            }
            if let preloadedOccupancy {
                occupancyGeneration += 1
                occupancy = preloadedOccupancy
                didPreloadOccupancyInInitialLoad = true
            } else {
                didPreloadOccupancyInInitialLoad = false
            }
            if let preloadedRecentRuns {
                recentWorkflowRuns = preloadedRecentRuns
            }
            let resolvedSaved = (value.usesRoles != true && hasLoadedInstances) ? value.resolvingAgents(in: instances) : value
            savedDefinition = resolvedSaved
            savedInitialInput = effectiveInput
            let loadedScenario = resolvedSaved.isReadOnlyBuiltIn ? resolvedSaved.builtInScenario : nil
            if let persisted {
                applyPresetOptions(persisted.presetOptions, maxRoundsText: persisted.presetMaxRoundsText, scenario: loadedScenario)
                let effectivePersistedRoomID = persisted.startRoomID ?? resolvedInitialRoomID
                selectedStartRoomID = effectivePersistedRoomID
                initialPreparedStartRoomID = effectivePersistedRoomID
                preboundUngroupedRoomNotice = false
                var baseSaved = resolvedSaved
                if baseSaved.isReadOnlyBuiltIn, let rebuilt = Self.expandedBuiltInDefinition(from: baseSaved, options: persisted.presetOptions) {
                    baseSaved = rebuilt
                }
                let draftModifiedRoles = persisted.hasUnconfirmedStart
                    ? persisted.modifiedRoleIDs.union(Set(baseSaved.agents.map(\.id)))
                    : persisted.modifiedRoleIDs
                let mergedRoles = AgentWorkflowRoleMatcher.mergeDraftRoles(
                    draftTargets: draftModifiedRoles.isEmpty ? nil : persisted.roleTargets,
                    draftLaunchSpecs: draftModifiedRoles.isEmpty ? nil : persisted.roleLaunchSpecs,
                    modifiedRoleIDs: draftModifiedRoles,
                    unfilledRoleIDs: persisted.unfilledRoleIDs,
                    into: baseSaved,
                    instances: hasLoadedInstances ? scopedInstances : []
                )
                definition = mergedRoles.definition
                initialPreparedDefinition = nil
                initialPreparedUnfilledRoleIDs = []
                blockedByPrebindConflict = false
                unfilledRoleIDs = baseSaved.usesRoles == true
                    ? mergedRoles.unfilledRoleIDs.union(
                        AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(
                            in: mergedRoles.definition,
                            instances: hasLoadedInstances ? scopedInstances : []
                        )
                    )
                    : mergedRoles.unfilledRoleIDs
                modifiedRoleIDs = persisted.modifiedRoleIDs
                    .intersection(Set(baseSaved.agents.map(\.id)))
                    .filter { roleID in
                        mergedRoles.definition.agentTargets?[roleID] != resolvedSaved.agentTargets?[roleID]
                            || mergedRoles.definition.launchSpec(for: roleID) != resolvedSaved.launchSpec(for: roleID)
                            || mergedRoles.unfilledRoleIDs.contains(roleID)
                    }
                input = shouldRestoreInput ? persisted.input : effectiveInput
                taskInputModified = shouldRestoreInput && (persisted.taskInputModified || persisted.input != effectiveInput)
                importedIDs = persisted.importedIDs
                selectedRoomID = persisted.selectedRoomID
                if !mergedRoles.conflictedRoleIDs.isEmpty {
                    roomFillNotice = "A configuration update assigned the same Agent to another role. Choose a different Agent or Reset before starting."
                } else {
                    roomFillNotice = persisted.roomFillNotice
                }
                roomFillUnavailableEngineNotice = persisted.roomFillUnavailableEngineNotice
                if persisted.expiresAtModified || persisted.hasUnconfirmedStart {
                    expiresAt = persisted.expiresAt
                    expiresAtModified = persisted.expiresAtModified
                } else {
                    expiresAtModified = false
                }
                pendingStart = persisted.pendingStart
                attachments = persisted.attachments
            } else if let preboundAgent, !resolvedSaved.agents.isEmpty {
                applyPresetOptions(nil, scenario: loadedScenario)
                selectedStartRoomID = resolvedInitialRoomID
                initialPreparedStartRoomID = resolvedInitialRoomID
                preboundUngroupedRoomNotice = resolvedPreboundUngrouped
                if resolvedPreboundUngrouped {
                    var cleared = resolvedSaved
                    _ = AgentWorkflowRoleMatcher.clearAllActiveRoles(in: &cleared)
                    let unfilled = Set(AgentWorkflowRoleMatcher.activeRoles(in: cleared).map(\.id))
                    roleEditGeneration &+= 1
                    definition = cleared
                    initialPreparedDefinition = cleared
                    unfilledRoleIDs = unfilled
                    initialPreparedUnfilledRoleIDs = unfilled
                    blockedByPrebindConflict = false
                    reconcileModifiedRoleIDs()
                    selectedRoomID = nil
                    roomFillNotice = nil
                } else {
                    let allowedForRoom = resolvedInitialRoomID.flatMap { id in
                        roomStore?.room(id: id).map { Set($0.members.map(\.agentID)) }
                    }
                    let prebound = AgentWorkflowRoleMatcher.prebindForAgent(
                        definition: resolvedSaved,
                        target: preboundAgent,
                        instances: scopedInstances,
                        occupancy: occupancy,
                        sessions: launchCatalog?.sessions ?? [],
                        homeDirectory: endpoint.hostHomeDirectory,
                        homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID,
                        recentRuns: recentWorkflowRuns,
                        allowedAgentIDs: allowedForRoom
                    )
                    roleEditGeneration &+= 1
                    definition = prebound.definition
                    initialPreparedDefinition = prebound.definition
                    unfilledRoleIDs = Set(prebound.unfilledRoleIDs)
                    initialPreparedUnfilledRoleIDs = Set(prebound.unfilledRoleIDs)
                    blockedByPrebindConflict = prebound.blockedByInactiveRoleConflict
                    reconcileModifiedRoleIDs()
                    selectedRoomID = prebound.blockedByInactiveRoleConflict ? nil : prebound.matchedRoom?.id
                    if prebound.blockedByInactiveRoleConflict {
                        roomFillNotice = nil
                    } else if !prebound.unfilledRoleIDs.isEmpty {
                        let count = prebound.unfilledRoleIDs.count
                        roomFillNotice = "\(count) role(s) still need an Agent. Choose an Agent, Auto-create remaining, or Reset."
                    } else if !prebound.matchedRecentPartnerRoleIDs.isEmpty, !prebound.matchedPeerRoleIDs.isEmpty, let room = prebound.matchedRoom {
                        roomFillNotice = "Using this Agent, recent workflow partner(s), and matched peer role(s) in \(room.name)."
                    } else if !prebound.matchedRecentPartnerRoleIDs.isEmpty {
                        roomFillNotice = "Using this Agent and recent partner(s) from a previous run of this workflow."
                    } else if !prebound.matchedPeerRoleIDs.isEmpty, let room = prebound.matchedRoom {
                        roomFillNotice = "Using this Agent and matched peer role(s) in \(room.name)."
                    } else {
                        roomFillNotice = nil
                    }
                }
                input = effectiveInput
                taskInputModified = false
                importedIDs = []
                roomFillUnavailableEngineNotice = nil
                expiresAtModified = false
                pendingStart = nil
                attachments = [:]
            } else {
                roleEditGeneration &+= 1
                applyPresetOptions(nil, scenario: loadedScenario)
                selectedStartRoomID = resolvedInitialRoomID
                initialPreparedStartRoomID = resolvedInitialRoomID
                preboundUngroupedRoomNotice = false
                var preparedSaved = resolvedSaved
                if let roomID = resolvedInitialRoomID, let room = roomStore?.room(id: roomID) {
                    let members = Set(room.members.map(\.agentID))
                    if var targets = preparedSaved.agentTargets {
                        targets = targets.filter { members.contains($0.value.agentID) }
                        preparedSaved.agentTargets = targets.isEmpty ? nil : targets
                    }
                }
                let initialUnfilled: Set<UUID> = (preparedSaved.usesRoles == true || hasLoadedInstances)
                    ? Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: preparedSaved, instances: scopedInstances))
                    : []
                definition = preparedSaved
                initialPreparedDefinition = preparedSaved
                initialPreparedUnfilledRoleIDs = initialUnfilled
                blockedByPrebindConflict = false
                input = effectiveInput
                taskInputModified = false
                modifiedRoleIDs = []
                importedIDs = []
                selectedRoomID = nil
                roomFillNotice = nil
                roomFillUnavailableEngineNotice = nil
                unfilledRoleIDs = initialUnfilled
                expiresAtModified = false
                pendingStart = nil
                attachments = [:]
            }
            for item in metadata {
                attachments[item.id] = item
            }
            isRestoringState = false
            syncActiveStartDraft()
            syncInternalSheetRegistration()
            if resolvedSaved.agents.isEmpty {
                hasLoadedInstances = true
            } else if !didAttemptPreloadInstances {
                _ = await refreshInstances(clearingDirectoryRejection: false)
            }
        } catch {
            if !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    private func fetchCatalogInstances(
        forRoomID roomID: UUID?
    ) async throws -> ([AgentWorkflowInstance], AgentWorkflowRoomCatalog?) {
        guard let roomID else {
            return ([], nil)
        }
        if endpoint.supportsRoomWorkflows {
            let response = try await endpoint.request(.roomCatalog(roomID: roomID), hostID: hostID)
            if let catalog = response.roomCatalog {
                return (catalog.instances, catalog)
            }
            if let items = response.instances?.items {
                return (items, nil)
            }
        }
        let localInstances = try await endpoint.instances(hostID: hostID)
        if let room = roomStore?.room(id: roomID) {
            let allowed = Set(room.members.map(\.agentID))
            return (localInstances.filter { allowed.contains($0.agentID) }, nil)
        }
        return (localInstances, nil)
    }

    @discardableResult
    private func refreshInstances(clearingDirectoryRejection: Bool = true) async -> Bool {
        instancesRefreshGeneration &+= 1
        let generation = instancesRefreshGeneration
        refreshingAgents = true
        defer {
            if instancesRefreshGeneration == generation {
                refreshingAgents = false
            }
        }
        let requestedRoomID = selectedStartRoomID
        do {
            var loaded = try await fetchCatalogInstances(forRoomID: requestedRoomID)
            try Task.checkCancellation()
            guard instancesRefreshGeneration == generation, selectedStartRoomID == requestedRoomID else { return false }
            var values = loaded.0
            let activeCreatedTarget: AgentWorkflowCreatedAgent? =
                createdAgentRoomID == requestedRoomID ? createdAgent : nil
            var matchedCreatedInstance = activeCreatedTarget.flatMap { target in values.first(where: { target.matches($0) }) }
            // #5: Manual `New Agent…` creates an ungrouped pane on the Host; look up the full
            // Host catalog once created, bind only an ungrouped pane into the frozen Room, and
            // reload the Room catalog so it appears and binds automatically on Mac and iOS.
            if matchedCreatedInstance == nil, let target = activeCreatedTarget, let roomID = requestedRoomID {
                let hostInstances = try await endpoint.instances(hostID: hostID)
                try Task.checkCancellation()
                guard
                    instancesRefreshGeneration == generation,
                    selectedStartRoomID == requestedRoomID,
                    createdAgent == target,
                    createdAgentRoomID == roomID else { return false }
                if let newlyCreated = hostInstances.first(where: { target.matches($0) }) {
                    if let mismatchError = createdAgentDirectoryLockError(for: newlyCreated, roleID: creatingRoleID) {
                        clearPendingNewAgentCreation()
                        agentError = mismatchError
                        return false
                    }
                    if let roomStore {
                        let existingOwner = roomStore.snapshot.room(containing: newlyCreated.agentID)
                        if let existingOwner, existingOwner.id != roomID {
                            clearPendingNewAgentCreation()
                            agentError = "\(newlyCreated.displayName) was already added to Room '\(existingOwner.name)' on another device."
                            return false
                        }
                        if existingOwner == nil {
                            do {
                                try await roomStore.assignMember(
                                    hostID: newlyCreated.hostID,
                                    paneID: newlyCreated.workspacePane.paneID,
                                    to: roomID,
                                    enforceCurrentSource: true
                                )
                            } catch let roomError as WorkspaceRoomError where roomError.code == .conflict {
                                let refreshed = await roomStore.refresh(forceFresh: true)
                                guard
                                    !Task.isCancelled,
                                    instancesRefreshGeneration == generation,
                                    selectedStartRoomID == requestedRoomID,
                                    createdAgent == target,
                                    createdAgentRoomID == roomID else { return false }
                                if refreshed?.room(containing: newlyCreated.agentID)?.id != roomID {
                                    clearPendingNewAgentCreation()
                                    agentError = roomError.localizedDescription
                                    return false
                                }
                            } catch {
                                guard !Task.isCancelled, instancesRefreshGeneration == generation else { return false }
                                clearPendingNewAgentCreation()
                                agentError = error.localizedDescription
                                return false
                            }
                            try Task.checkCancellation()
                            guard
                                instancesRefreshGeneration == generation,
                                selectedStartRoomID == requestedRoomID,
                                createdAgent == target,
                                createdAgentRoomID == roomID else { return false }
                        }
                    }
                    do {
                        let reloaded = try await fetchCatalogInstances(forRoomID: roomID)
                        try Task.checkCancellation()
                        guard instancesRefreshGeneration == generation, selectedStartRoomID == requestedRoomID else { return false }
                        loaded = reloaded
                        values = reloaded.0
                    } catch is CancellationError {
                        return false
                    } catch {
                        try Task.checkCancellation()
                        guard instancesRefreshGeneration == generation, selectedStartRoomID == requestedRoomID else { return false }
                    }
                    if let present = values.first(where: { target.matches($0) }) {
                        matchedCreatedInstance = present
                    } else {
                        values.append(newlyCreated)
                        matchedCreatedInstance = newlyCreated
                    }
                }
            }
            roomCatalog = loaded.1
            mergeRoomSessionDirectories(from: loaded.1)
            instances = values
            hasLoadedInstances = true
            if let saved = savedDefinition, saved.usesRoles != true {
                let resolvedSaved = saved.resolvingAgents(in: values)
                savedDefinition = resolvedSaved
                if definition == saved {
                    definition = resolvedSaved
                } else if var current = definition {
                    var updatedUntouchedLegacyRoles = false
                    var resolvedConflict = false
                    for role in current.agents {
                        guard
                            !modifiedRoleIDs.contains(role.id),
                            !unfilledRoleIDs.contains(role.id),
                            current.agentTargets?[role.id] == nil,
                            current.launchSpec(for: role.id) == nil,
                            let resolvedTarget = resolvedSaved.agentTargets?[role.id] else { continue }
                        let otherOwners = current.agents.filter { other in
                            guard other.id != role.id else { return false }
                            let otherAgentID = current.agentTargets?[other.id]?.agentID
                                ?? current.instance(for: other.id, in: values)?.agentID
                            return otherAgentID == resolvedTarget.agentID
                        }
                        if otherOwners.isEmpty {
                            current.bind(resolvedTarget, to: role.id)
                            updatedUntouchedLegacyRoles = true
                        } else {
                            let collidingModified = otherOwners.filter { modifiedRoleIDs.contains($0.id) }
                            if collidingModified.count == otherOwners.count {
                                for colliding in collidingModified {
                                    AgentWorkflowRoleMatcher.clearAssignment(for: colliding.id, in: &current)
                                    if current.agentInstanceIDs.contains(colliding.id) {
                                        unfilledRoleIDs.insert(colliding.id)
                                    }
                                }
                                if !unfilledRoleIDs.isEmpty, current.usesRoles != true {
                                    current.rememberTargets(from: values)
                                    for unfilledID in unfilledRoleIDs {
                                        AgentWorkflowRoleMatcher.clearAssignment(for: unfilledID, in: &current)
                                    }
                                    current.usesRoles = true
                                }
                                current.bind(resolvedTarget, to: role.id)
                                updatedUntouchedLegacyRoles = true
                                resolvedConflict = true
                            } else if current.agentInstanceIDs.contains(role.id) {
                                unfilledRoleIDs.insert(role.id)
                                if current.usesRoles != true {
                                    current.rememberTargets(from: values)
                                    for unfilledID in unfilledRoleIDs {
                                        AgentWorkflowRoleMatcher.clearAssignment(for: unfilledID, in: &current)
                                    }
                                    current.usesRoles = true
                                }
                                updatedUntouchedLegacyRoles = true
                            }
                        }
                    }
                    if updatedUntouchedLegacyRoles {
                        definition = current
                        reconcileModifiedRoleIDs()
                        if resolvedConflict {
                            roomFillNotice = "A configuration update assigned the same Agent to another role. Choose a different Agent or Reset before starting."
                        }
                    }
                }
                if initialPreparedDefinition == saved {
                    initialPreparedDefinition = resolvedSaved
                }
            }
            if let instance = matchedCreatedInstance {
                if let creatingRoleID {
                    if let mismatchError = createdAgentDirectoryLockError(for: instance, roleID: creatingRoleID) {
                        clearPendingNewAgentCreation()
                        agentError = mismatchError
                        return true
                    }
                    explicitSelectedAgentIDsByRoleID[creatingRoleID] = instance.agentID
                    updateRoleAssignment(for: creatingRoleID) { $0.bind(instance.target, to: creatingRoleID) }
                }
                clearPendingNewAgentCreation()
            }
            agentError = nil
            if
                clearingDirectoryRejection,
                startRejection?.directoryMismatch != nil || rejectedDirectoryFallback != nil,
                canClearDirectoryRejection {
                startRejection = nil
                rejectedDirectoryFallback = nil
            }
            return true
        } catch {
            if !Task.isCancelled, instancesRefreshGeneration == generation, selectedStartRoomID == requestedRoomID {
                agentError = error.localizedDescription
            }
            return false
        }
    }

    @discardableResult
    private func refreshOptionalLaunchCatalog() async -> Bool {
        guard !refreshingSessionDirectories else { return false }
        do {
            let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: false), hostID: hostID)
            try Task.checkCancellation()
            launchCatalog = response.launchCatalog
            var map: [AgentWorkflowSessionReference: String] = [:]
            for session in response.launchCatalog?.sessions ?? [] {
                let ref = AgentWorkflowSessionReference(session.identity)
                if map[ref] == nil {
                    map[ref] = session.directory
                }
            }
            if let catalog = roomCatalog {
                for remoteCatalog in catalog.launchCatalogsByHostID.values {
                    for session in remoteCatalog.sessions {
                        let ref = AgentWorkflowSessionReference(session.identity)
                        if map[ref] == nil {
                            map[ref] = session.directory
                        }
                    }
                }
            }
            if !map.isEmpty {
                sessionDirectories = map
            }
            return true
        } catch {
            // Older Hosts or transient catalog errors degrade gracefully to instances-only Room grouping.
            return false
        }
    }

    @discardableResult
    private func refreshSessionDirectories(clearingDirectoryRejection: Bool = true, refreshHost: Bool = true) async -> Bool {
        guard !refreshingSessionDirectories else { return false }
        refreshingSessionDirectories = true
        defer { refreshingSessionDirectories = false }
        do {
            let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: refreshHost), hostID: hostID)
            try Task.checkCancellation()
            launchCatalog = response.launchCatalog
            var map: [AgentWorkflowSessionReference: String] = [:]
            for session in response.launchCatalog?.sessions ?? [] {
                let ref = AgentWorkflowSessionReference(session.identity)
                if map[ref] == nil {
                    map[ref] = session.directory
                }
            }
            if let catalog = roomCatalog {
                for remoteCatalog in catalog.launchCatalogsByHostID.values {
                    for session in remoteCatalog.sessions {
                        let ref = AgentWorkflowSessionReference(session.identity)
                        if map[ref] == nil {
                            map[ref] = session.directory
                        }
                    }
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
            }
            return true
        } catch {
            if !Task.isCancelled {
                sessionDirectoriesError = error.localizedDescription
            }
            return false
        }
    }

    private func mergeRoomSessionDirectories(from catalog: AgentWorkflowRoomCatalog?) {
        guard let catalog else { return }
        var merged = sessionDirectories
        var changed = false
        for remoteCatalog in catalog.launchCatalogsByHostID.values {
            for session in remoteCatalog.sessions {
                let ref = AgentWorkflowSessionReference(session.identity)
                if merged[ref] == nil {
                    merged[ref] = session.directory
                    changed = true
                }
            }
        }
        if changed {
            sessionDirectories = merged
        }
    }

    private func entryRoleBindingChanged(
        from previous: AgentWorkflowDefinition,
        to updated: AgentWorkflowDefinition
    ) -> Bool {
        guard let entryRoleID = AgentWorkflowRoleMatcher.entryRoleID(in: updated) else { return false }
        let previousAgentID = previous.instance(for: entryRoleID, in: instances)?.agentID
            ?? previous.agentTargets?[entryRoleID]?.agentID
        let currentAgentID = updated.instance(for: entryRoleID, in: instances)?.agentID
            ?? updated.agentTargets?[entryRoleID]?.agentID
        let previousSpec = previous.launchSpec(for: entryRoleID)
        let currentSpec = updated.launchSpec(for: entryRoleID)
        return previousAgentID != currentAgentID || previousSpec != currentSpec
    }

    private func updateRoleAssignment(for roleID: UUID, _ mutate: (inout AgentWorkflowDefinition) -> Void) {
        guard let previous = definition, var updated = definition else { return }
        roleEditGeneration &+= 1
        if creatingRoleID == roleID {
            clearPendingNewAgentCreation()
        }
        let previousAgentID = updated.instance(for: roleID, in: instances)?.agentID ?? updated.agentTargets?[roleID]?.agentID
        let previousSpec = updated.launchSpec(for: roleID)
        mutate(&updated)
        let currentAgentID = updated.instance(for: roleID, in: instances)?.agentID ?? updated.agentTargets?[roleID]?.agentID
        let currentSpec = updated.launchSpec(for: roleID)
        let bindingChanged = previousAgentID != currentAgentID || previousSpec != currentSpec
        definition = updated
        if blockedByPrebindConflict, entryRoleBindingChanged(from: previous, to: updated) {
            blockedByPrebindConflict = false
        }
        if updated.agentTargets?[roleID] != nil || updated.launchSpec(for: roleID) != nil {
            unfilledRoleIDs.remove(roleID)
        }
        reconcileModifiedRoleIDs()
        if bindingChanged {
            startRejection = nil
            rejectedDirectoryFallback = nil
            roomFillUnavailableEngineNotice = nil
        }
    }

    private func effectiveHistoryAnchorAgentID(for roleID: UUID) -> AgentID? {
        guard
            let preboundAgent,
            let currentDef = definition ?? savedDefinition,
            let entryID = AgentWorkflowRoleMatcher.entryRoleID(in: currentDef),
            roleID != entryID else { return nil }
        let currentEntryAgentID = currentDef.agentTargets?[entryID]?.agentID
            ?? currentDef.instance(for: entryID, in: instances)?.agentID
        guard currentEntryAgentID == preboundAgent.agentID else { return nil }
        return preboundAgent.agentID
    }

    private func refreshForPicker(roleID: UUID) async {
        occupancyHydrationRoleID = roleID
        _ = await refreshInstances()
        occupancyRefreshRequest += 1
    }

    private func refreshOccupancy() async {
        occupancyGeneration += 1
        let generation = occupancyGeneration
        let targetRoleID = occupancyHydrationRoleID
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
            let freshOccupancy = AgentWorkflowOccupancy(runs: runs)
            occupancy = freshOccupancy
            let existingHydratedByRunID = Dictionary(
                recentWorkflowRuns.compactMap { run in
                    run.roleAgentIDs.isEmpty ? nil : (run.runID, run.roleAgentIDs)
                },
                uniquingKeysWith: { first, _ in first }
            )
            let baseline = AgentWorkflowRecentRunLoader.allBaselineRuns(from: runs).map { run in
                guard let existing = existingHydratedByRunID[run.runID] else { return run }
                return AgentWorkflowRecentRun(
                    runID: run.runID,
                    definitionID: run.definitionID,
                    createdAt: run.createdAt,
                    agentIDs: run.agentIDs,
                    roleAgentIDs: existing
                )
            }
            recentWorkflowRuns = baseline
            if let currentDef = definition ?? savedDefinition, freshOccupancy.isKnown {
                let activeRoles = AgentWorkflowRoleMatcher.activeRoles(in: currentDef)
                let otherBoundActiveAgentIDs: Set<AgentID> = {
                    guard let targetRoleID else { return [] }
                    return Set(
                        activeRoles
                            .filter { $0.id != targetRoleID }
                            .compactMap { other -> AgentID? in
                                currentDef.agentTargets?[other.id]?.agentID
                                    ?? currentDef.instance(for: other.id, in: instances)?.agentID
                            }
                    )
                }()
                let anchorAgentIDs: Set<AgentID> = {
                    if let targetRoleID {
                        if let pinnedAnchor = effectiveHistoryAnchorAgentID(for: targetRoleID) {
                            return [pinnedAnchor]
                        }
                        return otherBoundActiveAgentIDs
                    }
                    if let preboundAgent {
                        return [preboundAgent.agentID]
                    }
                    return []
                }()
                guard !anchorAgentIDs.isEmpty else { return }
                let peerRoleCount = max(0, activeRoles.count - 1)
                let hydrated = try await AgentWorkflowRecentRunLoader.load(
                    for: currentDef,
                    runs: runs,
                    instances: instances,
                    occupancy: freshOccupancy,
                    anchorAgentIDs: anchorAgentIDs,
                    excludedCandidateAgentIDs: otherBoundActiveAgentIDs,
                    peerRoleCount: peerRoleCount,
                    sleep: { [clock] duration in try await clock.sleep(for: duration) },
                    fetchRunDefinition: { [endpoint, hostID] runID in
                        try await endpoint.request(.runDefinition(runID), hostID: hostID).definition
                    }
                )
                try Task.checkCancellation()
                guard occupancyGeneration == generation else { return }
                let hydratedByRunID = Dictionary(
                    hydrated.map { ($0.runID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                recentWorkflowRuns = baseline.map { run in
                    if let updated = hydratedByRunID[run.runID], !updated.roleAgentIDs.isEmpty {
                        return updated
                    }
                    return run
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled, occupancyGeneration == generation {
                occupancy = .unknown
                recentWorkflowRuns = []
            }
        }
    }

    static func isDefiniteRevisionMismatch(_ error: Error) -> Bool {
        guard let workflowError = error as? AgentWorkflowError else { return false }
        return workflowError.message == "The workflow changed. Reload before starting."
    }

    static func isDefiniteAuthorizationExpired(_ error: Error) -> Bool {
        guard let workflowError = error as? AgentWorkflowError else { return false }
        return workflowError.message == "The workflow authorization has expired."
    }

    private func applyPresetOptions(
        _ options: AgentWorkflowPresetOptions?,
        maxRoundsText: String? = nil,
        scenario overrideScenario: AgentWorkflowScenario? = nil
    ) {
        presetCommit = options?.commit == true
        presetAcceptance = options?.acceptance == true
        presetPublish = options?.publish == true
        presetRequiresArtifacts = options?.requiresArtifacts ?? true
        let scenario = overrideScenario ?? builtInScenario
        if let defaultMax = scenario?.defaultMaximumRounds(publish: presetPublish) {
            if let maxRoundsText {
                presetMaxRoundsText = maxRoundsText
            } else {
                presetMaxRoundsText = String(options?.maximumRounds ?? defaultMax)
            }
        } else {
            presetMaxRoundsText = ""
        }
    }

    static func expandedBuiltInDefinition(
        from saved: AgentWorkflowDefinition,
        options: AgentWorkflowPresetOptions?
    ) -> AgentWorkflowDefinition? {
        guard saved.isReadOnlyBuiltIn, let scenario = saved.builtInScenario else { return nil }
        let normalized = try? options?.normalized(for: scenario)
        guard var rebuilt = try? scenario.builtInDefinition(hostID: saved.hostID, options: normalized) else { return nil }
        rebuilt.revision = saved.revision
        return rebuilt
    }

    private func rebuildBuiltInDefinition() {
        guard let saved = savedDefinition, pendingStart == nil else { return }
        guard var rebuilt = Self.expandedBuiltInDefinition(from: saved, options: currentPresetOptions) else { return }
        let validRoleIDs = Set(rebuilt.agents.map(\.id))
        if let current = definition {
            if let targets = current.agentTargets {
                let kept = targets.filter { validRoleIDs.contains($0.key) }
                rebuilt.agentTargets = kept.isEmpty ? nil : kept
            }
            if let specs = current.agentLaunchSpecs {
                let kept = specs.filter { roleID, spec in
                    guard validRoleIDs.contains(roleID) else { return false }
                    if spec.effectiveMode == .fork, case let .role(sourceRoleID) = spec.forkSource {
                        return validRoleIDs.contains(sourceRoleID)
                    }
                    return true
                }
                rebuilt.agentLaunchSpecs = kept.isEmpty ? nil : kept
            }
            rebuilt.initialInput = current.initialInput
        }
        explicitSelectedAgentIDsByRoleID = explicitSelectedAgentIDsByRoleID.filter { validRoleIDs.contains($0.key) }
        definition = rebuilt
        unfilledRoleIDs = Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: rebuilt, instances: scopedInstances))
        reconcileModifiedRoleIDs()
        startRejection = nil
        rejectedDirectoryFallback = nil
    }

    private func lockedDirectoryForNewAgent(excluding roleID: UUID?) -> (normalized: String, raw: String?)? {
        guard let definition else { return nil }
        return AgentWorkflowCandidatePriority.referenceDirectoriesByHostID(
            definition: definition,
            instances: scopedInstances,
            directoryCheck: directoryCheck,
            pinnedAnchorAgentID: effectivePinnedAnchorAgentID,
            excludingRoleID: roleID,
            homeDirectory: endpoint.hostHomeDirectory,
            homeDirectoriesByHostID: effectiveHomeDirectoriesByHostID
        )[hostID]
    }

    private func createdAgentDirectoryLockError(for instance: AgentWorkflowInstance, roleID: UUID?) -> String? {
        guard let locked = lockedDirectoryForNewAgent(excluding: roleID) else { return nil }
        let liveNorm = AgentWorkflowDirectoryPath.normalize(
            instance.workingDirectory,
            homeDirectory: endpoint.hostHomeDirectory
        )
        guard !liveNorm.isEmpty, liveNorm == locked.normalized else {
            let display = AgentWorkflowDirectoryPath.boundedForDisplay(
                locked.raw ?? locked.normalized,
                maxUTF8Bytes: 120
            )
            return "\(instance.displayName) is in a different working directory than '\(display)' and was not bound. Clear existing roles first or choose an Agent in '\(display)'."
        }
        return nil
    }

    private func clearPendingNewAgentCreation() {
        createdAgent = nil
        createdAgentRoomID = nil
        creatingRoleID = nil
        creatingRoomID = nil
    }

    private func beginNewAgentCreation(for roleID: UUID) {
        guard createdAgent == nil, !importing else { return }
        guard let roomID = selectedStartRoomID else {
            agentError = "Choose a Room before creating a new Agent."
            return
        }
        creatingRoleID = roleID
        creatingRoomID = roomID
        creationError = nil
        showingCreation = true
    }

    private func verifyRoomReadyForNewAgent(roomID: UUID, roomStore: WorkspaceRoomStore) async throws {
        let roomName = roomStore.room(id: roomID)?.name ?? "Room"
        if roomStore.isReadOnlyCache || !roomStore.canMutate {
            throw AgentWorkflowError("Room '\(roomName)' is currently offline (read-only cache). Reconnect before creating a new Agent in this Room.")
        }
        guard let fresh = await roomStore.refresh(forceFresh: true) else {
            throw AgentWorkflowError("Room '\(roomName)' is currently offline (read-only cache). Reconnect before creating a new Agent in this Room.")
        }
        if roomStore.isReadOnlyCache || !roomStore.canMutate {
            throw AgentWorkflowError("Room '\(roomName)' is currently offline (read-only cache). Reconnect before creating a new Agent in this Room.")
        }
        guard fresh.room(id: roomID) != nil else {
            throw AgentWorkflowError("Room '\(roomName)' no longer exists.")
        }
    }

    private func selectStartRoom(_ newRoomID: UUID?) {
        guard pendingStart == nil, newRoomID != selectedStartRoomID else { return }
        let oldRoomID = selectedStartRoomID
        selectedStartRoomID = newRoomID
        clearPendingNewAgentCreation()
        showingCreation = false
        preboundUngroupedRoomNotice = false
        explicitSelectedAgentIDsByRoleID.removeAll()
        roomCatalog = nil
        selectedRoomID = nil
        roomFillNotice = nil
        roomFillUnavailableEngineNotice = nil
        startRejection = nil
        rejectedDirectoryFallback = nil
        if var updated = definition {
            roleEditGeneration &+= 1
            let allowedInNewRoom = newRoomID.flatMap { id in
                roomStore?.room(id: id).map { Set($0.members.map(\.agentID)) }
            }
            Self.pruneIncompatibleBindingsForRoomSwitch(
                in: &updated,
                coordinatorHostID: hostID,
                clearingAllTargets: oldRoomID != nil || newRoomID == nil,
                allowedAgentIDs: allowedInNewRoom
            )
            definition = updated
            unfilledRoleIDs = Set(AgentWorkflowRoleMatcher.unassignedActiveRoleIDs(in: updated, instances: scopedInstances))
            reconcileModifiedRoleIDs()
        }
        hasLoadedInstances = false
        startRoomReloadGeneration &+= 1
        syncActiveStartDraft()
    }

    static func pruneIncompatibleBindingsForRoomSwitch(
        in definition: inout AgentWorkflowDefinition,
        coordinatorHostID: UUID,
        clearingAllTargets: Bool,
        allowedAgentIDs: Set<AgentID>? = nil
    ) {
        if clearingAllTargets {
            if let allowedAgentIDs, var targets = definition.agentTargets {
                targets = targets.filter { allowedAgentIDs.contains($0.value.agentID) }
                definition.agentTargets = targets.isEmpty ? nil : targets
            } else {
                definition.agentTargets = nil
            }
        } else if var targets = definition.agentTargets {
            targets = targets.filter {
                if let allowedAgentIDs {
                    return allowedAgentIDs.contains($0.value.agentID)
                }
                return $0.value.hostID == coordinatorHostID
            }
            definition.agentTargets = targets.isEmpty ? nil : targets
        }
        if var specs = definition.agentLaunchSpecs {
            specs = specs.filter { _, spec in
                if (spec.hostID ?? coordinatorHostID) != coordinatorHostID {
                    return false
                }
                if case let .agent(target) = spec.forkSource {
                    if let allowedAgentIDs, !allowedAgentIDs.contains(target.agentID) {
                        return false
                    }
                    if clearingAllTargets || target.hostID != coordinatorHostID {
                        return false
                    }
                }
                return true
            }
            var changed = true
            while changed {
                changed = false
                for (roleID, spec) in specs where spec.effectiveMode == .fork {
                    if case let .role(sourceRoleID) = spec.forkSource {
                        let hasSource = definition.agentTargets?[sourceRoleID] != nil || specs[sourceRoleID] != nil
                        if !hasSource {
                            specs.removeValue(forKey: roleID)
                            changed = true
                        }
                    }
                }
            }
            definition.agentLaunchSpecs = specs.isEmpty ? nil : specs
        }
    }

    private func forkRoleOptions(
        in definition: AgentWorkflowDefinition,
        excluding roleID: UUID
    ) -> [AgentWorkflowAutoCreateRoleView.ForkRoleOption] {
        definition.agents.compactMap { candidate in
            guard candidate.id != roleID else { return nil }
            let liveInstance = definition.instance(for: candidate.id, in: scopedInstances)
            let spec = definition.launchSpec(for: candidate.id)
            let pluginID = spec?.pluginID ?? liveInstance?.pluginID
            let resolvedHostID = spec?.hostID
                ?? definition.agentTargets?[candidate.id]?.hostID
                ?? liveInstance?.hostID
                ?? definition.hostID
            let workingDirectory = liveInstance?.workingDirectory
                ?? spec?.workingDirectory
                ?? spec?.session.flatMap { sessionDirectories[$0] }
            return .init(
                id: candidate.id,
                name: candidate.name,
                pluginID: pluginID,
                hostID: resolvedHostID,
                workingDirectory: workingDirectory
            )
        }
    }

    static func validateBeforeInitialStart(
        savedDefinition: AgentWorkflowDefinition? = nil,
        definition: AgentWorkflowDefinition,
        initialInput: AgentWorkflowInput,
        authorizationExpiresAt: Date,
        now: Date
    ) throws {
        guard authorizationExpiresAt > now else {
            throw AgentWorkflowError("The workflow authorization has expired.")
        }
        // Mirror Host's two sequential validation stages:
        // 1. AgentWorkflowStore.definitionAttachments validates savedDefinition + initialInput before role overrides.
        // Skip for built-in presets whose graph is dynamically rebuilt from `presetOptions` and `startRoomID`.
        if var savedCandidate = savedDefinition, !savedCandidate.isReadOnlyBuiltIn, savedCandidate != definition {
            savedCandidate.initialInput = initialInput
            try AgentWorkflowWire.validate(savedCandidate)
        }
        // 2. Host then validates the definition after applying role overrides.
        var candidate = try definition.applyingRoleOverrides(
            bindings: definition.agentTargets,
            launchSpecs: definition.agentLaunchSpecs,
            allowsCrossHost: true
        )
        candidate.initialInput = initialInput
        try AgentWorkflowWire.validate(candidate, allowsCrossHost: true)
    }

    private func clearStoredUnconfirmedDraftIfMatching(_ attempt: ManageAgentWorkflows.Operation) {
        guard case let .start(_, _, attemptRequestID, _, _, _, _, _, _, _, _, _, _) = attempt else { return }
        navigation.markStartRequestResolved(attemptRequestID, for: draftKey)
    }

    private func start(_ definition: AgentWorkflowDefinition) {
        guard !startDisabled else { return }
        let isInitialAttempt = pendingStart == nil
        if !isInitialAttempt, unresolvedPendingStart == nil {
            clearResolvedExternalPendingStart()
            error = "The previous start request has already been resolved. Review and start again if needed."
            return
        }
        if isInitialAttempt, let existing = navigation.unconfirmedStartStore.draft(for: draftKey), existing.hasUnconfirmedStart {
            handleConflictingExternalUnconfirmedStart(existing)
            return
        }
        if navigation.unconfirmedStartStore.isInFlight(for: draftKey) {
            error = "A start request for this workflow is already in progress."
            return
        }
        if isInitialAttempt {
            do {
                try Self.validateBeforeInitialStart(
                    savedDefinition: savedDefinition,
                    definition: definition,
                    initialInput: input,
                    authorizationExpiresAt: expiresAt,
                    now: now()
                )
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        let attempt = pendingStart ?? .start(
            definitionID: definition.id,
            expectedRevision: savedDefinition?.revision ?? definition.revision,
            requestID: UUID(),
            authorizationExpiresAt: expiresAt,
            initialInput: input,
            roleBindings: definition.agentTargets,
            roleLaunchSpecs: definition.agentLaunchSpecs,
            confirmedDirectoryFingerprint: nil,
            presetOptions: currentPresetOptions,
            startRoomID: selectedStartRoomID
        )
        let claim = navigation.unconfirmedStartStore.claimStart(
            makeStoredStartDraft(definition: definition, pendingStart: attempt),
            for: draftKey
        )
        switch claim {
        case .claimed:
            break
        case let .conflict(existing):
            handleConflictingExternalUnconfirmedStart(existing)
            return
        case .alreadyResolved:
            clearResolvedExternalPendingStart()
            error = "The previous start request has already been resolved. Review and start again if needed."
            return
        case .alreadyInFlight:
            error = "A start request for this workflow is already in progress."
            return
        }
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
                    fromSplitSidebar: fromSplitSidebar || presentationStyle.isEmbedded,
                    clearsEmbeddedDraft: presentationStyle.isEmbedded
                )
                pendingStart = nil
                rejectedDirectoryFallback = nil
                if presentationStyle.isEmbedded {
                    isRestoringState = true
                    applyPresetOptions(nil)
                    isRestoringState = false
                    rebuildBuiltInDefinition()
                }
                // Run-owned images are retained; remove only discarded draft images.
                await discard(importedIDs.subtracting(Set(input.attachmentIDs)))
                importedIDs.removeAll()
                if !presentationStyle.isEmbedded {
                    isDismissingSheet = true
                    navigation.unregisterInternalSheet(sheetRegistrationID)
                    dismiss()
                }
            } catch let preflightError as AgentWorkflowPreflightError {
                // Only unlock when this initial request never reached the Host;
                // a retry preflight failure (for example Host reconnecting before ready)
                // MUST preserve the already-sent unconfirmed requestID and draft protection.
                if isInitialAttempt {
                    pendingStart = nil
                    clearStoredUnconfirmedDraftIfMatching(attempt)
                    syncActiveStartDraft()
                    syncInternalSheetRegistration()
                }
                self.error = preflightError.localizedDescription
            } catch let rejection as AgentWorkflowStartRejection {
                pendingStart = nil
                clearStoredUnconfirmedDraftIfMatching(attempt)
                syncActiveStartDraft()
                syncInternalSheetRegistration()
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
            } catch let expiredError where Self.isDefiniteAuthorizationExpired(expiredError) {
                // Host checks existingStart(requestID) before authorization expiry, so this error
                // proves requestID never created a Run. Unlock so the user can pick a future expiry.
                pendingStart = nil
                clearStoredUnconfirmedDraftIfMatching(attempt)
                syncActiveStartDraft()
                syncInternalSheetRegistration()
                self.error = expiredError.localizedDescription
            } catch let revisionError where Self.isDefiniteRevisionMismatch(revisionError) {
                // Host checks existingStart(requestID) before checking expectedRevision, so this
                // error proves requestID was never started. Release the lock and reload the new revision.
                pendingStart = nil
                clearStoredUnconfirmedDraftIfMatching(attempt)
                syncActiveStartDraft()
                syncInternalSheetRegistration()
                if presentationStyle.isEmbedded {
                    await loadInitialState()
                    if self.error == nil {
                        self.error = "The workflow changed and was reloaded. Review before starting."
                    }
                } else {
                    self.error = revisionError.localizedDescription
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func deleteEmbeddedDefinition(_ definition: AgentWorkflowDefinition, onDeleted: (() -> Void)?) {
        guard !busy, !deletingDefinition else { return }
        deletingDefinition = true
        Task {
            defer { deletingDefinition = false }
            do {
                _ = try await endpoint.request(.deleteDefinition(definition.id, expectedRevision: definition.revision), hostID: hostID)
                if pendingStart == nil, !importedIDs.isEmpty {
                    let ids = importedIDs
                    importedIDs.removeAll()
                    await discard(ids)
                }
                if navigation.activeStartDraft?.definitionID == definition.id {
                    navigation.activeStartDraft = nil
                    navigation.pendingStartDraftCleanup = nil
                }
                navigation.storeStartDraft(nil, for: draftKey)
                onDeleted?()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func close() {
        guard !busy, !isDiscardingDraft else { return }
        busy = true
        isDiscardingSheet = true
        syncInternalSheetRegistration()
        Task {
            defer {
                isDiscardingSheet = false
                busy = false
            }
            // An unconfirmed start may already own the images on the Host; persist it
            // so reopening this configuration restores idempotent Retry.
            if unresolvedPendingStart != nil {
                persistUnconfirmedSheetStartIfNeeded()
            } else {
                lateImportGuard.abandonLateImports = true
                activeImport = nil
                importing = false
                let ids = importedIDs
                let protectedSavedIDs = Set(savedInitialInput.attachmentIDs)
                importedIDs.removeAll()
                input.attachmentIDs.removeAll { ids.contains($0) && !protectedSavedIDs.contains($0) }
                await discard(ids)
            }
            isDismissingSheet = true
            navigation.unregisterInternalSheet(sheetRegistrationID)
            navigation.flushQueuedExternalNavigationIfClean()
            dismiss()
        }
    }

    private func discard(_ ids: Set<UUID>) async {
        let values = Array(ids)
        for offset in stride(from: 0, to: values.count, by: AgentWorkflowWire.maximumAttachments) {
            let end = min(values.count, offset + AgentWorkflowWire.maximumAttachments)
            let batch = Array(values[offset..<end])
            do {
                _ = try await endpoint.request(.discardAttachments(batch), hostID: hostID)
                navigation.markAttachmentsDiscarded(Set(batch))
            } catch {
                Logger(subsystem: "com.jicezeng.ctrlx", category: "WorkflowUploads").debug("Could not discard draft images: \(error.localizedDescription)")
            }
        }
    }
}
