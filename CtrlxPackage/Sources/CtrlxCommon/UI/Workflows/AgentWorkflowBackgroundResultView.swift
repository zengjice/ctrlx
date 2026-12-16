import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowBackgroundResultView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let invocationID: UUID
    let openAgent: () -> Void
    let accepted: (AgentWorkflowRunState) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reviewed: (descriptor: AgentWorkflowBackgroundResult, text: String)?
    @State private var error: String?
    @State private var changing = false
    @State private var confirming = false
    @State private var refresh = 0

    var body: some View {
        List {
            Section {
                Text("Background completion has not been verified. A saved reply can be adopted only after the original Agent has exited.")
                Text("Review the saved reply and check the Agent terminal before deciding whether to use it as this step's result.")
                Button("Open Agent terminal") {
                    dismiss()
                    openAgent()
                }
                .disabled(!endpoint.isReady || changing)
            }
            if let reviewed {
                Section("Saved reply · needs your confirmation") {
                    Text(verbatim: reviewed.text).textSelection(.enabled)
                        .accessibilityIdentifier("workflow-background-reply")
                }
                Section {
                    Button("Use this reply as the result…") { confirming = true }
                        .disabled(changing || !endpoint.isReady)
                        .accessibilityIdentifier("workflow-background-accept")
                } footer: {
                    Text("The run stays paused. Nothing is sent to the Agent.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if error == nil {
                ProgressView("Verifying saved reply…")
            }
            if let error {
                Section {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                        .accessibilityIdentifier("workflow-background-error")
                    Button("Review again") { refresh += 1 }
                        .disabled(changing || !endpoint.isReady)
                }
            }
        }
        .navigationTitle("Review background reply")
        #if os(macOS)
            .frame(minWidth: 480, idealWidth: 600, minHeight: 480, idealHeight: 650)
        #endif
            .toolbar { Button("Close") { dismiss() }.disabled(changing) }
            .confirmationDialog("Use this saved reply as the step's result?", isPresented: $confirming) {
                Button("Confirm saved reply") { confirm() }
                    .disabled(reviewed == nil || changing || !endpoint.isReady)
                    .accessibilityIdentifier("workflow-background-confirm")
            } message: {
                Text("Confirm only if this is the result you want to hand off. This does not verify the unfinished background work. The workflow remains paused until you choose Continue.")
            }
            .task(id: "\(endpoint.isReady):\(refresh)") {
                reviewed = nil
                error = nil
                guard endpoint.isReady else {
                    error = "Reconnect to the Host to review this reply."
                    return
                }
                do {
                    let value = try await endpoint.backgroundResult(runID: runID, invocationID: invocationID, hostID: hostID)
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
                let response = try await endpoint.request(.acceptBackgroundResult(
                    runID: runID, invocationID: invocationID,
                    expectedRevision: reviewed.descriptor.revision, sha256: reviewed.descriptor.sha256
                ), hostID: hostID)
                guard let run = response.run else { throw AgentWorkflowError("The Host did not return the confirmed result. Refresh the run before trying again.") }
                accepted(run)
                dismiss()
            } catch {
                self.reviewed = nil
                self.error = error.localizedDescription
            }
        }
    }
}
