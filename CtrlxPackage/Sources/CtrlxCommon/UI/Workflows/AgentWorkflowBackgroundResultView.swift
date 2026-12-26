import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowBackgroundResultView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let invocationID: UUID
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
                Text("Background completion has not been verified. Review the saved reply before deciding whether to use it as this step's result.")
                if let descriptor = reviewed?.descriptor {
                    if descriptor.originalProcessStillRunning == true {
                        Text("The original Agent process is still running (currently idle). Unfinished or stuck background tasks may still be alive.")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-background-live-warning")
                    } else {
                        Text("The original Agent process has exited. Adopting this reply does not verify unfinished background work.")
                            .foregroundStyle(.secondary)
                    }
                    if descriptor.hasLaterConversationTurns == true {
                        Text("Later conversation turns exist after this saved reply. Confirm that you want to adopt this earlier background reply instead of the latest reply.")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-background-later-turns-warning")
                    }
                    if descriptor.completionNotRequested == true {
                        Text("This explicit step has not called complete-step yet. Confirming will force-complete the step with this saved reply while keeping the workflow paused.")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-background-unrequested-warning")
                    }
                }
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
                Text(confirmationMessage)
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

    private var confirmationMessage: String {
        var parts = ["Confirm only if this is the result you want to hand off. This does not verify unfinished background work."]
        if let descriptor = reviewed?.descriptor {
            if descriptor.originalProcessStillRunning == true {
                parts.append("The original Agent process is still alive (idle).")
            }
            if descriptor.hasLaterConversationTurns == true {
                parts.append("Later conversation turns exist after this reply.")
            }
            if descriptor.completionNotRequested == true {
                parts.append("This will force-complete an explicit step that has not called complete-step.")
            }
        }
        parts.append("The workflow remains paused until you choose Continue.")
        return parts.joined(separator: " ")
    }

    private func confirm() {
        guard let reviewed, !changing, endpoint.isReady else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let descriptor = reviewed.descriptor
                let hasNewHostMetadata = descriptor.turnID != nil
                    || descriptor.requiresElevatedConfirmation
                let response = try await endpoint.request(.acceptBackgroundResult(
                    runID: runID,
                    invocationID: invocationID,
                    expectedRevision: descriptor.revision,
                    sha256: descriptor.sha256,
                    expectedTurnID: descriptor.turnID,
                    confirmedLiveProcess: hasNewHostMetadata ? (descriptor.originalProcessStillRunning == true) : nil,
                    confirmedLaterConversation: hasNewHostMetadata ? (descriptor.hasLaterConversationTurns == true) : nil,
                    confirmedUnrequestedCompletion: hasNewHostMetadata ? (descriptor.completionNotRequested == true) : nil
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
