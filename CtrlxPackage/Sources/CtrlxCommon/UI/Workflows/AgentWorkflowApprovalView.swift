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

    var body: some View {
        NavigationStack {
            List {
                Section(summary.name) {
                    LabeledContent("Host", value: endpoint.name)
                    LabeledContent("Run", value: summary.id.uuidString)
                    LabeledContent("Agent", value: approval.target.displayName)
                    LabeledContent("Directory", value: approval.target.workingDirectory)
                    LabeledContent("Expires", value: approval.expiresAt.formatted())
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
                if let error {
                    Text(error).foregroundStyle(.red)
                }
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if context.date >= approval.expiresAt {
                            Text("Expired. Reject this request and prepare a new proposal.").foregroundStyle(.orange)
                        } else {
                            Button("Approve once…") { confirming = true }.disabled(proposal == nil)
                        }
                    }
                    Button("Reject and end workflow", role: .destructive) { submit(false) }
                } footer: {
                    Text("Check the target, evidence, risks and rollback plan. Approval allows this action once. A lost response never authorizes another attempt.")
                }.disabled(busy || !endpoint.isReady)
            }
            .navigationTitle("Review action")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(busy) } }
            .confirmationDialog("Authorize this action once on \(endpoint.name)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Approve once") { submit(true) }
            }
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
        guard !busy, !approve || proposal != nil else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let response = try await endpoint.request(.decideApproval(runID: summary.id, invocationID: invocationID, expectedRevision: summary.revision, approve: approve), hostID: hostID)
                guard let updated = response.run, updated.summary.id == summary.id else {
                    throw AgentWorkflowError("Check the run to confirm the decision.")
                }
                decided(updated)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
