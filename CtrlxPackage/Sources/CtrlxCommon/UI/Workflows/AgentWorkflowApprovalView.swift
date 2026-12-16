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
                Section("Proposed action and evidence") {
                    if let proposal {
                        Text(verbatim: proposal).textSelection(.enabled)
                    } else if error == nil {
                        ProgressView("Loading proposal…")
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
