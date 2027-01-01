import CtrlxNetworking
import SwiftUI

@MainActor
public struct AgentWorkflowContinuationBanner: View {
    let status: AgentWorkflowPaneStatus
    let endpoint: AgentWorkflowEndpoint
    let paneID: UUID?
    let openRun: (() -> Void)?
    @Environment(\.agentWorkflowNavigation) private var navigation
    @Environment(\.openWorkflowsWindow) private var openWorkflowsWindow
    @State private var changing = false
    @State private var error: String?
    @State private var pendingRetryConfirmation: AgentWorkflowRetryConfirmation?
    @State private var continuePrompt: AgentWorkflowContinuePrompt?
    @State private var reviewingBackgroundResult: AgentWorkflowInvocationSummary?
    @Environment(\.agentWorkflowNow) private var now

    public init(
        status: AgentWorkflowPaneStatus,
        endpoint: AgentWorkflowEndpoint,
        paneID: UUID? = nil,
        openRun: (() -> Void)? = nil
    ) {
        self.status = status
        self.endpoint = endpoint
        self.paneID = paneID
        self.openRun = openRun
    }

    public static func shouldDisplay(for status: AgentWorkflowPaneStatus) -> Bool {
        guard status.isRestartRecovering != true else { return false }
        return status.canContinueInterruptedStep == true
            || (status.status == .running && status.awaitingStepCompletion == true)
            || ([.running, .finishing].contains(status.status) && status.stalled == true)
            || (status.status == .paused && status.needsAttention)
    }

    private var canOpenRun: Bool {
        openRun != nil || navigation != nil
    }

    private func openWorkflowRun() {
        if let openRun {
            openRun()
        } else {
            navigation?.open(.init(hostID: status.hostID, runID: status.runID, eventID: UUID()), route: endpoint.id)
            openWorkflowsWindow?()
        }
    }

    public var body: some View {
        if status.canContinueInterruptedStep == true {
            bannerContainer(identifier: "workflow-interruption-banner", alertTitle: "Could not continue workflow") {
                Label("This step was interrupted. The workflow is paused.", symbol: .pauseCircleFill)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if changing {
                    ProgressView().controlSize(.small)
                }
                Button("Continue workflow") { resume() }
                    .disabled(changing || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-continue-interrupted-step")
                if canOpenRun {
                    Button("View") { openWorkflowRun() }
                        .accessibilityIdentifier("workflow-banner-open-run")
                }
            }
        } else if status.status == .running, status.awaitingStepCompletion == true {
            bannerContainer(identifier: "workflow-awaiting-completion-banner", alertTitle: "Could not remind step") {
                Label("\(status.name) · Waiting for step completion", symbol: .bubbleLeftAndExclamationmarkBubbleRight)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if changing {
                    ProgressView().controlSize(.small)
                }
                if paneID != nil {
                    Button("Remind") { remind() }
                        .disabled(changing || !endpoint.isConnected)
                        .accessibilityIdentifier("workflow-banner-remind")
                }
                if canOpenRun {
                    Button("View") { openWorkflowRun() }
                        .accessibilityIdentifier("workflow-banner-open-run")
                }
            }
        } else if [.running, .finishing].contains(status.status), status.stalled == true {
            bannerContainer(identifier: "workflow-stalled-banner", alertTitle: "Could not check step progress") {
                Label("\(status.name) · Step may be stuck", symbol: .exclamationmarkTriangle)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if changing {
                    ProgressView().controlSize(.small)
                }
                if status.status == .running, paneID != nil, status.canCheckStalledProgress ?? (status.requiresApproval != true) {
                    Button("Check progress") { checkIn() }
                        .disabled(changing || !endpoint.isConnected)
                        .accessibilityIdentifier("workflow-banner-check-in")
                }
                if canOpenRun {
                    Button("View") { openWorkflowRun() }
                        .accessibilityIdentifier("workflow-banner-open-run")
                }
            }
        } else if status.status == .paused, status.needsAttention {
            bannerContainer(identifier: "workflow-attention-banner", alertTitle: "Workflow") {
                Label("\(status.name) · Needs approval or attention", symbol: .exclamationmarkTriangle)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if canOpenRun {
                    Button("Review workflow") { openWorkflowRun() }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                        .accessibilityIdentifier("workflow-banner-open-run")
                }
            }
        }
    }

    private func bannerContainer<Content: View>(
        identifier: String,
        alertTitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 12) {
            content()
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .alert(alertTitle, isPresented: Binding(get: { error != nil }, set: {
            if !$0 {
                error = nil
            }
        })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .confirmationDialog(
            "Continue workflow and retry failed steps?",
            isPresented: Binding(get: { pendingRetryConfirmation != nil }, set: {
                if !$0 {
                    pendingRetryConfirmation = nil
                }
            })
        ) {
            if let confirmation = pendingRetryConfirmation {
                Button("Continue and retry") {
                    pendingRetryConfirmation = nil
                    continueRun(confirmedRetry: confirmation)
                }
                .disabled(changing || !endpoint.isConnected)
                .accessibilityIdentifier("workflow-banner-confirm-continue-retry")
            }
        } message: {
            Text(pendingRetryConfirmation?.message ?? "Failed steps in this round will be retried. Already succeeded steps will not be rerun.")
        }
        .sheet(item: $reviewingBackgroundResult) { invocation in
            NavigationStack {
                AgentWorkflowBackgroundResultView(
                    endpoint: endpoint,
                    hostID: status.hostID,
                    runID: status.runID,
                    invocationID: invocation.id,
                    accepted: { _ in }
                )
            }
        }
        .sheet(item: $continuePrompt) { prompt in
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
        }
    }

    private func resume() {
        continueRun()
    }

    private func continueRun(
        fromPrompt: AgentWorkflowContinuePrompt? = nil,
        roundLimit: Int? = nil,
        authorizationExpiresAt: Date? = nil,
        confirmedRetry: AgentWorkflowRetryConfirmation? = nil
    ) {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.continueWorkflow(
                    runID: status.runID,
                    hostID: status.hostID,
                    expectedRevision: fromPrompt?.expectedRevision,
                    roundLimit: roundLimit,
                    authorizationExpiresAt: authorizationExpiresAt,
                    confirmedRetry: confirmedRetry,
                    now: { now() }
                )
                try Task.checkCancellation()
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
                    } else if fromPrompt != nil {
                        continuePrompt = nil
                        error = AgentWorkflowEndpoint.staleContinueMessage(for: updated)
                    } else if updated.summary.requiresActionReview {
                        error = "Open the workflow and review the protected action."
                    } else if let fresh = updated.retryConfirmation(hostID: status.hostID), fresh != confirmedRetry {
                        pendingRetryConfirmation = fresh
                    } else if
                        let prompt = AgentWorkflowContinuePrompt.make(
                            from: updated,
                            hostID: status.hostID,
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
                            let fresh = latestRun.retryConfirmation(hostID: status.hostID),
                            fresh != confirmedRetry {
                            pendingRetryConfirmation = fresh
                        } else {
                            error = continueError.localizedDescription
                        }
                    }
                case let .workflowChanged(_, message):
                    continuePrompt = nil
                    error = message
                case let .resumeFailed(_, message):
                    if let activePrompt = fromPrompt {
                        continuePrompt = activePrompt.withError(message, keptRoundLimit: roundLimit)
                    } else {
                        error = message
                    }
                }
            } catch {
                if !Task.isCancelled {
                    if let activePrompt = fromPrompt {
                        continuePrompt = activePrompt.withError(error.localizedDescription, keptRoundLimit: roundLimit)
                    } else {
                        self.error = error.localizedDescription
                    }
                }
            }
        }
    }

    private func remind() {
        guard !changing, let paneID else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                guard let run = try await endpoint.request(.run(status.runID), hostID: status.hostID).run else {
                    throw AgentWorkflowError("The workflow run is no longer available.")
                }
                guard run.summary.status == .running else { return }
                guard
                    let invocation = run.nodes.first(where: { node in
                        node.invocation?.awaitingStepCompletion == true
                            && node.instance?.workspacePane.paneID == paneID
                    })?.invocation else { return }
                _ = try await endpoint.request(.remindStep(runID: status.runID, invocationID: invocation.id, expectedRevision: run.summary.revision), hostID: status.hostID)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func checkIn() {
        guard !changing, let paneID else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                guard let run = try await endpoint.request(.run(status.runID), hostID: status.hostID).run else {
                    throw AgentWorkflowError("The workflow run is no longer available.")
                }
                guard run.summary.status == .running else { return }
                guard
                    let invocation = run.nodes.first(where: { node in
                        guard
                            node.requiresApproval != true,
                            let call = node.invocation,
                            call.status == .running,
                            call.stalledSince != nil,
                            call.awaitingStepCompletion == false,
                            call.completionRequested != true,
                            call.acceptanceDecision == nil,
                            run.finishRequest?.invocationID != call.id,
                            run.loopExitRequest?.invocationID != call.id,
                            node.instance?.workspacePane.paneID == paneID else { return false }
                        return true
                    })?.invocation else { return }
                _ = try await endpoint.request(.checkInStep(runID: status.runID, invocationID: invocation.id, expectedRevision: run.summary.revision), hostID: status.hostID)
            } catch { self.error = error.localizedDescription }
        }
    }
}
