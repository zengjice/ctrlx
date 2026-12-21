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

    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let openAgent: (AgentWorkflowInstance) -> Void
    @AppStorage private var viewedCompletion: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var state: AgentWorkflowRunState?
    @State private var loadedDefinition: (runID: UUID, value: AgentWorkflowDefinition)?
    @State private var history: [AgentWorkflowInvocationSummary] = []
    @State private var error: String?
    @State private var changing = false
    @State private var reviewingAction: ApprovalReview?
    @State private var confirmingEnd = false
    @State private var confirmingDelete = false
    @State private var renewingAuthorization = false
    @State private var roundLimit = 1
    @State private var taskRefresh = 0
    @State private var detailVisible = false
    @State private var supportsNotificationRead = false
    @State private var backgroundResultIDs: [UUID] = []
    @State private var reviewingBackgroundResult: AgentWorkflowInvocationSummary?
    @State private var notificationReadError: String?
    @Dependency(\.continuousClock) private var clock

    init(endpoint: AgentWorkflowEndpoint, hostID: UUID, runID: UUID, openAgent: @escaping (AgentWorkflowInstance) -> Void) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.runID = runID
        self.openAgent = openAgent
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
            if endpoint.isReady || state != nil {
                AgentWorkflowRunTaskView(endpoint: endpoint, hostID: hostID, runID: runID, refresh: taskRefresh, definition: runDefinition)
                    .id("\(endpoint.id):\(hostID):\(runID)")
            }
            if let state {
                if state.summary.pendingApprovalID != nil {
                    Section("Human approval required") {
                        Button("Review proposed action…") { reviewingAction = ApprovalReview(snapshot: state) }
                            .disabled(changing || !endpoint.isReady)
                            .accessibilityIdentifier("workflow-review-action")
                    }
                } else if state.summary.blockedApprovedAction == true {
                    Text("Check the approved action directly. It cannot be repeated in this run.").foregroundStyle(.orange)
                }
                if state.summary.status == .running, state.summary.awaitingStepCompletion == true {
                    let waiting = state.nodes.filter { $0.invocation?.awaitingStepCompletion == true }
                    if !waiting.isEmpty {
                        Section("Waiting for reply or completion") {
                            ForEach(waiting) { node in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(node.name) stopped without completing the step. Reply in its Agent tab or send a completion reminder.")
                                        .font(.callout).foregroundStyle(.orange)
                                    HStack(spacing: 12) {
                                        if let instance = node.instance {
                                            Button("Open Agent tab") { openAgent(instance) }
                                                .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                                        }
                                        if let invocation = node.invocation {
                                            Button("Remind to complete step") {
                                                change(.remindStep(runID: runID, invocationID: invocation.id, expectedRevision: state.summary.revision))
                                            }
                                            .disabled(changing || !endpoint.isReady)
                                            .accessibilityIdentifier("workflow-remind-step-\(invocation.id)")
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }
                if let output = latestOutput {
                    AgentWorkflowRunOutputView(
                        endpoint: endpoint, hostID: hostID, runID: runID, invocation: output,
                        nodeName: state.nodes.first(where: { $0.id == output.nodeID })?.name ?? "Node", refresh: taskRefresh
                    )
                    .id("\(endpoint.id):\(hostID):\(runID):\(output.id)")
                }
                Section {
                    LabeledContent("Status", value: state.summary.status.title)
                    if endpoint.isConnected, let retry = state.summary.automaticRetry {
                        AgentWorkflowRetryLabel(status: retry)
                    }
                    LabeledContent("Round", value: "\(state.summary.round) / \(state.summary.roundLimit)")
                    LabeledContent("Authorization expires", value: state.summary.authorizationExpiresAt.formatted(date: .abbreviated, time: .shortened))
                    if let issue = state.summary.issue {
                        Text(issue).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if let finish = state.finishRequest {
                        Text("Completion requested: \(finish.reason)").textSelection(.enabled)
                    }
                    if let exit = state.loopExitRequest {
                        Text(state.hasExitedLoop == true ? "Loop approved: \(exit.reason)" : "Loop exit requested: \(exit.reason)")
                            .textSelection(.enabled)
                    }
                    if !endpoint.isConnected {
                        Text("Host offline · showing the last received state").foregroundStyle(.secondary)
                    }
                }
                if let definition = runDefinition.wrappedValue {
                    Section("Workflow map") { AgentWorkflowDiagram(definition: definition, state: state) }
                }
                if let notification = state.notification {
                    WorkflowNotificationStatus(notification: notification, supportsRead: supportsNotificationRead, readError: notificationReadError)
                }
                Section("Steps · current round") {
                    ForEach(state.nodes) { node in
                        if let instance = node.instance {
                            Button { openAgent(instance) } label: { nodeLabel(node, state: state) }
                                .buttonStyle(.plain)
                                .disabled(!endpoint.isConnected || instance.readiness == .unavailable)
                                .accessibilityIdentifier("workflow-open-agent-\(node.id)")
                        } else if let invocation = node.invocation, invocation.status == .succeeded {
                            NavigationLink {
                                AgentWorkflowInvocationView(endpoint: endpoint, hostID: hostID, runID: runID, invocation: invocation, initialPart: .result)
                            } label: { nodeLabel(node, state: state) }
                        } else {
                            nodeLabel(node, state: state)
                        }
                        if let call = node.invocation, state.summary.status == .paused, backgroundResultIDs.contains(call.id) {
                            Button("Review saved background reply…") { reviewingBackgroundResult = call }
                                .disabled(changing || !endpoint.isReady)
                                .accessibilityIdentifier("workflow-review-background-\(call.id)")
                        }
                    }
                }
                if !state.summary.status.isTerminal {
                    Section {
                        if state.summary.status == .paused {
                            if !state.summary.requiresActionReview {
                                if state.summary.isLooping {
                                    TextField("Maximum rounds", value: $roundLimit, format: .number)
                                }
                                Button(state.summary.authorizationExpiresAt <= Date() ? "Renew authorization and continue…" : "Continue", action: continueRun)
                            }
                        } else {
                            Button("Pause workflow") { change(.pause(runID, expectedRevision: state.summary.revision)) }
                                .accessibilityIdentifier("workflow-pause")
                        }
                        Button("End workflow", role: .destructive) { confirmingEnd = true }
                    } footer: {
                        Text("You can use the Agent terminals at any time. Pausing stops new task deliveries; current tasks can still finish. Continue resumes deliveries and retries failed steps, keeping completed results. Ending keeps the Agent tabs and current tasks open.")
                    }
                    .disabled(changing || !endpoint.isReady)
                } else {
                    Section {
                        Button("Delete run", role: .destructive) { confirmingDelete = true }
                            .disabled(changing || !endpoint.isReady)
                    }
                }
                Section("Handoff history") {
                    ForEach(history.reversed()) { invocation in
                        NavigationLink {
                            AgentWorkflowInvocationView(endpoint: endpoint, hostID: hostID, runID: runID, invocation: invocation)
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
            } else if error == nil, endpoint.isReady {
                ProgressView("Loading workflow…")
            }
            if let error, endpoint.isReady {
                Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .navigationTitle(state?.summary.name ?? "Workflow")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let state, !state.summary.status.isTerminal {
                    let paused = state.summary.status == .paused
                    let title = paused ? "Continue workflow" : "Pause workflow"
                    Button {
                        if paused {
                            continueRun()
                        } else {
                            change(.pause(runID, expectedRevision: state.summary.revision))
                        }
                    } label: {
                        Label(title, symbol: paused ? .play : .pause).labelStyle(.iconOnly)
                    }
                    .disabled(changing || !endpoint.isReady || state.summary.requiresActionReview)
                    .help(title)
                    .accessibilityValue(state.summary.status.title)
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
            Text("No more tasks will be sent. Agent tabs and saved results will remain.")
        }
        .confirmationDialog("Delete this run and its handoff history?", isPresented: $confirmingDelete) {
            if let state {
                Button("Delete run", role: .destructive) { change(.deleteRun(runID, expectedRevision: state.summary.revision)) }
            }
        } message: { Text("The configuration and Agent tabs stay available.") }
        .sheet(item: $reviewingAction) { review in
            let snapshot = review.snapshot
            if let id = snapshot.summary.pendingApprovalID, let approval = snapshot.approvals?[id] {
                AgentWorkflowApprovalView(endpoint: endpoint, hostID: hostID, summary: snapshot.summary, invocationID: id, approval: approval) { updated in
                    state = updated
                    taskRefresh += 1
                }
            }
        }
        .sheet(isPresented: $renewingAuthorization) {
            AgentWorkflowAuthorizationSheet(canSubmit: !changing && endpoint.isReady, cancel: {
                renewingAuthorization = false
            }, confirm: { expiresAt in
                renewingAuthorization = false
                continueRun(authorizationExpiresAt: expiresAt)
            })
        }
        .sheet(item: $reviewingBackgroundResult) { invocation in
            NavigationStack {
                AgentWorkflowBackgroundResultView(endpoint: endpoint, hostID: hostID, runID: runID, invocationID: invocation.id, accepted: { updated in
                    state = updated
                    backgroundResultIDs.removeAll { $0 == invocation.id }
                    taskRefresh += 1
                })
            }
        }
        .task(id: "\(endpoint.id):\(hostID):\(runID):\(scenePhase):\(endpoint.isReady)") {
            guard scenePhase == .active else { return }
            guard endpoint.isReady else { error = nil
                return
            }
            while !Task.isCancelled {
                await refresh()
                do { try await clock.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onAppear { detailVisible = true }
        .onDisappear { detailVisible = false }
        .task(id: notificationToRead?.target) {
            guard let event = notificationToRead else { return }
            await acknowledgeNotification(event.target)
        }
        .accessibilityIdentifier("workflow-run")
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
                Text(instance.displayName).font(.caption).foregroundStyle(.secondary)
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
            if let issue = node.invocation?.issue {
                Text(issue).foregroundStyle(.orange)
            }
            if node.kind == .agent, node.invocation?.operatorConfirmedAt != nil {
                Text("Saved reply confirmed by operator").font(.caption).foregroundStyle(.secondary)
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
        guard !changing, endpoint.isReady else { return }
        do {
            let response = try await endpoint.request(.run(runID), hostID: hostID)
            guard var updated = response.run else { throw AgentWorkflowError("The Host did not return this workflow.") }
            try Task.checkCancellation()
            guard !changing, updated.summary.revision >= (state?.summary.revision ?? 0) else { return }
            supportsNotificationRead = response.supportsNotificationRead == true
            backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
            if let seen = state?.notification, seen.viewedAt != nil, seen.target == updated.notification?.target {
                updated.notification?.viewedAt = seen.viewedAt
            }
            state = updated
            if updated.summary.status == .completed {
                viewedCompletion = true
            }
            roundLimit = max(roundLimit, updated.summary.roundLimit)
            let invocations = try await endpoint.invocations(runID: runID, hostID: hostID)
            try Task.checkCancellation()
            guard !changing, updated.summary.revision >= (state?.summary.revision ?? 0) else { return }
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

    private var notificationToRead: AgentWorkflowNotification? {
        guard
            detailVisible, scenePhase == .active, endpoint.isReady, supportsNotificationRead,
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

    private func continueRun() {
        continueRun(authorizationExpiresAt: nil)
    }

    private func continueRun(authorizationExpiresAt: Date?) {
        guard let state, !changing else { return }
        guard state.summary.status == .paused else { return }
        let requestedRoundLimit = roundLimit == state.summary.roundLimit ? nil : roundLimit
        changing = true
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.continueWorkflow(runID: runID, hostID: hostID, roundLimit: requestedRoundLimit, authorizationExpiresAt: authorizationExpiresAt)
                try Task.checkCancellation()
                self.state = response.run
                backgroundResultIDs = response.backgroundResultInvocationIDs ?? []
                error = nil
                if let invocation = response.backgroundResultInvocation {
                    reviewingBackgroundResult = invocation
                } else if let updated = response.run, updated.summary.status == .paused, !updated.summary.requiresActionReview, updated.summary.authorizationExpiresAt <= Date(), authorizationExpiresAt == nil {
                    renewingAuthorization = true
                }
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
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
                if let updated = response.run {
                    state = updated
                }
                if case .deleteRun = operation {
                    dismiss()
                }
                error = nil
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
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
    @State private var attachments: [AgentWorkflowAttachment]?
    @State private var error: String?
    @State private var retry = 0

    private var input: AgentWorkflowInput? {
        definition?.initialInput
    }

    var body: some View {
        Section("Initial task") {
            if let input {
                if !input.text.isEmpty {
                    Text(verbatim: input.text)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("workflow-run-initial-task")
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
    @State private var part: ManageAgentWorkflows.TextPart = .input
    @State private var text: String?
    @State private var attachments: [AgentWorkflowAttachment] = []
    @State private var error: String?

    init(endpoint: AgentWorkflowEndpoint, hostID: UUID, runID: UUID, invocation: AgentWorkflowInvocationSummary, initialPart: ManageAgentWorkflows.TextPart = .input) {
        self.endpoint = endpoint
        self.hostID = hostID
        self.runID = runID
        self.invocation = invocation
        self._part = State(initialValue: initialPart)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Content", selection: $part) {
                    Text("Input").tag(ManageAgentWorkflows.TextPart.input)
                    if invocation.status == .succeeded {
                        Text("Output").tag(ManageAgentWorkflows.TextPart.result)
                    }
                }
                .pickerStyle(.segmented)
                if !attachments.isEmpty {
                    Text("Attachments").font(.headline)
                    ForEach(attachments) { AgentWorkflowAttachmentLabel(attachment: $0) }
                    Divider()
                }
                if part == .result, invocation.operatorConfirmedAt != nil {
                    Text("Saved reply confirmed by operator; original background completion was not verified.")
                        .font(.caption).foregroundStyle(.secondary)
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

extension AgentWorkflowRunStatus {
    var title: String {
        switch self {
        case .running: "Running"
        case .paused: "Paused"
        case .finishing: "Waiting for final answer"
        case .completed: "Completed"
        case .ended: "Ended"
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
