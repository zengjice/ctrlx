import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
struct AgentWorkflowAgentListView: View {
    private enum ConfigurationAction: Hashable, Identifiable {
        case edit(UUID)
        case start(UUID, expectedRevision: Int? = nil, prebindCurrentAgent: Bool = true)

        var id: Self {
            self
        }
    }

    private struct SavedConfigurationStart: Equatable {
        let id: UUID
        let revision: Int
    }

    let endpoint: AgentWorkflowEndpoint
    let pane: WorkspacePaneIdentity
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    var openAllWorkflows: (() -> Void)?
    @Environment(\.isWorkflowWorkspaceVisible) private var isWorkflowWorkspaceVisible
    @Environment(\.scenePhase) private var scenePhase
    @State private var definitions: [AgentWorkflowDefinitionSummary]?
    @State private var catalogHostID: UUID?
    @State private var runsSnapshot: [AgentWorkflowRunSummary]?
    @State private var configurationAction: ConfigurationAction?
    @State private var showingNewWorkflowPicker = false
    @State private var savedForStart: SavedConfigurationStart?
    @State private var reviewingApprovalRun: AgentWorkflowRunState?
    @State private var activeRunRefreshCount = 0
    @State private var activeCatalogRefreshCount = 0
    @State private var hasLoadedRun = false
    @State private var featuredRun: AgentWorkflowRunState?
    @State private var featuredRunHostID: UUID?
    @State private var changing = false
    @State private var continuePrompt: AgentWorkflowContinuePrompt?
    @State private var reviewingBackgroundResult: AgentWorkflowInvocationSummary?
    @State private var backgroundResultIDs: [UUID] = []
    @State private var pendingContinueRetry: AgentWorkflowRetryConfirmation?
    @State private var runRefreshGeneration = 0
    @State private var catalogRefreshGeneration = 0
    @State private var runError: String?
    @State private var catalogError: String?
    @State private var controlError: String?
    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool
    @State private var userInteractedSinceOpen = false
    @State private var creationSheetID = UUID()
    @State private var editSheetID = UUID()
    @State private var approvalSheetID = UUID()
    @State private var backgroundSheetID = UUID()
    @State private var continueSheetID = UUID()
    @Environment(\.agentWorkflowNow) private var now
    @Dependency(\.continuousClock) private var clock

    private var resolvedHostID: UUID? {
        catalogHostID ?? featuredRunHostID
    }

    private var loadingRun: Bool {
        activeRunRefreshCount > 0
    }

    private var loadingCatalog: Bool {
        activeCatalogRefreshCount > 0
    }

    private var loading: Bool {
        loadingRun || loadingCatalog
    }

    private var matchingAutoOpenToken: AgentWorkflowNavigation.AutoOpenActiveRunToken? {
        guard
            let token = navigation.pendingAutoOpenActiveRun,
            token.route == endpoint.id,
            token.pane == pane else { return nil }
        return token
    }

    private var currentAgentID: AgentID? {
        resolvedHostID.map { AgentID(hostID: $0, paneID: pane.paneID) }
    }

    private func isAssignedToCurrentAgent(_ definition: AgentWorkflowDefinitionSummary) -> Bool {
        guard let currentAgentID else { return false }
        return definition.agentIDs?.contains(currentAgentID) == true
    }

    private var allConfigurations: [AgentWorkflowDefinitionSummary] {
        guard let definitions else { return [] }
        let assigned = definitions.filter { isAssignedToCurrentAgent($0) }
        let others = definitions.filter { !isAssignedToCurrentAgent($0) }
        return assigned + others
    }

    private var filteredConfigurations: [AgentWorkflowDefinitionSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allConfigurations }
        return allConfigurations.filter { definition in
            definition.name.localizedCaseInsensitiveContains(query)
                || (definition.tags ?? []).contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private enum ActiveRunNotice {
        case defaultAgentReserved(AgentWorkflowRunSummary)
        case activeOnOtherAgents(AgentWorkflowRunSummary)
    }

    private var activeRuns: [AgentWorkflowRunSummary] {
        (runsSnapshot?.filter { !$0.status.isTerminal } ?? []).sorted { $0.createdAt > $1.createdAt }
    }

    private func currentAgentTarget(hostID: UUID) -> AgentWorkflowTarget {
        AgentWorkflowTarget(hostID: hostID, windowID: pane.windowID, paneID: pane.paneID)
    }

    private func activeRunNotice(for definition: AgentWorkflowDefinitionSummary) -> ActiveRunNotice? {
        if let active = activeRuns.first(where: { $0.definitionID == definition.id }) {
            return .activeOnOtherAgents(active)
        }
        if isAssignedToCurrentAgent(definition) {
            let agents = Set(definition.agentIDs ?? [])
            if let reserved = activeRuns.first(where: { !agents.isDisjoint(with: $0.agentIDs ?? []) }) {
                return .defaultAgentReserved(reserved)
            }
        }
        return nil
    }

    private func configurationSubtitle(for definition: AgentWorkflowDefinitionSummary) -> String {
        let steps = "\(definition.nodeCount) steps"
        switch activeRunNotice(for: definition) {
        case nil:
            return steps
        case let .defaultAgentReserved(run):
            return "\(steps) · Default Agent in use by \(run.name) · \(run.isRestartRecovering == true ? "Recovering" : run.status.title)"
        case let .activeOnOtherAgents(run):
            return "\(steps) · Active run · \(run.isRestartRecovering == true ? "Recovering" : run.status.title)"
        }
    }

    private func markUserInteracted() {
        userInteractedSinceOpen = true
        navigation.cancelPendingAutoOpenActiveRun(for: endpoint.id, pane: pane)
    }

    private var hasActiveModal: Bool {
        continuePrompt != nil
            || pendingContinueRetry != nil
            || configurationAction != nil
            || reviewingBackgroundResult != nil
            || showingNewWorkflowPicker
            || reviewingApprovalRun != nil
    }

    private var searchFieldBar: some View {
        HStack(spacing: 6) {
            Symbols.magnifyingglass.image
                .foregroundStyle(.secondary)
                .font(.caption)
            TextField("Search workflows by name or tag", text: $searchQuery)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("workflow-agent-search")
            if !searchQuery.isEmpty {
                Button {
                    markUserInteracted()
                    searchQuery = ""
                } label: {
                    Symbols.xmarkCircleFill.image
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("workflow-agent-search-clear")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
    }

    var body: some View {
        List {
            if !endpoint.isConnected && definitions == nil && featuredRun == nil {
                Text("Connect to the Host to list this Agent's workflows.").foregroundStyle(.secondary)
            } else {
                Section(featuredRun?.summary.status.isTerminal == true ? "Latest result" : "Current run") {
                    if let run = featuredRun, let hostID = resolvedHostID {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                AgentWorkflowListLink(destination: .run(route: endpoint.id, hostID: hostID, id: run.summary.id), navigation: navigation) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(run.summary.name)
                                        Text(run.progressDetail).font(.caption).foregroundStyle(run.summary.requiresActionReview || run.summary.awaitingStepCompletion == true || run.hasPendingApprovalNotification ? Color.orange : .secondary)
                                        if endpoint.isConnected, let retry = run.summary.automaticRetry {
                                            AgentWorkflowRetryLabel(status: retry).font(.caption)
                                        }
                                        if let issue = run.summary.issue {
                                            Text(issue)
                                                .font(.caption)
                                                .foregroundStyle(run.summary.isRestartRecovering == true ? Color.secondary : Color.orange)
                                                .lineLimit(2)
                                        } else if let approvalSummary = run.pendingApprovalSummary {
                                            Text(approvalSummary).font(.caption).foregroundStyle(.orange).lineLimit(2)
                                        }
                                        if run.summary.status.isTerminal {
                                            Text("View result").font(.caption).foregroundStyle(.tint)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("workflow-agent-\(run.summary.status.isTerminal ? "recent" : "run")-\(run.summary.id)")
                                if !run.summary.status.isTerminal, !run.summary.requiresActionReview {
                                    let isRecovering = run.summary.isRestartRecovering == true
                                    let paused = run.summary.status == .paused && !isRecovering
                                    Button {
                                        markUserInteracted()
                                        change()
                                    } label: {
                                        Label(paused ? "Continue workflow" : "Pause workflow", symbol: paused ? .play : .pause)
                                            .labelStyle(.iconOnly)
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(changing || runError != nil || !endpoint.isConnected)
                                    .help(paused ? "Continue workflow" : "Pause workflow")
                                    .accessibilityValue(isRecovering ? "Recovering" : run.summary.status.title)
                                    .accessibilityIdentifier("workflow-agent-control")
                                }
                            }
                            if let approvalID = run.summary.pendingApprovalID, run.approvals?[approvalID] != nil {
                                Button("Review proposed action…") {
                                    markUserInteracted()
                                    reviewingApprovalRun = run
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                                .disabled(changing || !endpoint.isConnected)
                                .accessibilityIdentifier("workflow-agent-review-approval")
                            }
                        }
                        #if os(macOS)
                        .frame(minHeight: 56)
                        .fixedSize(horizontal: false, vertical: true)
                        #endif
                    } else if let runError {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(runError)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("workflow-agent-run-error")
                            Button("Retry") {
                                markUserInteracted()
                                Task { await refreshCurrentRun(autoOpenTokenID: nil) }
                            }
                            .buttonStyle(.borderless)
                            .disabled(loadingRun || changing || !endpoint.isConnected)
                            .accessibilityIdentifier("workflow-agent-run-retry")
                        }
                    } else if !hasLoadedRun && endpoint.isConnected {
                        ProgressView("Checking current run…")
                    } else {
                        Text("This Agent has no active workflow.").foregroundStyle(.secondary)
                    }
                    if featuredRun != nil, let runError {
                        Text(runError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("workflow-agent-run-error")
                    }
                }
                Section {
                    if definitions != nil {
                        if allConfigurations.count >= 5 || !searchQuery.isEmpty {
                            searchFieldBar
                        }
                        ForEach(filteredConfigurations) { definition in
                            HStack(spacing: 8) {
                                Button {
                                    markUserInteracted()
                                    configurationAction = .start(definition.id, prebindCurrentAgent: true)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(definition.name)
                                            if definition.isReadOnlyBuiltIn {
                                                Text("Built-in")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(.quaternary, in: Capsule())
                                            }
                                            if isAssignedToCurrentAgent(definition) {
                                                Text("Assigned")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(.quaternary, in: Capsule())
                                            }
                                        }
                                        Text(configurationSubtitle(for: definition))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(changing || !endpoint.isConnected)
                                .accessibilityHint("Start workflow with this Agent")
                                .accessibilityIdentifier("workflow-agent-start-\(definition.id)")

                                if !definition.isReadOnlyBuiltIn {
                                    Button {
                                        markUserInteracted()
                                        configurationAction = .edit(definition.id)
                                    } label: {
                                        Label("Edit workflow", symbol: .pencil).labelStyle(.iconOnly)
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(changing || !endpoint.isConnected)
                                    .help("Edit workflow")
                                    .accessibilityIdentifier("workflow-agent-edit-\(definition.id)")
                                }
                            }
                            .contextMenu {
                                Button {
                                    markUserInteracted()
                                    configurationAction = .start(definition.id, prebindCurrentAgent: true)
                                } label: {
                                    Label("Start with this Agent", symbol: .playFill)
                                }
                                .disabled(changing || !endpoint.isConnected)

                                if !definition.isReadOnlyBuiltIn {
                                    Button {
                                        markUserInteracted()
                                        configurationAction = .edit(definition.id)
                                    } label: {
                                        Label("Edit workflow", symbol: .pencil)
                                    }
                                    .disabled(changing || !endpoint.isConnected)
                                }
                            }
                            #if os(macOS)
                            .frame(minHeight: 56)
                            .fixedSize(horizontal: false, vertical: true)
                            #endif
                        }
                        if allConfigurations.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("No saved workflows on \(endpoint.name).").foregroundStyle(.secondary)
                                Button {
                                    markUserInteracted()
                                    showingNewWorkflowPicker = true
                                } label: {
                                    Label("New workflow with this Agent…", symbol: .plus)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(changing || !endpoint.isConnected || !endpoint.isSupported)
                                .accessibilityIdentifier("workflow-agent-create")
                            }
                            .padding(.vertical, 4)
                        } else {
                            if filteredConfigurations.isEmpty {
                                HStack {
                                    Text("No matching workflows.").foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Clear search") {
                                        markUserInteracted()
                                        searchQuery = ""
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            Button {
                                markUserInteracted()
                                showingNewWorkflowPicker = true
                            } label: {
                                Label("New workflow with this Agent…", symbol: .plus)
                            }
                            .disabled(changing || !endpoint.isConnected || !endpoint.isSupported)
                            .accessibilityIdentifier("workflow-agent-create")
                        }
                        if let catalogError {
                            Text(catalogError)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("workflow-agent-catalog-error")
                        }
                    } else if let catalogError {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(catalogError)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("workflow-agent-catalog-error")
                            Button("Retry") {
                                markUserInteracted()
                                Task { await refreshCatalog() }
                            }
                            .buttonStyle(.borderless)
                            .disabled(loadingCatalog || changing || !endpoint.isConnected)
                            .accessibilityIdentifier("workflow-agent-catalog-retry")
                        }
                    } else if endpoint.isConnected {
                        ProgressView("Loading workflows…")
                    }
                } header: { Text("Workflows") } footer: {
                    Text("Tap a workflow to start with this Agent as the execution role. Saved defaults stay unchanged.")
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Button {
                        markUserInteracted()
                        if let openAllWorkflows {
                            openAllWorkflows()
                        } else {
                            navigation.openHost(route: endpoint.id)
                        }
                    } label: {
                        HStack {
                            Label("All Workflows on \(endpoint.name)", symbol: .flowchart)
                            Spacer()
                            Symbols.chevronRight.image.foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workflow-agent-open-all")
                }
            }
            if definitions != nil || featuredRun != nil, !endpoint.isConnected {
                Section { Text("Host offline · showing the last received state").foregroundStyle(.secondary) }
            }
        }
        #if os(macOS)
        // Popovers can retain the loading row's height after the catalog arrives.
        .id(catalogHostID)
        #endif
        .navigationTitle("Agent workflows")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    markUserInteracted()
                    Task { await refresh(autoOpenTokenID: nil) }
                } label: { Label("Refresh", symbol: .arrowClockwise) }
                    .disabled(loading || changing || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-agent-refresh")
            }
        }
        .refreshable {
            markUserInteracted()
            await refresh(autoOpenTokenID: nil)
        }
        .onChange(of: searchQuery) { _, newValue in
            if !newValue.isEmpty {
                markUserInteracted()
            }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused {
                markUserInteracted()
            }
        }
        .onChange(of: matchingAutoOpenToken?.id) { _, newTokenID in
            guard let newTokenID else { return }
            userInteractedSinceOpen = false
            guard scenePhase == .active, isWorkflowWorkspaceVisible, endpoint.isConnected else { return }
            Task { await refreshCurrentRun(autoOpenTokenID: newTokenID, force: true) }
        }
        .sheet(isPresented: $showingNewWorkflowPicker, onDismiss: {
            navigation.unregisterInternalSheet(creationSheetID)
            if let saved = savedForStart {
                savedForStart = nil
                configurationAction = .start(saved.id, expectedRevision: saved.revision, prebindCurrentAgent: false)
            } else {
                navigation.flushQueuedExternalNavigationIfClean()
            }
            Task { await refresh(autoOpenTokenID: nil) }
        }) {
            if let hostID = catalogHostID, let definitions {
                let target = currentAgentTarget(hostID: hostID)
                let blankDraft = AgentWorkflowDefinition(name: "", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
                    .prebindingFirstRole(to: target)
                AgentWorkflowEditor(
                    endpoint: endpoint,
                    definition: blankDraft,
                    isNew: true,
                    createAgent: createAgent,
                    existingConfigurations: definitions,
                    initialActiveRuns: runsSnapshot,
                    onStart: { savedForStart = .init(id: $0.id, revision: $0.revision) },
                    expandRolesOnOpen: true
                )
                .onAppear { navigation.registerInternalSheet(creationSheetID, route: endpoint.id, blocksAutoDismiss: true) }
            }
        }
        .sheet(item: $configurationAction, onDismiss: {
            navigation.unregisterInternalSheet(editSheetID)
            navigation.flushQueuedExternalNavigationIfClean()
            Task { await refresh(autoOpenTokenID: nil) }
        }) { action in
            if let hostID = resolvedHostID {
                switch action {
                case let .edit(id):
                    AgentWorkflowEditSheet(
                        endpoint: endpoint,
                        hostID: hostID,
                        definitionID: id,
                        createAgent: createAgent,
                        initialActiveRuns: runsSnapshot
                    )
                    .onAppear { navigation.registerInternalSheet(editSheetID, route: endpoint.id, blocksAutoDismiss: true) }
                case let .start(id, expectedRevision, prebindCurrentAgent):
                    AgentWorkflowStartView(
                        endpoint: endpoint,
                        hostID: hostID,
                        definitionID: id,
                        expectedRevision: expectedRevision,
                        createAgent: createAgent,
                        initialActiveRuns: runsSnapshot,
                        preboundAgent: prebindCurrentAgent ? currentAgentTarget(hostID: hostID) : nil,
                        navigation: navigation,
                        openAgent: openAgent
                    )
                }
            }
        }
        .sheet(item: Binding(get: { reviewingApprovalRun.map { ApprovalSheetState(run: $0) } }, set: {
            if $0 == nil {
                reviewingApprovalRun = nil
            }
        }), onDismiss: {
            navigation.unregisterInternalSheet(approvalSheetID)
            navigation.flushQueuedExternalNavigationIfClean()
        }) { item in
            if let hostID = resolvedHostID, let approvalID = item.run.summary.pendingApprovalID, let approval = item.run.approvals?[approvalID] {
                AgentWorkflowApprovalView(endpoint: endpoint, hostID: hostID, summary: item.run.summary, invocationID: approvalID, approval: approval) { updated in
                    featuredRun = updated
                    runRefreshGeneration += 1
                }
                .onAppear { navigation.registerInternalSheet(approvalSheetID, route: endpoint.id, blocksAutoDismiss: true) }
            }
        }
        .confirmationDialog(
            "Continue workflow and retry failed steps?",
            isPresented: Binding(get: { pendingContinueRetry != nil }, set: {
                if !$0 {
                    pendingContinueRetry = nil
                }
            })
        ) {
            if let confirmation = pendingContinueRetry {
                Button("Continue and retry") {
                    pendingContinueRetry = nil
                    continueRun(confirmedRetry: confirmation)
                }
                .disabled(changing || !endpoint.isConnected)
                .accessibilityIdentifier("workflow-agent-confirm-continue-retry")
            }
        } message: {
            Text(pendingContinueRetry?.message ?? "Failed steps in this round will be retried. Already succeeded steps will not be rerun.")
        }
        .alert("Workflow control", isPresented: Binding(get: { controlError != nil }, set: {
            if !$0 {
                controlError = nil
            }
        })) {
            Button("OK") { controlError = nil }
        } message: { Text(controlError ?? "") }
        .sheet(item: $reviewingBackgroundResult, onDismiss: {
            navigation.unregisterInternalSheet(backgroundSheetID)
            navigation.flushQueuedExternalNavigationIfClean()
        }) { invocation in
            if let run = featuredRun, let hostID = resolvedHostID {
                NavigationStack {
                    AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: run.summary.id, invocationID: invocation.id, accepted: { updated in
                        featuredRun = updated
                        runRefreshGeneration += 1
                    })
                }
                .onAppear { navigation.registerInternalSheet(backgroundSheetID, route: endpoint.id, blocksAutoDismiss: true) }
            }
        }
        .sheet(item: $continuePrompt, onDismiss: {
            navigation.unregisterInternalSheet(continueSheetID)
            navigation.flushQueuedExternalNavigationIfClean()
        }) { prompt in
            AgentWorkflowContinueSheet(
                prompt: prompt,
                canSubmit: !changing && endpoint.isConnected,
                submitting: changing,
                cancel: { continuePrompt = nil },
                confirm: { roundLimit, expiresAt in
                    continueRun(
                        fromPrompt: prompt,
                        roundLimit: roundLimit,
                        authorizationExpiresAt: expiresAt,
                        confirmedRetry: prompt.confirmedRetry
                    )
                }
            )
            .onAppear { navigation.registerInternalSheet(continueSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .onChange(of: navigation.internalSheetDismissToken(for: endpoint.id)) { _, _ in
            showingNewWorkflowPicker = false
            configurationAction = nil
            reviewingApprovalRun = nil
            reviewingBackgroundResult = nil
            continuePrompt = nil
        }
        .onDisappear {
            navigation.cancelPendingAutoOpenActiveRun(for: endpoint.id, pane: pane)
            navigation.unregisterInternalSheet(creationSheetID)
            navigation.unregisterInternalSheet(editSheetID)
            navigation.unregisterInternalSheet(approvalSheetID)
            navigation.unregisterInternalSheet(backgroundSheetID)
            navigation.unregisterInternalSheet(continueSheetID)
        }
        .task(id: "\(scenePhase):\(isWorkflowWorkspaceVisible):\(endpoint.isConnected)") {
            guard scenePhase == .active, isWorkflowWorkspaceVisible, endpoint.isConnected else { return }
            var initialAutoOpenTokenID = matchingAutoOpenToken?.id
            while !Task.isCancelled {
                await refresh(autoOpenTokenID: initialAutoOpenTokenID)
                initialAutoOpenTokenID = nil
                do { try await clock.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private struct ApprovalSheetState: Identifiable {
        let run: AgentWorkflowRunState
        var id: UUID {
            run.summary.id
        }
    }

    private func refresh(autoOpenTokenID: UUID?) async {
        async let runTask: Void = refreshCurrentRun(autoOpenTokenID: autoOpenTokenID)
        async let catalogTask: Void = refreshCatalog()
        _ = await (runTask, catalogTask)
    }

    private func refreshCurrentRun(autoOpenTokenID: UUID?, force: Bool = false) async {
        guard force || !loadingRun, !changing, !hasActiveModal else { return }
        runRefreshGeneration += 1
        let generation = runRefreshGeneration
        activeRunRefreshCount += 1
        defer { activeRunRefreshCount -= 1 }
        do {
            let response = try await endpoint.request(.terminal(pane), hostID: resolvedHostID)
            try Task.checkCancellation()
            guard generation == runRefreshGeneration else { return }
            featuredRun = response.run
            featuredRunHostID = response.hostID
            backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
            hasLoadedRun = true
            runError = nil
            if let tokenID = autoOpenTokenID {
                let canAutoOpen = !userInteractedSinceOpen
                    && !changing
                    && !hasActiveModal
                    && isWorkflowWorkspaceVisible
                    && navigation.isPresented
                    && navigation.path.last == .agent(route: endpoint.id, pane: pane)
                let consumed = navigation.consumePendingAutoOpenActiveRun(
                    tokenID: tokenID,
                    route: endpoint.id,
                    pane: pane
                )
                if canAutoOpen, consumed, let activeRun = response.run, !activeRun.summary.status.isTerminal {
                    navigation.applyNavigationImmediately(
                        to: navigation.path + [.run(route: endpoint.id, hostID: response.hostID, id: activeRun.summary.id)]
                    )
                }
            }
        } catch is CancellationError {
            // Navigation and connection changes cancel the old read.
        } catch {
            if !Task.isCancelled, generation == runRefreshGeneration {
                hasLoadedRun = true
                runError = error.localizedDescription
                if let tokenID = autoOpenTokenID {
                    _ = navigation.consumePendingAutoOpenActiveRun(
                        tokenID: tokenID,
                        route: endpoint.id,
                        pane: pane
                    )
                }
            }
        }
    }

    private func refreshCatalog() async {
        guard !loadingCatalog, !changing, !hasActiveModal else { return }
        catalogRefreshGeneration += 1
        let generation = catalogRefreshGeneration
        activeCatalogRefreshCount += 1
        defer { activeCatalogRefreshCount -= 1 }

        if let knownHostID = resolvedHostID {
            async let configsTask: UUID? = fetchConfigurations(hostID: knownHostID, generation: generation)
            async let runsTask: Void = fetchRunsSnapshot(hostID: knownHostID, generation: generation)
            _ = await (configsTask, runsTask)
        } else if let loadedHostID = await fetchConfigurations(hostID: nil, generation: generation) {
            await fetchRunsSnapshot(hostID: loadedHostID, generation: generation)
        }
    }

    @discardableResult
    private func fetchConfigurations(hostID: UUID?, generation: Int) async -> UUID? {
        do {
            let loaded = try await endpoint.configurations(hostID: hostID)
            try Task.checkCancellation()
            guard generation == catalogRefreshGeneration else { return nil }
            catalogHostID = loaded.hostID
            definitions = loaded.items
            catalogError = nil
            return loaded.hostID
        } catch is CancellationError {
            return nil
        } catch {
            if !Task.isCancelled, generation == catalogRefreshGeneration {
                catalogError = error.localizedDescription
            }
            return nil
        }
    }

    private func fetchRunsSnapshot(hostID: UUID, generation: Int) async {
        do {
            let loadedRuns = try await endpoint.runs(hostID: hostID)
            try Task.checkCancellation()
            guard generation == catalogRefreshGeneration else { return }
            runsSnapshot = loadedRuns
        } catch is CancellationError {
            // Navigation and connection changes cancel the old read.
        } catch {
            if !Task.isCancelled, generation == catalogRefreshGeneration {
                runsSnapshot = nil
            }
        }
    }

    private func change() {
        guard !changing, let run = featuredRun, let hostID = resolvedHostID else { return }
        let isPausedForOperator = run.summary.status == .paused && run.summary.isRestartRecovering != true
        if isPausedForOperator {
            if backgroundResultIDs.isEmpty, let confirmation = run.retryConfirmation(hostID: hostID) {
                pendingContinueRetry = confirmation
                return
            }
            continueRun()
            return
        }
        changing = true
        runRefreshGeneration += 1
        Task {
            do {
                featuredRun = try await endpoint.setWorkflowPaused(true, runID: run.summary.id, hostID: hostID)
                runError = nil
            } catch { controlError = error.localizedDescription }
            changing = false
            await refresh(autoOpenTokenID: nil)
        }
    }

    private func continueRun(
        fromPrompt: AgentWorkflowContinuePrompt? = nil,
        roundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil
    ) {
        guard !changing, let run = featuredRun, let hostID = resolvedHostID else { return }
        if let confirmedRetry, confirmedRetry.hostID != hostID || confirmedRetry.runID != run.summary.id {
            if let fresh = run.retryConfirmation(hostID: hostID) {
                pendingContinueRetry = fresh
            }
            return
        }
        changing = true
        runRefreshGeneration += 1
        let pinnedRevision = fromPrompt?.expectedRevision ?? (run.requiresRoundLimitIncreaseToContinue ? run.summary.revision : nil)
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.continueWorkflow(
                    runID: run.summary.id,
                    hostID: hostID,
                    expectedRevision: pinnedRevision,
                    roundLimit: roundLimit,
                    authorizationExpiresAt: authorizationExpiresAt,
                    confirmedRetry: confirmedRetry,
                    now: { now() }
                )
                try Task.checkCancellation()
                featuredRun = response.run
                backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
                controlError = nil
                runError = nil
                if let invocation = response.backgroundResultInvocation {
                    continuePrompt = nil
                    reviewingBackgroundResult = invocation
                } else if let updated = response.run, updated.summary.status == .paused {
                    if
                        let activePrompt = fromPrompt,
                        updated.summary.revision == activePrompt.expectedRevision,
                        !updated.summary.requiresActionReview,
                        authorizationExpiresAt == nil,
                        updated.requiresAuthorizationRenewal(now: now()) {
                        continuePrompt = activePrompt.requiringAuthorizationRenewal(
                            updated,
                            keptRoundLimit: roundLimit
                        )
                    } else if let pinnedRevision, updated.summary.revision != pinnedRevision {
                        continuePrompt = nil
                        controlError = AgentWorkflowEndpoint.staleContinueMessage(for: updated)
                    } else if fromPrompt != nil {
                        continuePrompt = nil
                        controlError = AgentWorkflowEndpoint.staleContinueMessage(for: updated)
                    } else if updated.summary.requiresActionReview {
                        controlError = "Open the workflow and review the protected action."
                    } else if let freshRetry = updated.retryConfirmation(hostID: hostID), freshRetry != confirmedRetry {
                        pendingContinueRetry = freshRetry
                    } else if
                        let prompt = AgentWorkflowContinuePrompt.make(
                            from: updated,
                            hostID: hostID,
                            requestedRoundLimit: roundLimit,
                            confirmedRetry: confirmedRetry,
                            now: now()
                        ) {
                        continuePrompt = prompt
                    }
                } else {
                    continuePrompt = nil
                }
            } catch let continueError as AgentWorkflowContinueError {
                guard !Task.isCancelled else { return }
                switch continueError {
                case let .authorizationRenewedButResumeFailed(latest, message):
                    featuredRun = latest.run ?? featuredRun
                    backgroundResultIDs = latest.backgroundResultInvocationIDs ?? []
                    if
                        let activePrompt = fromPrompt,
                        let latestRun = latest.run,
                        let updatedPrompt = activePrompt.afterAuthorizationRenewed(
                            latestRun,
                            keptRoundLimit: roundLimit,
                            message: message
                        ) {
                        continuePrompt = updatedPrompt
                    } else {
                        continuePrompt = nil
                        if
                            let latestRun = latest.run,
                            let freshRetry = latestRun.retryConfirmation(hostID: hostID),
                            freshRetry != confirmedRetry {
                            pendingContinueRetry = freshRetry
                        } else {
                            controlError = continueError.localizedDescription
                        }
                    }
                case let .workflowChanged(latest, message):
                    featuredRun = latest.run ?? featuredRun
                    backgroundResultIDs = latest.backgroundResultInvocationIDs ?? []
                    continuePrompt = nil
                    controlError = message
                case let .resumeFailed(latest, message):
                    if let latest {
                        featuredRun = latest.run ?? featuredRun
                        backgroundResultIDs = latest.backgroundResultInvocationIDs ?? []
                    }
                    if let activePrompt = fromPrompt {
                        continuePrompt = activePrompt.withError(message, keptRoundLimit: roundLimit)
                    } else {
                        controlError = message
                    }
                }
            } catch {
                if !Task.isCancelled {
                    if let activePrompt = fromPrompt {
                        continuePrompt = activePrompt.withError(error.localizedDescription, keptRoundLimit: roundLimit)
                    } else {
                        controlError = error.localizedDescription
                    }
                }
            }
        }
    }
}

@MainActor
private struct AgentWorkflowEditSheet: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let definitionID: UUID
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    var initialActiveRuns: [AgentWorkflowRunSummary]?
    @Environment(\.dismiss) private var dismiss
    @State private var definition: AgentWorkflowDefinition?
    @State private var error: String?

    var body: some View {
        if let definition {
            AgentWorkflowEditor(endpoint: endpoint, definition: definition, isNew: false, createAgent: createAgent, initialActiveRuns: initialActiveRuns)
        } else {
            NavigationStack {
                Form {
                    if let error {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    } else {
                        ProgressView("Loading configuration…")
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("Edit workflow")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 500)
            #endif
            .task {
                do {
                    let response = try await endpoint.request(.definition(definitionID), hostID: hostID)
                    guard let value = response.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
                    guard !value.isReadOnlyBuiltIn else {
                        throw AgentWorkflowError("Built-in workflow configurations are read-only. Duplicate to customize.")
                    }
                    try Task.checkCancellation()
                    definition = value
                } catch {
                    if !Task.isCancelled {
                        self.error = error.localizedDescription
                    }
                }
            }
        }
    }
}
