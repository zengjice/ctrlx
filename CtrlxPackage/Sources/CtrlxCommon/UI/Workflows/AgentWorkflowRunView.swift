import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
struct AgentWorkflowRunView: View {
    private struct ApprovalReview: Identifiable {
        let snapshot: AgentWorkflowRunState
        var id: UUID {
            snapshot.summary.id
        }
    }

    private struct InspectedInvocation: Identifiable {
        let invocation: AgentWorkflowInvocationSummary
        let initialPart: ManageAgentWorkflows.TextPart
        var id: UUID {
            invocation.id
        }
    }

    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let openAgent: (AgentWorkflowInstance) -> Void
    let navigation: AgentWorkflowNavigation?
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    let onDeleted: (() -> Void)?
    @AppStorage private var viewedCompletion: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isWorkflowWorkspaceVisible) private var isWorkflowWorkspaceVisible
    @Environment(\.dismiss) private var dismiss
    @Environment(WorkspaceRoomStore.self) private var roomStore: WorkspaceRoomStore?
    @State private var state: AgentWorkflowRunState?
    @State private var loadedDefinition: (runID: UUID, value: AgentWorkflowDefinition)?
    @State private var history: [AgentWorkflowInvocationSummary] = []
    @State private var error: String?
    @State private var changing = false
    @State private var reviewingAction: ApprovalReview?
    @State private var confirmingEnd = false
    @State private var confirmingDelete = false
    @State private var continuePrompt: AgentWorkflowContinuePrompt?
    @State private var controlNotice: String?
    @State private var showingRunAgain = false
    @State private var inspectedInvocation: InspectedInvocation?
    @State private var selectedDiagramStepID: UUID?
    @State private var roundLimitText = "1"
    @State private var hasEditedInlineRoundLimit = false
    @State private var taskRefresh = 0
    @State private var detailVisible = false
    @State private var supportsNotificationRead = false
    private struct RetryInvocationSelection: Identifiable {
        let nodeName: String
        let invocation: AgentWorkflowInvocationSummary
        var id: UUID {
            invocation.id
        }
    }

    @State private var backgroundResultIDs: [UUID] = []
    @State private var recoverableUncertainIDs: [UUID] = []
    @State private var latestReplyIDs: [UUID] = []
    @State private var reviewingBackgroundResult: AgentWorkflowInvocationSummary?
    @State private var reviewingLatestReply: AgentWorkflowInvocationSummary?
    @State private var approvalSheetID = UUID()
    @State private var continueSheetID = UUID()
    @State private var backgroundSheetID = UUID()
    @State private var latestReplySheetID = UUID()
    @State private var inspectedInvocationSheetID = UUID()
    @State private var confirmingRetryStep: RetryInvocationSelection?
    @State private var pendingContinueRetry: AgentWorkflowRetryConfirmation?
    @State private var notificationReadError: String?
    @FocusState private var inlineRoundLimitFocused: Bool
    @Environment(\.agentWorkflowNow) private var now
    @Dependency(\.continuousClock) private var clock
    @Dependency(ClipboardClient.self) private var clipboard

    init(
        endpoint: AgentWorkflowEndpoint,
        hostID: UUID,
        runID: UUID,
        openAgent: @escaping (AgentWorkflowInstance) -> Void,
        navigation: AgentWorkflowNavigation? = nil,
        createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)? = nil,
        onDeleted: (() -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.runID = runID
        self.openAgent = openAgent
        self.navigation = navigation
        self.createAgent = createAgent
        self.onDeleted = onDeleted
        self._viewedCompletion = AppStorage(wrappedValue: false, "workflow-viewed-\(hostID)-\(runID)")
    }

    var body: some View {
        List {
            if !endpoint.isReady {
                Section {
                    ProgressView(endpoint.isConnected ? "Waiting for Host information…" : "Connecting to Host…")
                        .accessibilityIdentifier("workflow-run-connecting")
                    Text("This workflow will load automatically when the Host is ready.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let state {
                statusSummarySection(state)
                if let output = latestOutput {
                    AgentWorkflowRunOutputView(
                        endpoint: endpoint, hostID: hostID, runID: runID, invocation: output,
                        nodeName: state.nodes.first(where: { $0.id == output.nodeID })?.name ?? "Node", refresh: taskRefresh,
                        copyText: { clipboard.setString($0) }
                    )
                    .id("\(endpoint.id):\(hostID):\(runID):\(output.id)")
                }
                if let definition = runDefinition.wrappedValue {
                    Section("Workflow map") {
                        AgentWorkflowDiagram(definition: definition, state: state, selectedStepID: selectedDiagramStepID) { stepID in
                            handleDiagramStepSelection(stepID, in: state)
                        }
                    }
                }
            } else if error == nil, endpoint.isReady {
                ProgressView("Loading workflow…")
            }
            if endpoint.isReady || state != nil {
                AgentWorkflowRunTaskView(endpoint: endpoint, hostID: hostID, runID: runID, refresh: taskRefresh, definition: runDefinition, copyText: { clipboard.setString($0) })
                    .id("\(endpoint.id):\(hostID):\(runID)")
            }
            if let state {
                Section("Steps · current round") {
                    ForEach(state.nodes) { node in
                        stepRow(node, state: state)
                        if let call = node.invocation, state.summary.status == .paused, state.summary.isRestartRecovering != true {
                            let missingAcceptanceDecision = node.requiresAcceptanceDecision == true && call.acceptanceDecision == nil
                            if !missingAcceptanceDecision, backgroundResultIDs.contains(call.id) {
                                Button("Review saved background reply…") { reviewingBackgroundResult = call }
                                    .disabled(changing || !endpoint.isReady)
                                    .accessibilityIdentifier("workflow-review-background-\(call.id)")
                            }
                            if !missingAcceptanceDecision, latestReplyIDs.contains(call.id) {
                                Button("Review latest reply…") { reviewingLatestReply = call }
                                    .disabled(changing || !endpoint.isReady)
                                    .accessibilityIdentifier("workflow-review-latest-\(call.id)")
                            }
                            if node.requiresApproval != true, recoverableUncertainIDs.contains(call.id) {
                                Button("Mark for retry…") {
                                    confirmingRetryStep = .init(nodeName: node.name, invocation: call)
                                }
                                .disabled(changing || !endpoint.isReady)
                                .accessibilityIdentifier("workflow-mark-retry-\(call.id)")
                            }
                        }
                    }
                }
                Section("Handoff history") {
                    ForEach(history.reversed()) { invocation in
                        NavigationLink {
                            AgentWorkflowInvocationView(endpoint: endpoint, hostID: hostID, runID: runID, invocation: invocation, copyText: { clipboard.setString($0) })
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(state.nodes.first(where: { $0.id == invocation.nodeID })?.name ?? "Node")
                                Text("Round \(invocation.round) · \(invocation.status.title)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("workflow-history-\(invocation.id)-\(invocation.status.rawValue)")
                    }
                    if history.isEmpty {
                        Text("No tasks have been sent yet.").foregroundStyle(.secondary)
                    }
                }
                Section("Details") {
                    if let roomName = resolvedRoomName(for: state.summary) {
                        LabeledContent("Room", value: roomName)
                            .accessibilityIdentifier("workflow-run-room")
                    }
                    LabeledContent("Authorization expires", value: state.summary.authorizationExpiresAt.formatted(date: .abbreviated, time: .shortened))
                    if state.summary.status.isTerminal {
                        Button("Delete run", role: .destructive) { confirmingDelete = true }
                            .disabled(changing || !endpoint.isReady)
                    }
                }
                if let notification = state.notification {
                    WorkflowNotificationStatus(notification: notification, supportsRead: supportsNotificationRead, readError: notificationReadError)
                }
            }
            if let error, endpoint.isReady {
                Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(state?.summary.name ?? "Workflow")
        .toolbar {
            #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { inlineRoundLimitFocused = false }
                        .accessibilityIdentifier("workflow-inline-keyboard-done")
                }
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                if let state, !state.summary.status.isTerminal {
                    let isRecovering = state.summary.isRestartRecovering == true
                    let paused = state.summary.status == .paused && !isRecovering
                    let title = paused ? "Continue workflow" : "Pause workflow"
                    Button {
                        if paused {
                            requestContinueRun()
                        } else {
                            change(.pause(runID, expectedRevision: state.summary.revision))
                        }
                    } label: {
                        Label(title, symbol: paused ? .play : .pause).labelStyle(.iconOnly)
                    }
                    .disabled(changing || !endpoint.isReady || state.summary.requiresActionReview)
                    .help(title)
                    .accessibilityValue(isRecovering ? "Recovering" : state.summary.status.title)
                    .accessibilityIdentifier("workflow-run-control")
                    Button(role: .destructive) { confirmingEnd = true } label: {
                        Label("Stop workflow", symbol: .stopFill).labelStyle(.iconOnly)
                    }
                    .disabled(changing || !endpoint.isReady)
                    .help("End workflow")
                    .accessibilityIdentifier("workflow-run-stop")
                }
                Button {
                    taskRefresh += 1
                    Task { await refresh() }
                } label: { Label("Refresh", symbol: .arrowClockwise) }
                    .disabled(changing || !endpoint.isReady)
                    .accessibilityIdentifier("workflow-run-refresh")
            }
        }
        .refreshable {
            taskRefresh += 1
            await refresh()
        }
        .confirmationDialog("End this workflow?", isPresented: $confirmingEnd) {
            if let state, !state.summary.status.isTerminal {
                Button("End workflow", role: .destructive) { change(.end(runID, expectedRevision: state.summary.revision)) }
                    .disabled(changing || !endpoint.isReady)
                    .accessibilityIdentifier("workflow-confirm-end")
            }
        } message: {
            if (state?.summary.autoRecycleRoleCount ?? 0) > 0 {
                Text("No more tasks will be sent. Idle auto-recyclable Agent tabs will close without archiving; busy or manually used tabs and saved results will remain.")
            } else {
                Text("No more tasks will be sent. Agent tabs and saved results will remain.")
            }
        }
        .confirmationDialog("Delete this run and its handoff history?", isPresented: $confirmingDelete) {
            if let state {
                Button("Delete run", role: .destructive) { change(.deleteRun(runID, expectedRevision: state.summary.revision)) }
            }
        } message: { Text("The configuration and Agent tabs stay available.") }
        .confirmationDialog(
            "Mark \(confirmingRetryStep?.nodeName ?? "this step") for retry?",
            isPresented: Binding(get: { confirmingRetryStep != nil }, set: {
                if !$0 {
                    confirmingRetryStep = nil
                }
            })
        ) {
            if let state, let target = confirmingRetryStep {
                Button("Mark for retry", role: .destructive) {
                    confirmingRetryStep = nil
                    change(.retryUncertainStep(runID: runID, invocationID: target.invocation.id, expectedRevision: state.summary.revision))
                }
                .disabled(changing || !endpoint.isReady)
                .accessibilityIdentifier("workflow-confirm-mark-retry")
            }
        } message: {
            Text("The current attempt stays in handoff history as failed. Nothing is sent until you choose Continue, which retries failed steps without rerunning already succeeded steps.")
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
                    continueRun(
                        requestedRoundLimit: pendingInlineRoundLimit(for: state),
                        confirmedRetry: confirmation
                    )
                }
                .disabled(changing || !endpoint.isReady)
                .accessibilityIdentifier("workflow-confirm-continue-retry")
            }
        } message: {
            Text(pendingContinueRetry?.message ?? "Failed steps in this round will be retried. Already succeeded steps will not be rerun.")
        }
        .sheet(item: $reviewingAction, onDismiss: {
            navigation?.unregisterInternalSheet(approvalSheetID)
            navigation?.flushQueuedExternalNavigationIfClean()
        }) { review in
            let snapshot = review.snapshot
            if let id = snapshot.summary.pendingApprovalID, let approval = snapshot.approvals?[id] {
                AgentWorkflowApprovalView(endpoint: endpoint, hostID: hostID, summary: snapshot.summary, invocationID: id, approval: approval) { updated in
                    state = updated
                    taskRefresh += 1
                }
                .onAppear { navigation?.registerInternalSheet(approvalSheetID, route: endpoint.id, blocksAutoDismiss: true) }
            }
        }
        .sheet(item: $continuePrompt, onDismiss: {
            navigation?.unregisterInternalSheet(continueSheetID)
            navigation?.flushQueuedExternalNavigationIfClean()
        }) { prompt in
            AgentWorkflowContinueSheet(
                prompt: prompt,
                canSubmit: !changing && endpoint.isReady,
                submitting: changing,
                cancel: { continuePrompt = nil },
                confirm: { roundLimit, expiresAt in
                    continueRun(
                        fromPrompt: prompt,
                        requestedRoundLimit: roundLimit,
                        authorizationExpiresAt: expiresAt,
                        confirmedRetry: prompt.confirmedRetry
                    )
                }
            )
            .onAppear { navigation?.registerInternalSheet(continueSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .alert("Workflow control", isPresented: Binding(get: { controlNotice != nil }, set: {
            if !$0 {
                controlNotice = nil
            }
        })) {
            Button("OK") { controlNotice = nil }
                .accessibilityIdentifier("workflow-control-notice-ok")
        } message: { Text(controlNotice ?? "") }
        .sheet(isPresented: $showingRunAgain, onDismiss: {
            navigation?.flushQueuedExternalNavigationIfClean()
        }) {
            if let state, let navigation {
                AgentWorkflowStartView(
                    endpoint: endpoint,
                    hostID: hostID,
                    definitionID: state.summary.definitionID,
                    createAgent: createAgent,
                    initialInputOverride: runDefinition.wrappedValue?.initialInput,
                    sourceRunID: runID,
                    navigation: navigation,
                    openAgent: openAgent
                )
            }
        }
        .onChange(of: navigation?.internalSheetDismissToken(for: endpoint.id) ?? 0) { _, _ in
            showingRunAgain = false
            inspectedInvocation = nil
            reviewingAction = nil
            continuePrompt = nil
            reviewingBackgroundResult = nil
            reviewingLatestReply = nil
        }
        .sheet(item: $inspectedInvocation, onDismiss: {
            navigation?.unregisterInternalSheet(inspectedInvocationSheetID)
        }) { item in
            NavigationStack {
                AgentWorkflowInvocationView(endpoint: endpoint, hostID: hostID, runID: runID, invocation: item.invocation, initialPart: item.initialPart, copyText: { clipboard.setString($0) })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { inspectedInvocation = nil }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 520, idealWidth: 640, minHeight: 420, idealHeight: 560)
            #endif
            .onAppear { navigation?.registerInternalSheet(inspectedInvocationSheetID, route: endpoint.id, blocksAutoDismiss: false) }
        }
        .sheet(item: $reviewingBackgroundResult, onDismiss: {
            navigation?.unregisterInternalSheet(backgroundSheetID)
            navigation?.flushQueuedExternalNavigationIfClean()
        }) { invocation in
            NavigationStack {
                AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: invocation.id, accepted: { updated in
                    state = updated
                    backgroundResultIDs.removeAll { $0 == invocation.id }
                    recoverableUncertainIDs.removeAll { $0 == invocation.id }
                    latestReplyIDs.removeAll { $0 == invocation.id }
                    taskRefresh += 1
                    Task { await refresh() }
                })
            }
            .onAppear { navigation?.registerInternalSheet(backgroundSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .sheet(item: $reviewingLatestReply, onDismiss: {
            navigation?.unregisterInternalSheet(latestReplySheetID)
            navigation?.flushQueuedExternalNavigationIfClean()
        }) { invocation in
            NavigationStack {
                AgentWorkflowLatestReplyView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: invocation.id, accepted: { response in
                    if let updated = response.run {
                        state = updated
                    }
                    backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
                    recoverableUncertainIDs = response.recoverableUncertainInvocationIDs ?? []
                    latestReplyIDs = response.latestReplyInvocationIDs ?? []
                    taskRefresh += 1
                    Task { await refresh() }
                })
            }
            .onAppear { navigation?.registerInternalSheet(latestReplySheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .task(id: "\(endpoint.id):\(hostID):\(runID):\(scenePhase):\(isWorkflowWorkspaceVisible):\(endpoint.isReady)") {
            guard scenePhase == .active, isWorkflowWorkspaceVisible else { return }
            guard endpoint.isReady else { error = nil
                return
            }
            while !Task.isCancelled {
                await refresh()
                do { try await clock.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onAppear { detailVisible = true }
        .onDisappear {
            detailVisible = false
            navigation?.unregisterInternalSheet(approvalSheetID)
            navigation?.unregisterInternalSheet(continueSheetID)
            navigation?.unregisterInternalSheet(backgroundSheetID)
            navigation?.unregisterInternalSheet(latestReplySheetID)
            navigation?.unregisterInternalSheet(inspectedInvocationSheetID)
        }
        .task(id: notificationToRead?.target) {
            guard let event = notificationToRead else { return }
            await acknowledgeNotification(event.target)
        }
        .accessibilityIdentifier("workflow-run")
    }

    private func resolvedRoomName(for summary: AgentWorkflowRunSummary) -> String? {
        if let roomID = summary.roomID {
            return roomStore?.room(id: roomID)?.name ?? summary.roomName ?? "Room"
        }
        if let roomName = summary.roomName, !roomName.isEmpty {
            return roomName
        }
        return nil
    }

    @ViewBuilder
    private func statusSummarySection(_ state: AgentWorkflowRunState) -> some View {
        let appearance = statusAppearance(for: state)
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(state.progressTitle, symbol: appearance.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(appearance.color)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(appearance.color.opacity(0.14), in: .capsule)
                    if let roomName = resolvedRoomName(for: state.summary) {
                        HStack(spacing: 3) {
                            Symbols.folderFill.image
                                .font(.caption2)
                            Text(roomName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: .capsule)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("workflow-run-room-badge")
                    }
                    Text("Round \(state.summary.round) / \(state.summary.roundLimit)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !endpoint.isConnected {
                        Text("Offline")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if endpoint.isConnected, let retry = state.summary.automaticRetry {
                    AgentWorkflowRetryLabel(status: retry)
                }
                if let issue = state.summary.issue {
                    Text(issue)
                        .font(.callout)
                        .foregroundStyle(state.summary.isRestartRecovering == true ? Color.secondary : Color.orange)
                        .textSelection(.enabled)
                }
                if let recycles = state.autoRecycleOutcomes, !recycles.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(recycles) { item in
                            switch item.status {
                            case .skipped:
                                Label {
                                    Text("\(item.roleName): \(item.detail ?? "Kept open for manual handling.")")
                                        .font(.callout)
                                        .textSelection(.enabled)
                                } icon: {
                                    Symbols.exclamationmarkTriangle.image
                                }
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("workflow-auto-recycle-skipped-\(item.roleID)")
                            case .pending:
                                Label {
                                    Text("\(item.roleName): \(item.detail ?? "Waiting to close auto-created tab automatically…")")
                                        .font(.caption)
                                } icon: {
                                    Symbols.clockCircle.image
                                }
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("workflow-auto-recycle-pending-\(item.roleID)")
                            case .recycled:
                                Label {
                                    Text("\(item.roleName): \(item.detail ?? "Auto-created tab closed without archiving.")")
                                        .font(.caption)
                                } icon: {
                                    Symbols.checkmarkCircle.image
                                }
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("workflow-auto-recycle-recycled-\(item.roleID)")
                            }
                        }
                    }
                }
                if let approvalSummary = state.pendingApprovalSummary, state.summary.issue == nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(approvalSummary).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                            .accessibilityIdentifier("workflow-approval-notice")
                        if let instance = approvalInstance(in: state) {
                            Button("Open Agent tab") { openAgent(instance) }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                        }
                    }
                }
                if let finish = state.finishRequest {
                    Text("Completion requested: \(finish.reason)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let exit = state.loopExitRequest {
                    Text(state.hasExitedLoop == true ? "Loop approved: \(exit.reason)" : "Loop exit requested: \(exit.reason)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if state.summary.pendingApprovalID != nil {
                    Button("Review proposed action…") { reviewingAction = ApprovalReview(snapshot: state) }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(changing || !endpoint.isReady)
                        .accessibilityIdentifier("workflow-review-action")
                } else if state.summary.blockedApprovedAction == true {
                    Text("Check the approved action directly. It cannot be repeated in this run.")
                        .font(.callout).foregroundStyle(.orange)
                }
                if state.summary.status == .running, state.summary.awaitingStepCompletion == true {
                    let waiting = state.nodes.filter { $0.invocation?.awaitingStepCompletion == true }
                    ForEach(waiting) { node in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(node.name) stopped without completing the step. Reply in its Agent tab or send a completion reminder.")
                                .font(.callout).foregroundStyle(.orange)
                            HStack(spacing: 12) {
                                if let instance = node.instance {
                                    Button("Open Agent tab") { openAgent(instance) }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.orange)
                                        .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                                }
                                if let invocation = node.invocation {
                                    Button("Remind to complete step") {
                                        change(.remindStep(runID: runID, invocationID: invocation.id, expectedRevision: state.summary.revision))
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(changing || !endpoint.isReady)
                                    .accessibilityIdentifier("workflow-remind-step-\(invocation.id)")
                                }
                            }
                        }
                    }
                }
                if [.running, .finishing].contains(state.summary.status), state.summary.stalledStep == true {
                    let stalled = state.nodes.filter {
                        $0.invocation?.status == .running && $0.invocation?.stalledSince != nil && $0.invocation?.awaitingStepCompletion == false
                    }
                    ForEach(stalled) { node in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(node.invocation?.stallReason ?? "\(node.name) has shown no recent progress. Check its Agent tab or send a progress check-in.")
                                .font(.callout).foregroundStyle(.orange)
                            HStack(spacing: 12) {
                                if let instance = node.instance {
                                    Button("Open Agent tab") { openAgent(instance) }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.orange)
                                        .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                                }
                                if let invocation = node.invocation, canCheckProgress(node: node, invocation: invocation, in: state) {
                                    Button("Check progress") {
                                        change(.checkInStep(runID: runID, invocationID: invocation.id, expectedRevision: state.summary.revision))
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(changing || !endpoint.isReady)
                                    .accessibilityIdentifier("workflow-check-in-step-\(invocation.id)")
                                }
                                if
                                    let invocation = node.invocation,
                                    invocation.waitingForBackgroundWork == true,
                                    node.requiresApproval != true,
                                    !(node.requiresAcceptanceDecision == true && invocation.acceptanceDecision == nil) {
                                    Button("Pause & review saved reply…") {
                                        pauseAndReviewBackground(invocation: invocation, expectedRevision: state.summary.revision)
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(changing || !endpoint.isReady)
                                    .accessibilityIdentifier("workflow-pause-review-background-\(invocation.id)")
                                }
                            }
                        }
                    }
                }
                if [.running, .finishing].contains(state.summary.status), state.summary.waitingForBackgroundWork == true {
                    let backgroundWaiting = state.nodes.filter {
                        $0.invocation?.status == .running
                            && $0.invocation?.waitingForBackgroundWork == true
                            && $0.invocation?.awaitingStepCompletion == false
                            && $0.invocation?.stalledSince == nil
                    }
                    ForEach(backgroundWaiting) { node in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(node.name) already sent a reply, but is waiting on unfinished background work before handoff. Pause to review the saved reply if a background task is stuck.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("workflow-background-wait-notice-\(node.id)")
                            HStack(spacing: 12) {
                                if let instance = node.instance {
                                    Button("Open Agent tab") { openAgent(instance) }
                                        .buttonStyle(.bordered)
                                        .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                                }
                                if
                                    let invocation = node.invocation,
                                    node.requiresApproval != true,
                                    !(node.requiresAcceptanceDecision == true && invocation.acceptanceDecision == nil) {
                                    Button("Pause & review saved reply…") {
                                        pauseAndReviewBackground(invocation: invocation, expectedRevision: state.summary.revision)
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(changing || !endpoint.isReady)
                                    .accessibilityIdentifier("workflow-pause-review-background-\(invocation.id)")
                                }
                            }
                        }
                    }
                }
                if !state.summary.status.isTerminal {
                    let isRecovering = state.summary.isRestartRecovering == true
                    if state.summary.status == .paused, !isRecovering, !state.summary.requiresActionReview, state.summary.isLooping {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Maximum rounds").font(.caption).foregroundStyle(.secondary)
                                TextField(
                                    "",
                                    text: inlineRoundLimitBinding(for: state),
                                    prompt: Text("\(state.summary.roundLimit)")
                                )
                                .labelsHidden()
                                .frame(maxWidth: 80)
                                .focused($inlineRoundLimitFocused)
                                #if os(iOS)
                                    .keyboardType(.numberPad)
                                #endif
                                    .accessibilityLabel("Maximum rounds")
                                    .accessibilityIdentifier("workflow-inline-round-limit-field")
                            }
                            if let inlineError = inlineRoundLimitError(for: state) {
                                Text(inlineError)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .accessibilityIdentifier("workflow-inline-round-limit-error")
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        if state.summary.status == .paused, !isRecovering {
                            if !state.summary.requiresActionReview {
                                Button(state.summary.authorizationExpiresAt <= now() ? "Renew & continue…" : "Continue", action: requestContinueRun)
                                    .buttonStyle(.borderedProminent)
                                    .accessibilityIdentifier("workflow-run-continue")
                            }
                        } else {
                            Button("Pause workflow") { change(.pause(runID, expectedRevision: state.summary.revision)) }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("workflow-pause")
                        }
                        Button("End workflow", role: .destructive) { confirmingEnd = true }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("workflow-end")
                    }
                    .disabled(changing || !endpoint.isReady)
                } else if navigation != nil {
                    HStack(spacing: 12) {
                        Button { showingRunAgain = true } label: {
                            Label("Run again…", symbol: .arrowClockwise)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(changing || !endpoint.isConnected)
                        .accessibilityIdentifier("workflow-run-again")
                    }
                }
            }
            .padding(.vertical, 4)
        } footer: {
            if !state.summary.status.isTerminal {
                Text("You can use the Agent terminals at any time. Pausing stops new task deliveries; ending keeps Agent tabs and saved results open.")
            } else if !endpoint.isConnected {
                Text("Host offline · showing the last received state")
            }
        }
    }

    private func approvalInstance(in state: AgentWorkflowRunState) -> AgentWorkflowInstance? {
        guard let notification = state.notification else { return nil }
        if let invocationID = notification.invocationID, let instance = state.nodes.first(where: { $0.invocation?.id == invocationID })?.instance {
            return instance
        }
        if let agentID = notification.agentID {
            return state.nodes.first(where: { $0.instance?.agentID == agentID })?.instance
        }
        return nil
    }

    private func statusAppearance(for state: AgentWorkflowRunState) -> (symbol: Symbols, color: Color) {
        if state.summary.isRestartRecovering == true {
            return (.arrowClockwise, .blue)
        }
        if state.summary.pendingApprovalID != nil {
            return (.shield, .orange)
        }
        if state.hasPendingApprovalNotification {
            return (.exclamationmarkCircleFill, .orange)
        }
        if state.summary.status == .running, state.summary.awaitingStepCompletion == true {
            return (.bubbleLeftAndExclamationmarkBubbleRight, .orange)
        }
        if [.running, .finishing].contains(state.summary.status), state.summary.stalledStep == true {
            return (.exclamationmarkTriangle, .orange)
        }
        if [.running, .finishing].contains(state.summary.status), state.summary.waitingForBackgroundWork == true {
            return (.hourglass, .blue)
        }
        switch state.summary.status {
        case .running: return (.playFill, .blue)
        case .paused: return (.pauseCircleFill, .orange)
        case .finishing: return (.hourglass, .blue)
        case .completed: return (.checkmarkCircleFill, .green)
        case .ended: return (.stopCircleFill, .secondary)
        }
    }

    private func handleDiagramStepSelection(_ stepID: UUID, in state: AgentWorkflowRunState) {
        selectedDiagramStepID = stepID
        if let latest = latestInvocation(for: stepID, in: state) {
            inspectedInvocation = InspectedInvocation(
                invocation: latest,
                initialPart: latest.status == .succeeded ? .result : .input
            )
        } else if let node = state.nodes.first(where: { $0.id == stepID }), let instance = node.instance, endpoint.isConnected, instance.readiness != .unavailable {
            openAgent(instance)
        }
    }

    private func latestInvocation(for nodeID: UUID, in state: AgentWorkflowRunState) -> AgentWorkflowInvocationSummary? {
        if let current = state.nodes.first(where: { $0.id == nodeID })?.invocation {
            return current
        }
        return history.filter { $0.nodeID == nodeID }.max { ($0.completedAt ?? $0.createdAt) < ($1.completedAt ?? $1.createdAt) }
    }

    @ViewBuilder
    private func stepRow(_ node: AgentWorkflowRunState.Node, state: AgentWorkflowRunState) -> some View {
        let invocation = latestInvocation(for: node.id, in: state)
        if let instance = node.instance {
            HStack(spacing: 8) {
                Button { openAgent(instance) } label: { nodeLabel(node, state: state) }
                    .buttonStyle(.plain)
                    .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                    .accessibilityIdentifier("workflow-open-agent-\(node.id)")
                if
                    let invocation,
                    canCheckProgress(node: node, invocation: invocation, in: state),
                    invocation.stalledSince == nil,
                    instance.readiness != .unavailable {
                    Button {
                        change(.checkInStep(runID: runID, invocationID: invocation.id, expectedRevision: state.summary.revision))
                    } label: {
                        Label("Check progress", symbol: .clockCircle)
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(changing || !endpoint.isReady)
                    .help("Send a progress check-in to this Agent")
                    .accessibilityIdentifier("workflow-row-check-in-\(invocation.id)")
                }
                if let invocation {
                    Button {
                        inspectedInvocation = InspectedInvocation(
                            invocation: invocation,
                            initialPart: invocation.status == .succeeded ? .result : .input
                        )
                    } label: {
                        Label(invocation.status == .succeeded ? "Output" : "Input", symbol: .docTextFill)
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!endpoint.isReady)
                    .help(invocation.status == .succeeded ? "View step output" : "View step input")
                    .accessibilityIdentifier("workflow-step-invocation-\(node.id)")
                }
            }
        } else if let invocation, invocation.status == .succeeded {
            NavigationLink {
                AgentWorkflowInvocationView(endpoint: endpoint, hostID: hostID, runID: runID, invocation: invocation, initialPart: .result, copyText: { clipboard.setString($0) })
            } label: { nodeLabel(node, state: state) }
        } else {
            nodeLabel(node, state: state)
        }
    }

    private func nodeLabel(_ node: AgentWorkflowRunState.Node, state: AgentWorkflowRunState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(node.name, symbol: node.kind.stepSymbol).font(.headline)
                Spacer()
                Text(nodeStatus(node, state: state))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let instance = node.instance {
                HStack(spacing: 6) {
                    Text(instance.displayName).font(.caption).foregroundStyle(.secondary)
                    if let hostName = state.hostNamesByHostID?[instance.hostID] {
                        HStack(spacing: 3) {
                            Symbols.laptopcomputer.image
                                .font(.caption2)
                            Text(hostName)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                    }
                }
            } else if let autoCreate = node.autoCreateSummary {
                Label(autoCreate, symbol: .sparkles).font(.caption).foregroundStyle(.blue)
            } else if node.kind == .approval, let id = node.invocation?.id, let approval = state.approvals?[id] {
                if let decision = approval.approved, let date = approval.decidedAt {
                    Text("\(decision ? "Approved once" : "Rejected") · \(approval.decidedBy ?? "Operator") · \(date.formatted()) · \(approval.target.displayName)")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(node.invocation?.status == .cancelled ? "Cancelled" : "Waiting for human approval")
                }
            } else if node.kind != .agent {
                Text(node.kind.stepTitle).font(.caption).foregroundStyle(.secondary)
            }
            if let selection = node.modelSelection {
                Text(selection.model + (selection.effort.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !node.isSkipped, node.invocation == nil, !state.summary.status.isTerminal, !node.upstreamIDs.isEmpty {
                let names = state.nodes.filter { node.upstreamIDs.contains($0.id) }.map(\.name)
                Text("Waiting for: \(names.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
            }
            if let invocation = node.invocation, state.summary.status == .running, invocation.status == .running, !invocation.awaitingStepCompletion, let count = invocation.checkInCount, count > 0 {
                Text(invocation.checkInPending == true ? "Checking progress (\(count))…" : "Progress check-ins: \(count)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let issue = node.invocation?.issue {
                Text(issue).foregroundStyle(.orange)
            }
            if node.kind == .agent, node.invocation?.operatorConfirmedAt != nil {
                Text("Reply confirmed by operator").font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("workflow-operator-confirmed-row")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func nodeStatus(_ node: AgentWorkflowRunState.Node, state: AgentWorkflowRunState) -> String {
        AgentWorkflowDiagram.statusTitle(node, in: state)
    }

    private var runDefinition: Binding<AgentWorkflowDefinition?> {
        Binding(get: { loadedDefinition?.runID == runID ? loadedDefinition?.value : nil }, set: { value in
            loadedDefinition = value.map { (runID, $0) }
        })
    }

    private var latestOutput: AgentWorkflowInvocationSummary? {
        history.filter { $0.status == .succeeded && state?.approvals?[$0.id] == nil }.max {
            ($0.completedAt ?? $0.createdAt) < ($1.completedAt ?? $1.createdAt)
        }
    }

    private func refresh() async {
        guard !changing, continuePrompt == nil, endpoint.isReady else { return }
        do {
            let previousRevision = state?.summary.revision
            async let runTask = endpoint.request(.run(runID), hostID: hostID)
            async let invocationsTask = endpoint.invocations(runID: runID, hostID: hostID)
            let response = try await runTask
            guard var updated = response.run else { throw AgentWorkflowError("The Host did not return this workflow.") }
            try Task.checkCancellation()
            guard !changing, continuePrompt == nil, updated.summary.revision >= (state?.summary.revision ?? 0) else { return }
            let hadState = state != nil
            supportsNotificationRead = response.supportsNotificationRead == true
            backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
            recoverableUncertainIDs = response.recoverableUncertainInvocationIDs ?? []
            latestReplyIDs = response.latestReplyInvocationIDs ?? []
            if let seen = state?.notification, seen.viewedAt != nil, seen.target == updated.notification?.target {
                updated.notification?.viewedAt = seen.viewedAt
            }
            state = updated
            if updated.summary.status == .completed {
                viewedCompletion = true
            }
            syncInlineRoundLimit(with: updated, force: !hadState || updated.summary.status != .paused)
            var invocations = try await invocationsTask
            try Task.checkCancellation()
            guard !changing, continuePrompt == nil, updated.summary.revision >= (state?.summary.revision ?? 0) else { return }
            let invocationsByID = Dictionary(invocations.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let historyMayLagRun = (previousRevision != nil && updated.summary.revision != previousRevision)
                || updated.nodes.contains { node in
                    guard let latest = node.invocation else { return false }
                    return invocationsByID[latest.id] != latest
                }
            if historyMayLagRun {
                invocations = try await endpoint.invocations(runID: runID, hostID: hostID)
            }
            try Task.checkCancellation()
            guard !changing, continuePrompt == nil, updated.summary.revision >= (state?.summary.revision ?? 0) else { return }
            history = invocations
            error = nil
        } catch is CancellationError {
            // Leaving this screen cancels its polling task.
        } catch {
            if !Task.isCancelled, endpoint.isReady {
                self.error = error.localizedDescription
            }
        }
    }

    private func inlineRoundLimitBinding(for state: AgentWorkflowRunState) -> Binding<String> {
        Binding(
            get: { roundLimitText },
            set: { newValue in
                roundLimitText = newValue
                hasEditedInlineRoundLimit = (newValue != String(state.summary.roundLimit))
            }
        )
    }

    private func inlineRoundLimitError(for state: AgentWorkflowRunState) -> String? {
        guard state.summary.status == .paused, state.summary.isLooping, hasEditedInlineRoundLimit else { return nil }
        return AgentWorkflowRoundLimitInput.validate(roundLimitText, minimum: state.summary.roundLimit)
            .errorMessage(requiresIncrease: false)
    }

    private func pendingInlineRoundLimit(for state: AgentWorkflowRunState?) -> Int? {
        guard let state, state.summary.isLooping, hasEditedInlineRoundLimit else { return nil }
        guard let parsed = AgentWorkflowRoundLimitInput.validate(roundLimitText, minimum: state.summary.roundLimit).value else {
            return nil
        }
        return parsed == state.summary.roundLimit ? nil : parsed
    }

    private func syncInlineRoundLimit(with updated: AgentWorkflowRunState, force: Bool) {
        let serverText = String(updated.summary.roundLimit)
        if force || !hasEditedInlineRoundLimit || roundLimitText == serverText {
            roundLimitText = serverText
            hasEditedInlineRoundLimit = false
        }
    }

    private func applyRunResponse(_ response: AgentWorkflowResponse, forceSyncRoundLimit: Bool) {
        if let updated = response.run {
            state = updated
            syncInlineRoundLimit(with: updated, force: forceSyncRoundLimit || updated.summary.status != .paused)
        }
        backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
        recoverableUncertainIDs = response.recoverableUncertainInvocationIDs ?? []
        latestReplyIDs = response.latestReplyInvocationIDs ?? []
    }

    private var notificationToRead: AgentWorkflowNotification? {
        guard
            detailVisible, isWorkflowWorkspaceVisible, scenePhase == .active, endpoint.isReady, supportsNotificationRead,
            let event = state?.notification, event.viewedAt == nil,
            event.target.hostID == hostID, event.target.runID == runID,
            event.approvalRequestID == nil, event.action == nil else { return nil }
        return event
    }

    private func acknowledgeNotification(_ target: AgentWorkflowNotificationTarget) async {
        notificationReadError = nil
        while !Task.isCancelled {
            do {
                let response = try await endpoint.request(.acknowledgeNotification(runID: target.runID, eventID: target.eventID), hostID: target.hostID)
                try Task.checkCancellation()
                guard let event = response.run?.notification, event.target == target, event.viewedAt != nil else { return }
                if state?.notification?.target == target {
                    state?.notification = event
                }
                notificationReadError = nil
                return
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                notificationReadError = "Could not confirm this notification was viewed. Retrying: \(error.localizedDescription)"
            }
            do { try await clock.sleep(for: .seconds(3)) } catch { return }
        }
    }

    private func requestContinueRun() {
        guard let state, !changing, state.summary.status == .paused else { return }
        inlineRoundLimitFocused = false
        if !state.requiresRoundLimitIncreaseToContinue, let inlineError = inlineRoundLimitError(for: state) {
            controlNotice = inlineError
            return
        }
        if backgroundResultIDs.isEmpty, let confirmation = state.retryConfirmation(hostID: hostID) {
            pendingContinueRetry = confirmation
            return
        }
        continueRun(requestedRoundLimit: pendingInlineRoundLimit(for: state))
    }

    private func continueRun(
        fromPrompt: AgentWorkflowContinuePrompt? = nil,
        requestedRoundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil
    ) {
        guard let state, !changing else { return }
        guard state.summary.status == .paused else { return }
        changing = true
        let pinnedRevision = fromPrompt?.expectedRevision ?? (state.requiresRoundLimitIncreaseToContinue ? state.summary.revision : nil)
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.continueWorkflow(
                    runID: runID,
                    hostID: hostID,
                    expectedRevision: pinnedRevision,
                    roundLimit: requestedRoundLimit,
                    authorizationExpiresAt: authorizationExpiresAt,
                    confirmedRetry: confirmedRetry,
                    now: { now() }
                )
                try Task.checkCancellation()
                let resumed = response.run?.summary.status != .paused
                applyRunResponse(response, forceSyncRoundLimit: resumed)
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
                            keptRoundLimit: requestedRoundLimit
                        )
                    } else if let pinnedRevision, updated.summary.revision != pinnedRevision {
                        continuePrompt = nil
                        syncInlineRoundLimit(with: updated, force: true)
                        controlNotice = AgentWorkflowEndpoint.staleContinueMessage(for: updated)
                    } else if fromPrompt != nil {
                        continuePrompt = nil
                        syncInlineRoundLimit(with: updated, force: true)
                        controlNotice = AgentWorkflowEndpoint.staleContinueMessage(for: updated)
                    } else if updated.summary.requiresActionReview {
                        controlNotice = "Review the protected action before continuing."
                    } else if let freshRetry = updated.retryConfirmation(hostID: hostID), freshRetry != confirmedRetry {
                        pendingContinueRetry = freshRetry
                    } else if
                        let prompt = AgentWorkflowContinuePrompt.make(
                            from: updated,
                            hostID: hostID,
                            requestedRoundLimit: requestedRoundLimit,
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
                    applyRunResponse(latest, forceSyncRoundLimit: false)
                    if
                        let activePrompt = fromPrompt,
                        let latestRun = latest.run,
                        let updatedPrompt = activePrompt.afterAuthorizationRenewed(
                            latestRun,
                            keptRoundLimit: requestedRoundLimit,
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
                            controlNotice = continueError.localizedDescription
                        }
                    }
                case let .workflowChanged(latest, message):
                    applyRunResponse(latest, forceSyncRoundLimit: true)
                    continuePrompt = nil
                    controlNotice = message
                case let .resumeFailed(latest, message):
                    if let latest {
                        applyRunResponse(latest, forceSyncRoundLimit: false)
                    }
                    if let activePrompt = fromPrompt {
                        continuePrompt = activePrompt.withError(message, keptRoundLimit: requestedRoundLimit)
                    } else {
                        controlNotice = message
                    }
                }
            } catch {
                if !Task.isCancelled {
                    if let activePrompt = fromPrompt {
                        continuePrompt = activePrompt.withError(error.localizedDescription, keptRoundLimit: requestedRoundLimit)
                    } else {
                        controlNotice = error.localizedDescription
                    }
                }
            }
        }
    }

    private func canCheckProgress(
        node: AgentWorkflowRunState.Node,
        invocation: AgentWorkflowInvocationSummary,
        in state: AgentWorkflowRunState
    ) -> Bool {
        state.summary.status == .running
            && invocation.status == .running
            && !invocation.awaitingStepCompletion
            && node.requiresApproval != true
            && invocation.completionRequested != true
            && invocation.acceptanceDecision == nil
            && state.finishRequest?.invocationID != invocation.id
            && state.loopExitRequest?.invocationID != invocation.id
    }

    private func pauseAndReviewBackground(invocation: AgentWorkflowInvocationSummary, expectedRevision: Int) {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.request(.pause(runID, expectedRevision: expectedRevision), hostID: hostID)
                if let updated = response.run {
                    state = updated
                }
                backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
                recoverableUncertainIDs = response.recoverableUncertainInvocationIDs ?? []
                latestReplyIDs = response.latestReplyInvocationIDs ?? []
                error = nil
                if backgroundResultIDs.contains(invocation.id) {
                    reviewingBackgroundResult = response.run?.nodes.compactMap(\.invocation).first(where: { $0.id == invocation.id }) ?? invocation
                } else {
                    controlNotice = "Workflow paused. This step's saved background reply is not ready to review yet; wait for the Agent to become idle and refresh."
                }
            } catch {
                if !Task.isCancelled {
                    controlNotice = error.localizedDescription
                }
            }
        }
    }

    private func change(_ operation: ManageAgentWorkflows.Operation) {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.request(operation, hostID: hostID)
                applyRunResponse(response, forceSyncRoundLimit: false)
                if case .deleteRun = operation {
                    if let onDeleted {
                        onDeleted()
                    } else {
                        dismiss()
                    }
                }
                error = nil
            } catch {
                if !Task.isCancelled {
                    controlNotice = error.localizedDescription
                }
            }
        }
    }
}

@MainActor
private struct AgentWorkflowRunTaskView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let refresh: Int
    @Binding var definition: AgentWorkflowDefinition?
    let copyText: (String) -> Void
    @State private var attachments: [AgentWorkflowAttachment]?
    @State private var error: String?
    @State private var retry = 0
    @State private var expanded = false
    @State private var copied = false

    private var input: AgentWorkflowInput? {
        definition?.initialInput
    }

    private var isLongTask: Bool {
        guard let text = input?.text else { return false }
        return text.count > 240 || text.components(separatedBy: "\n").count > 4
    }

    var body: some View {
        Section {
            if let input {
                if !input.text.isEmpty {
                    Text(verbatim: input.text)
                        .textSelection(.enabled)
                        .lineLimit(expanded || !isLongTask ? nil : 4)
                        .accessibilityIdentifier("workflow-run-initial-task")
                    if isLongTask {
                        Button(expanded ? "Show less" : "Show full task") { expanded.toggle() }
                            .font(.caption)
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("workflow-run-task-toggle")
                    }
                } else if input.attachmentIDs.isEmpty {
                    Text("No initial task was provided for this run.").foregroundStyle(.secondary)
                }
                if let attachments {
                    ForEach(attachments) { attachment in
                        #if os(macOS)
                            if ["image/png", "image/jpeg"].contains(attachment.mediaType) {
                                AgentWorkflowAttachmentPreview(attachment: attachment, endpoint: endpoint, hostID: hostID)
                            } else {
                                AgentWorkflowAttachmentLabel(attachment: attachment)
                            }
                        #else
                            AgentWorkflowAttachmentLabel(attachment: attachment)
                        #endif
                    }
                } else if !input.attachmentIDs.isEmpty, error == nil, endpoint.isReady {
                    ProgressView("Loading attachments…")
                }
            }
            if let error, endpoint.isReady {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
                Button("Retry loading initial task") { retry += 1 }
                    .disabled(!endpoint.isReady)
                    .accessibilityIdentifier("workflow-run-retry-task")
            } else if input == nil, endpoint.isReady {
                ProgressView("Loading initial task…")
            }
        } header: {
            HStack {
                Text("Initial task")
                Spacer()
                if let text = input?.text, !text.isEmpty {
                    Button {
                        copyText(text)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", symbol: copied ? .checkmark : .docOnClipboard)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("workflow-run-copy-task")
                }
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                copied = false
            }
        }
        .task(id: "\(endpoint.isReady):\(refresh):\(retry)") {
            error = nil
            guard endpoint.isReady, input == nil || attachments == nil else { return }
            do {
                if input == nil {
                    let response = try await endpoint.request(.runDefinition(runID), hostID: hostID)
                    guard let definition = response.definition else {
                        throw AgentWorkflowError("The Host did not return this run's initial task.")
                    }
                    try Task.checkCancellation()
                    self.definition = definition
                }
                if let input {
                    let files = try await endpoint.attachments(input.attachmentIDs, hostID: hostID)
                    try Task.checkCancellation()
                    attachments = files
                }
            } catch is CancellationError {
                // Leaving the run or reconnecting cancels the old read.
            } catch {
                if !Task.isCancelled, endpoint.isReady {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

@MainActor
private struct AgentWorkflowInvocationView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let invocation: AgentWorkflowInvocationSummary
    let copyText: (String) -> Void
    @State private var part: ManageAgentWorkflows.TextPart = .input
    @State private var text: String?
    @State private var attachments: [AgentWorkflowAttachment] = []
    @State private var error: String?
    @State private var copied = false

    init(endpoint: AgentWorkflowEndpoint, hostID: UUID, runID: UUID, invocation: AgentWorkflowInvocationSummary, initialPart: ManageAgentWorkflows.TextPart = .input, copyText: @escaping (String) -> Void) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.runID = runID
        self.invocation = invocation
        self.copyText = copyText
        self._part = State(initialValue: initialPart)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Content", selection: $part) {
                        Text("Input").tag(ManageAgentWorkflows.TextPart.input)
                        if invocation.status == .succeeded {
                            Text("Output").tag(ManageAgentWorkflows.TextPart.result)
                        }
                    }
                    .pickerStyle(.segmented)
                    if let text, !text.isEmpty {
                        Button {
                            copyText(text)
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy", symbol: copied ? .checkmark : .docOnClipboard)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                if !attachments.isEmpty {
                    Text("Attachments").font(.headline)
                    ForEach(attachments) { AgentWorkflowAttachmentLabel(attachment: $0) }
                    Divider()
                }
                if part == .result, invocation.operatorConfirmedAt != nil {
                    Text("Reply confirmed by operator; native Stop completion was not verified.")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("workflow-operator-confirmed-notice")
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                } else if let text {
                    Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ProgressView("Loading…")
                }
            }
            .padding()
        }
        .navigationTitle("Round \(invocation.round)")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                copied = false
            }
        }
        .task(id: part) {
            text = nil
            attachments = []
            error = nil
            do {
                let value = try await endpoint.text(runID: runID, invocationID: invocation.id, part: part, hostID: hostID)
                let files = try await endpoint.attachments(part == .input ? invocation.inputAttachmentIDs : invocation.resultAttachmentIDs, hostID: hostID)
                try Task.checkCancellation()
                text = value
                attachments = files
            } catch is CancellationError {
                // Switching content cancels the old read.
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

extension AgentWorkflowInvocationStatus {
    var title: String {
        switch self {
        case .pending: "Preparing"
        case .writing: "Submitting"
        case .awaitingAcceptance: "Waiting for receipt"
        case .running: "Working"
        case .succeeded: "Completed"
        case .failed: "Failed"
        case .uncertain: "Needs verification"
        case .cancelled: "Cancelled"
        }
    }
}

@MainActor
private struct WorkflowNotificationStatus: View {
    let notification: AgentWorkflowNotification
    let supportsRead: Bool
    let readError: String?

    var body: some View {
        Section {
            Text(notification.title)
            if notification.viewedAt != nil {
                Text("Viewed").foregroundStyle(.secondary)
                    .accessibilityIdentifier("workflow-notification-viewed")
            } else if !supportsRead, notification.approvalRequestID == nil, notification.action == nil {
                Text("Update the Host to synchronize viewed notifications.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let readError {
                Text(readError).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("workflow-notification-read-error")
            }
            if notification.deliveries == nil {
                Text(pendingStatus).foregroundStyle(.secondary)
            }
            ForEach(notification.deliveries ?? [], id: \.destination) { delivery in
                VStack(alignment: .leading, spacing: 4) {
                    Text(notificationDestination(delivery.destination))
                    Text(delivery.submittedAt == nil ? pendingStatus : "Submitted")
                        .font(.caption).foregroundStyle(.secondary)
                    if let issue = delivery.error {
                        Text(issue).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        } header: { Text("Notification delivery history") } footer: {
            Text("Delivery records remain after viewing; they are not unread reminders. Submitted confirms a local request or Relay send, not display on another device. Viewing does not resume the workflow or resolve questions and approvals.")
        }
    }

    private var pendingStatus: String {
        notification.viewedAt == nil ? "Pending · will retry" : "Not sent · already viewed"
    }

    private func notificationDestination(_ destination: String) -> String {
        if destination == "local" {
            return "Host Mac"
        }
        let parts = destination.split(separator: ":", maxSplits: 1)
        let channel = parts.first == "live" ? "Mac Viewer" : "APNs"
        return "\(channel) · \(parts.last?.prefix(8) ?? "")"
    }
}
