import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowLatestReplyView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let invocationID: UUID
    let accepted: (AgentWorkflowResponse) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reviewed: (descriptor: AgentWorkflowLatestReply, text: String)?
    @State private var error: String?
    @State private var changing = false
    @State private var confirming = false
    @State private var refresh = 0

    var body: some View {
        List {
            Section {
                Text("No native Stop hook settled this step. This reply was read directly from the Agent's idle native transcript.")
                if let reviewed {
                    if reviewed.descriptor.isFollowUpTurn {
                        Text("Source: later follow-up turn (\(reviewed.descriptor.turnID)). Prior finish or loop-exit requests from the original turn will not be inherited.")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-latest-reply-followup-notice")
                    } else {
                        Text("Source: original task turn (\(reviewed.descriptor.turnID)).")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("workflow-latest-reply-original-notice")
                    }
                }
            }
            if let reviewed {
                Section("Latest completed reply · needs your confirmation") {
                    Text(verbatim: reviewed.text).textSelection(.enabled)
                        .accessibilityIdentifier("workflow-latest-reply-text")
                }
                Section {
                    Button("Use this reply as the result…") { confirming = true }
                        .disabled(changing || !endpoint.isReady)
                        .accessibilityIdentifier("workflow-latest-reply-accept")
                } footer: {
                    Text("The run stays paused. Nothing is sent to the Agent.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if error == nil {
                ProgressView("Verifying latest reply…")
            }
            if let error {
                Section {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                        .accessibilityIdentifier("workflow-latest-reply-error")
                    Button("Review again") { refresh += 1 }
                        .disabled(changing || !endpoint.isReady)
                }
            }
        }
        .navigationTitle("Review latest reply")
        #if os(macOS)
            .frame(minWidth: 480, idealWidth: 600, minHeight: 480, idealHeight: 650)
        #endif
            .toolbar { Button("Close") { dismiss() }.disabled(changing) }
            .confirmationDialog("Use this latest reply as the step's result?", isPresented: $confirming) {
                Button("Confirm latest reply") { confirm() }
                    .disabled(reviewed == nil || changing || !endpoint.isReady)
                    .accessibilityIdentifier("workflow-latest-reply-confirm")
            } message: {
                if reviewed?.descriptor.isFollowUpTurn == true {
                    Text("Confirm only if this later follow-up reply is the result you want to hand off. No native Stop hook verified it, and prior finish or loop-exit requests will not be inherited. The workflow remains paused until you choose Continue.")
                } else {
                    Text("Confirm only if this original-turn reply is the result you want to hand off. No native Stop hook verified it. The workflow remains paused until you choose Continue.")
                }
            }
            .task(id: "\(endpoint.isReady):\(refresh)") {
                reviewed = nil
                error = nil
                guard endpoint.isReady else {
                    error = "Reconnect to the Host to review this reply."
                    return
                }
                do {
                    let value = try await endpoint.latestReply(runID: runID, invocationID: invocationID, hostID: hostID)
                    try Task.checkCancellation()
                    reviewed = value
                } catch is CancellationError {
                    return
                } catch {
                    self.error = error.localizedDescription
                }
            }
    }

    private func confirm() {
        guard let reviewed, !changing, endpoint.isReady else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let response = try await endpoint.request(.acceptLatestReply(
                    runID: runID,
                    invocationID: invocationID,
                    expectedRevision: reviewed.descriptor.revision,
                    turnID: reviewed.descriptor.turnID,
                    sha256: reviewed.descriptor.sha256
                ), hostID: hostID)
                guard response.run != nil else {
                    throw AgentWorkflowError("The Host did not return the confirmed result. Refresh the run before trying again.")
                }
                accepted(response)
                dismiss()
            } catch {
                self.reviewed = nil
                self.error = error.localizedDescription
            }
        }
    }
}
