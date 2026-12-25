import CtrlxNetworking
import SwiftUI

@MainActor
public struct AgentWorkflowContinuationBanner: View {
    let status: AgentWorkflowPaneStatus
    let endpoint: AgentWorkflowEndpoint
    let paneID: UUID?
    let openRun: (() -> Void)?
    @Environment(\.agentWorkflowNavigation) private var navigation
    @State private var changing = false
    @State private var error: String?
    @State private var pendingRetryConfirmation: AgentWorkflowRetryConfirmation?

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
        status.canContinueInterruptedStep == true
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
                    confirmResume(confirmedRetry: confirmation)
                }
                .disabled(changing || !endpoint.isConnected)
                .accessibilityIdentifier("workflow-banner-confirm-continue-retry")
            }
        } message: {
            Text(pendingRetryConfirmation?.message ?? "Failed steps in this round will be retried. Already succeeded steps will not be rerun.")
        }
    }

    private func resume() {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                guard let run = try await endpoint.request(.run(status.runID), hostID: status.hostID).run else {
                    throw AgentWorkflowError("The workflow run is no longer available.")
                }
                guard run.summary.status == .paused else { return }
                if let confirmation = run.retryConfirmation(hostID: status.hostID) {
                    pendingRetryConfirmation = confirmation
                    return
                }
                _ = try await endpoint.request(.resume(status.runID, expectedRevision: run.summary.revision, roundLimit: nil), hostID: status.hostID)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func confirmResume(confirmedRetry: AgentWorkflowRetryConfirmation) {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.continueWorkflow(
                    runID: status.runID,
                    hostID: status.hostID,
                    confirmedRetry: confirmedRetry
                )
                if let updated = response.run, updated.summary.status == .paused, let fresh = updated.retryConfirmation(hostID: status.hostID), fresh != confirmedRetry {
                    pendingRetryConfirmation = fresh
                }
            } catch { self.error = error.localizedDescription }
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
