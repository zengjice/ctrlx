import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
struct AgentWorkflowAgentListView: View {
    private enum ConfigurationAction: Hashable, Identifiable {
        case edit(UUID)
        case start(UUID, expectedRevision: Int? = nil)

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
    @State private var overview: AgentWorkflowOverview?
    @State private var configurationAction: ConfigurationAction?
    @State private var showingNewWorkflowPicker = false
    @State private var savedForStart: SavedConfigurationStart?
    @State private var reviewingApprovalRun: AgentWorkflowRunState?
    @State private var loading = false
    @State private var featuredRun: AgentWorkflowRunState?
    @State private var changing = false
    @State private var continuePrompt: AgentWorkflowContinuePrompt?
    @State private var reviewingBackgroundResult: AgentWorkflowInvocationSummary?
    @State private var backgroundResultIDs: [UUID] = []
    @State private var pendingContinueRetry: AgentWorkflowRetryConfirmation?
    @State private var refreshGeneration = 0
    @State private var error: String?
    @State private var controlError: String?
    @State private var creationSheetID = UUID()
    @State private var editSheetID = UUID()
    @State private var approvalSheetID = UUID()
    @State private var backgroundSheetID = UUID()
    @State private var continueSheetID = UUID()
    @Environment(\.agentWorkflowNow) private var now
    @Dependency(\.continuousClock) private var clock

    private var configurations: [AgentWorkflowDefinitionSummary] {
        guard let overview else { return [] }
        let id = AgentID(hostID: overview.hostID, paneID: pane.paneID)
        return overview.definitions.filter { $0.agentIDs?.contains(id) == true }
    }

    private enum ActiveRunNotice {
        case defaultAgentReserved(AgentWorkflowRunSummary)
        case activeOnOtherAgents(AgentWorkflowRunSummary)
    }

    private var activeRuns: [AgentWorkflowRunSummary] {
        (overview?.runs.filter { !$0.status.isTerminal } ?? []).sorted { $0.createdAt > $1.createdAt }
    }

    private func currentAgentTarget(hostID: UUID) -> AgentWorkflowTarget {
        AgentWorkflowTarget(hostID: hostID, windowID: pane.windowID, paneID: pane.paneID)
    }

    private func activeRunNotice(for definition: AgentWorkflowDefinitionSummary) -> ActiveRunNotice? {
        let agents = Set(definition.agentIDs ?? [])
        if let reserved = activeRuns.first(where: { !agents.isDisjoint(with: $0.agentIDs ?? []) }) {
            return .defaultAgentReserved(reserved)
        }
        if let active = activeRuns.first(where: { $0.definitionID == definition.id }) {
            return .activeOnOtherAgents(active)
        }
        return nil
    }

    private func configurationSubtitle(for definition: AgentWorkflowDefinitionSummary) -> String {
        let steps = "\(definition.nodeCount) steps"
        switch activeRunNotice(for: definition) {
        case nil:
            return steps
        case let .defaultAgentReserved(run):
            if run.definitionID == definition.id {
                return "\(steps) · Default Agent in use · \(run.status.title)"
            }
            return "\(steps) · Default Agent in use by \(run.name) · \(run.status.title)"
        case let .activeOnOtherAgents(run):
            return "\(steps) · Active run · \(run.status.title)"
        }
    }

    var body: some View {
        List {
            if let overview {
                Section(featuredRun?.summary.status.isTerminal == true ? "Latest result" : "Current run") {
                    if let run = featuredRun {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                AgentWorkflowListLink(destination: .run(route: endpoint.id, hostID: overview.hostID, id: run.summary.id), navigation: navigation) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(run.summary.name)
                                        Text(run.progressDetail).font(.caption).foregroundStyle(run.summary.requiresActionReview || run.summary.awaitingStepCompletion == true || run.hasPendingApprovalNotification ? Color.orange : .secondary)
                                        if endpoint.isConnected, let retry = run.summary.automaticRetry {
                                            AgentWorkflowRetryLabel(status: retry).font(.caption)
                                        }
                                        if let issue = run.summary.issue {
                                            Text(issue).font(.caption).foregroundStyle(.orange).lineLimit(2)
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
                                    let paused = run.summary.status == .paused
                                    Button(action: change) {
                                        Label(paused ? "Continue workflow" : "Pause workflow", symbol: paused ? .play : .pause)
                                            .labelStyle(.iconOnly)
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(changing || error != nil || !endpoint.isConnected)
                                    .help(paused ? "Continue workflow" : "Pause workflow")
                                    .accessibilityValue(run.summary.status.title)
                                    .accessibilityIdentifier("workflow-agent-control")
                                }
                            }
                            if let approvalID = run.summary.pendingApprovalID, run.approvals?[approvalID] != nil {
                                Button("Review proposed action…") { reviewingApprovalRun = run }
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
                    } else {
                        Text("This Agent has no active workflow.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(configurations) { definition in
                        HStack {
                            Button { configurationAction = .edit(definition.id) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(definition.name)
                                    Text(configurationSubtitle(for: definition))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(changing || !endpoint.isConnected)
                            .accessibilityHint("Edit workflow")
                            .accessibilityIdentifier("workflow-agent-edit-\(definition.id)")
                            Button { configurationAction = .start(definition.id) } label: {
                                Label("Start workflow", symbol: .playFill).labelStyle(.iconOnly)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(changing || error != nil || !endpoint.isConnected)
                            .help("Start workflow")
                            .accessibilityIdentifier("workflow-agent-start-\(definition.id)")
                        }
                        #if os(macOS)
                        .frame(minHeight: 56)
                        .fixedSize(horizontal: false, vertical: true)
                        #endif
                    }
                    if configurations.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No saved workflows assign a role to this Agent.").foregroundStyle(.secondary)
                            Button { showingNewWorkflowPicker = true } label: {
                                Label("New workflow with this Agent…", symbol: .plus)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(changing || !endpoint.isConnected || !endpoint.isSupported)
                            .accessibilityIdentifier("workflow-agent-create")
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button { showingNewWorkflowPicker = true } label: {
                            Label("New workflow with this Agent…", symbol: .plus)
                        }
                        .disabled(changing || !endpoint.isConnected || !endpoint.isSupported)
                        .accessibilityIdentifier("workflow-agent-create")
                    }
                } header: { Text("Participating workflows") } footer: {
                    Text("One active run per Agent. Paused runs still reserve their Agents. You can choose different Agents when starting.")
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Button {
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
            } else if !endpoint.isConnected {
                Text("Connect to the Host to list this Agent's workflows.").foregroundStyle(.secondary)
            } else if error == nil {
                ProgressView("Loading workflows…")
            }
            if overview != nil, !endpoint.isConnected {
                Section { Text("Host offline · showing the last received state").foregroundStyle(.secondary) }
            }
            if let error {
                Section { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            }
        }
        #if os(macOS)
        // Popovers can retain the loading row's height after the catalog arrives.
        .id(overview?.hostID)
        #endif
        .navigationTitle("Agent workflows")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await refresh() } } label: { Label("Refresh", symbol: .arrowClockwise) }
                    .disabled(loading || changing || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-agent-refresh")
            }
        }
        .refreshable { await refresh() }
        .sheet(isPresented: $showingNewWorkflowPicker, onDismiss: {
            navigation.unregisterInternalSheet(creationSheetID)
            if let saved = savedForStart {
                savedForStart = nil
                configurationAction = .start(saved.id, expectedRevision: saved.revision)
            } else {
                navigation.flushQueuedExternalNavigationIfClean()
            }
            Task { await refresh() }
        }) {
            if let overview {
                AgentWorkflowCreationSheet(
                    endpoint: endpoint,
                    hostID: overview.hostID,
                    title: "New workflow with this Agent",
                    createAgent: createAgent,
                    existingConfigurations: overview.definitions,
                    initialActiveRuns: overview.runs,
                    navigation: navigation,
                    openAgent: openAgent,
                    preboundAgent: currentAgentTarget(hostID: overview.hostID),
                    onStartSaved: { savedForStart = .init(id: $0.id, revision: $0.revision) }
                )
                .onAppear { navigation.registerInternalSheet(creationSheetID, route: endpoint.id, blocksAutoDismiss: true) }
            }
        }
        .sheet(item: $configurationAction, onDismiss: {
            navigation.unregisterInternalSheet(editSheetID)
            navigation.flushQueuedExternalNavigationIfClean()
            Task { await refresh() }
        }) { action in
            if let overview {
                switch action {
                case let .edit(id):
                    AgentWorkflowEditSheet(endpoint: endpoint, hostID: overview.hostID, definitionID: id, createAgent: createAgent, initialActiveRuns: overview.runs)
                        .onAppear { navigation.registerInternalSheet(editSheetID, route: endpoint.id, blocksAutoDismiss: true) }
                case let .start(id, expectedRevision):
                    AgentWorkflowStartView(
                        endpoint: endpoint,
                        hostID: overview.hostID,
                        definitionID: id,
                        expectedRevision: expectedRevision,
                        createAgent: createAgent,
                        initialActiveRuns: overview.runs,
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
            if let overview, let approvalID = item.run.summary.pendingApprovalID, let approval = item.run.approvals?[approvalID] {
                AgentWorkflowApprovalView(endpoint: endpoint, hostID: overview.hostID, summary: item.run.summary, invocationID: approvalID, approval: approval) { updated in
                    featuredRun = updated
                    refreshGeneration += 1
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
            if let run = featuredRun, let overview {
                NavigationStack {
                    AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: overview.hostID, runID: run.summary.id, invocationID: invocation.id, accepted: { updated in
                        featuredRun = updated
                        refreshGeneration += 1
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
            navigation.unregisterInternalSheet(creationSheetID)
            navigation.unregisterInternalSheet(editSheetID)
            navigation.unregisterInternalSheet(approvalSheetID)
            navigation.unregisterInternalSheet(backgroundSheetID)
            navigation.unregisterInternalSheet(continueSheetID)
        }
        .task(id: "\(scenePhase):\(isWorkflowWorkspaceVisible):\(endpoint.isConnected)") {
            guard scenePhase == .active, isWorkflowWorkspaceVisible, endpoint.isConnected else { return }
            while !Task.isCancelled {
                await refresh()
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

    private func refresh() async {
        guard !loading, !changing, continuePrompt == nil, pendingContinueRetry == nil, configurationAction == nil, reviewingBackgroundResult == nil, !showingNewWorkflowPicker, reviewingApprovalRun == nil else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        loading = true
        defer { loading = false }
        do {
            let value = try await endpoint.overview(hostID: overview?.hostID)
            guard value.definitions.allSatisfy({ $0.agentIDs != nil }), value.runs.allSatisfy({ $0.agentIDs != nil }) else {
                throw AgentWorkflowError("Update the Host to list this Agent's participating workflows.")
            }
            let agentID = AgentID(hostID: value.hostID, paneID: pane.paneID)
            let runs = value.runs.filter { $0.agentIDs?.contains(agentID) == true }.sorted { $0.createdAt > $1.createdAt }
            let selected = runs.first(where: { !$0.status.isTerminal }) ?? runs.first
            let detail: AgentWorkflowRunState?
            let bgIDs: [UUID]
            if let selected {
                let response = try await endpoint.request(.run(selected.id), hostID: value.hostID)
                guard let state = response.run else {
                    throw AgentWorkflowError("The Host did not return this workflow.")
                }
                detail = state
                bgIDs = response.backgroundResultInvocationIDs ?? []
            } else {
                detail = nil
                bgIDs = []
            }
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            featuredRun = detail
            backgroundResultIDs = bgIDs
            overview = value
            error = nil
        } catch is CancellationError {
            // Navigation and connection changes cancel the old read.
        } catch {
            if !Task.isCancelled, generation == refreshGeneration {
                self.error = error.localizedDescription
            }
        }
    }

    private func change() {
        guard !changing, let run = featuredRun, let overview else { return }
        if run.summary.status == .paused {
            if backgroundResultIDs.isEmpty, let confirmation = run.retryConfirmation(hostID: overview.hostID) {
                pendingContinueRetry = confirmation
                return
            }
            continueRun()
            return
        }
        changing = true
        refreshGeneration += 1
        Task {
            do {
                featuredRun = try await endpoint.setWorkflowPaused(run.summary.status != .paused, runID: run.summary.id, hostID: overview.hostID)
                error = nil
            } catch { controlError = error.localizedDescription }
            changing = false
            await refresh()
        }
    }

    private func continueRun(
        fromPrompt: AgentWorkflowContinuePrompt? = nil,
        roundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil
    ) {
        guard !changing, let run = featuredRun, let overview else { return }
        if let confirmedRetry, confirmedRetry.hostID != overview.hostID || confirmedRetry.runID != run.summary.id {
            if let fresh = run.retryConfirmation(hostID: overview.hostID) {
                pendingContinueRetry = fresh
            }
            return
        }
        changing = true
        refreshGeneration += 1
        let pinnedRevision = fromPrompt?.expectedRevision ?? (run.requiresRoundLimitIncreaseToContinue ? run.summary.revision : nil)
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.continueWorkflow(
                    runID: run.summary.id,
                    hostID: overview.hostID,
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
                error = nil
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
                    } else if let freshRetry = updated.retryConfirmation(hostID: overview.hostID), freshRetry != confirmedRetry {
                        pendingContinueRetry = freshRetry
                    } else if
                        let prompt = AgentWorkflowContinuePrompt.make(
                            from: updated,
                            hostID: overview.hostID,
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
                            let freshRetry = latestRun.retryConfirmation(hostID: overview.hostID),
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
