import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowApprovalView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let summary: AgentWorkflowRunSummary
    let invocationID: UUID
    let approval: AgentWorkflowApproval
    let decided: (AgentWorkflowRunState) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var proposal: String?
    @State private var error: String?
    @State private var confirming = false
    @State private var busy = false
    @State private var outcomeUncertain = false
    @State private var refreshingStatus = false
    @State private var approvedFeedbackTrigger = 0

    var body: some View {
        NavigationStack {
            List {
                Section(summary.name) {
                    LabeledContent("Host", value: endpoint.name)
                    LabeledContent("Agent", value: approval.target.displayName)
                    LabeledContent("Directory", value: approval.target.workingDirectory)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = approval.expiresAt.timeIntervalSince(context.date)
                        if remaining <= 0 {
                            LabeledContent("Status") {
                                Text("Expired")
                                    .foregroundStyle(.orange)
                                    .fontWeight(.semibold)
                            }
                        } else {
                            LabeledContent("Expires in") {
                                Text(Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)))
                                    .ctrlxNumericReadoutStyle()
                                    .foregroundStyle(remaining < 60 ? .orange : .primary)
                            }
                        }
                    }
                    DisclosureGroup("Request details") {
                        LabeledContent("Run ID") {
                            Text(verbatim: summary.id.uuidString).font(.caption.monospaced())
                        }
                        LabeledContent("Revision", value: "\(summary.revision)")
                        LabeledContent("Expires at", value: approval.expiresAt.formatted())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }.textSelection(.enabled)
                if let proposal, let sections = AgentWorkflowCandidate.extractProposal(from: proposal) {
                    Section("Action to authorize") {
                        Text(verbatim: sections.action)
                        if let initialTask = sections.initialTask {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Initial task").font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: initialTask)
                            }
                        }
                    }.textSelection(.enabled)
                    Section(approval.artifactsVerified == true ? "Verified release candidate" : "Declared release candidate") {
                        LabeledContent("Target", value: sections.candidate.target)
                        LabeledContent("Commit") {
                            Text(verbatim: sections.candidate.commit).font(.caption.monospaced())
                        }
                    }.textSelection(.enabled)
                    Section {
                        ForEach(sections.candidate.artifacts, id: \.path) { artifact in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: artifact.path).font(.subheadline.monospaced())
                                Text(verbatim: artifact.sha256).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text(approval.artifactsVerified == true
                            ? "Verified artifacts (\(sections.candidate.artifacts.count))"
                            : "Declared artifacts (\(sections.candidate.artifacts.count)) · not verified by Host")
                    } footer: {
                        Text(approval.artifactsVerified == true
                            ? "The Host verified these artifact SHA-256 hashes and clean tracked Git HEAD before approval, and will verify them again on approval and before delivery."
                            : "Host file and Git HEAD verification is disabled for this approval. Verify the declared paths, hashes and commit yourself before approving.")
                    }.textSelection(.enabled)
                    Section("Evidence, risk & rollback") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Evidence").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: sections.candidate.evidence)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Risk").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: sections.candidate.risk)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Rollback").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: sections.candidate.rollback)
                        }
                    }.textSelection(.enabled)
                    Section {
                        DisclosureGroup("Raw proposal") {
                            Text(verbatim: proposal).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                } else {
                    Section("Proposed action and evidence") {
                        if let proposal {
                            Text(verbatim: proposal).textSelection(.enabled)
                        } else if error == nil {
                            ProgressView("Loading proposal…")
                        }
                    }
                }
                if outcomeUncertain {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Decision outcome is uncertain", symbol: .exclamationmarkTriangle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text("The approval request was sent, but the confirmation receipt was lost. Refresh the authoritative workflow state from the Host before taking any further action.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                refreshAuthoritativeState()
                            } label: {
                                if refreshingStatus {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("Refresh Run Status", symbol: .arrowClockwise)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(refreshingStatus || !endpoint.isReady)
                            .accessibilityIdentifier("workflow-approval-refresh-status")
                            if let error {
                                Label(error, symbol: .exclamationmarkTriangle)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .accessibilityIdentifier("workflow-approval-refresh-error")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else if let error {
                    Section {
                        Label(error, symbol: .exclamationmarkTriangle)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if context.date >= approval.expiresAt {
                            Text("Expired. Reject this request and prepare a new proposal.").foregroundStyle(.orange)
                        } else {
                            Button {
                                confirming = true
                            } label: {
                                Label("Approve once…", symbol: .checkmarkCircleFill)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .disabled(proposal == nil)
                        }
                    }
                    Button(role: .destructive) {
                        submit(false)
                    } label: {
                        Label("Reject and end workflow", symbol: .xmarkCircleFill)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("workflow-approval-reject")
                } footer: {
                    if (summary.autoRecycleRoleCount ?? 0) > 0 {
                        Text("Check the target, evidence, risks and rollback plan. Approval allows this action once. Rejecting ends the workflow and closes idle auto-recyclable Agent tabs without archiving.")
                    } else {
                        Text("Check the target, evidence, risks and rollback plan. Approval allows this action once. A lost response never authorizes another attempt.")
                    }
                }.disabled(busy || outcomeUncertain || !endpoint.isReady)
            }
            .navigationTitle("Review action")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(busy) } }
            .confirmationDialog("Authorize this action once on \(endpoint.name)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Approve once") { submit(true) }
                Button("Cancel", role: .cancel) { }
            }
            .sensoryFeedback(.success, trigger: approvedFeedbackTrigger)
            .task(id: endpoint.isReady) {
                guard endpoint.isReady else { return }
                do {
                    proposal = try await endpoint.text(runID: summary.id, invocationID: invocationID, part: .input, hostID: hostID)
                } catch {
                    if !Task.isCancelled {
                        self.error = error.localizedDescription
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 600, minHeight: 500, idealHeight: 680)
        #endif
        .interactiveDismissDisabled(busy)
    }

    private func submit(_ approve: Bool) {
        guard !busy, !outcomeUncertain else { return }
        guard endpoint.isReady else {
            error = "The Host is disconnected. Reconnect and inspect the workflow run before submitting."
            return
        }
        if approve {
            guard proposal != nil else { return }
            guard Date() < approval.expiresAt else {
                error = "This approval request expired before confirmation. Reject it and prepare a new proposal."
                return
            }
        }
        let command: ManageAgentWorkflows
        do {
            command = try endpoint.prepareCommand(
                .decideApproval(
                    runID: summary.id,
                    invocationID: invocationID,
                    expectedRevision: summary.revision,
                    approve: approve
                ),
                hostID: hostID
            )
        } catch {
            self.error = error.localizedDescription
            return
        }
        error = nil
        busy = true
        let expectedRunID = summary.id
        Task {
            defer { busy = false }
            do {
                let response = try await endpoint.sendPreparedCommand(command, hostID: hostID)
                guard let updated = response.run, updated.summary.id == expectedRunID else {
                    outcomeUncertain = true
                    error = "Decision outcome could not be confirmed. Refresh the workflow run state before taking further action."
                    return
                }
                if approve {
                    approvedFeedbackTrigger &+= 1
                }
                decided(updated)
                dismiss()
            } catch {
                switch AgentWorkflowApprovalRecovery.classifyPostSendError(error) {
                case .hostRejected:
                    self.error = error.localizedDescription
                case .outcomeUncertain:
                    outcomeUncertain = true
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func refreshAuthoritativeState() {
        guard !refreshingStatus, endpoint.isReady else { return }
        refreshingStatus = true
        let expectedRunID = summary.id
        let expectedInvocationID = invocationID
        let expectedRevision = summary.revision
        Task {
            defer { refreshingStatus = false }
            do {
                let response = try await endpoint.request(.run(expectedRunID), hostID: hostID)
                guard let updated = response.run, updated.summary.id == expectedRunID else {
                    error = "The workflow run could not be verified on the Host."
                    return
                }
                if
                    AgentWorkflowApprovalRecovery.isStillPendingSameApproval(
                        updated,
                        expectedInvocationID: expectedInvocationID,
                        expectedRevision: expectedRevision
                    ) {
                    // Authoritative Host state confirms the previous decision was not applied.
                    outcomeUncertain = false
                    error = "Host state confirmed this approval is still pending at revision \(expectedRevision)."
                } else {
                    decided(updated)
                    dismiss()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

enum AgentWorkflowApprovalRecovery {
    enum PostSendDisposition: Equatable, Sendable {
        case hostRejected
        case outcomeUncertain
    }

    static func classifyPostSendError(_ error: Error) -> PostSendDisposition {
        if error is AgentWorkflowEndpoint.UncertainResponseError {
            return .outcomeUncertain
        }
        if case .commandFailed = error as? ViewerRelayClientError {
            return .hostRejected
        }
        if error is AgentWorkflowError {
            return .hostRejected
        }
        return .outcomeUncertain
    }

    static func isStillPendingSameApproval(
        _ run: AgentWorkflowRunState,
        expectedInvocationID: UUID,
        expectedRevision: Int
    ) -> Bool {
        guard
            run.summary.revision == expectedRevision,
            run.summary.pendingApprovalID == expectedInvocationID,
            let approval = run.approvals?[expectedInvocationID],
            approval.approved == nil,
            approval.decidedAt == nil else {
            return false
        }
        return true
    }
}
