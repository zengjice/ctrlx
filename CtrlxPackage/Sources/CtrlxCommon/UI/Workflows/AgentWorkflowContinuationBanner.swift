import CtrlxNetworking
import SwiftUI

@MainActor
public struct AgentWorkflowContinuationBanner: View {
    let status: AgentWorkflowPaneStatus
    let endpoint: AgentWorkflowEndpoint
    @State private var changing = false
    @State private var error: String?

    public init(status: AgentWorkflowPaneStatus, endpoint: AgentWorkflowEndpoint) {
        self.status = status
        self.endpoint = endpoint
    }

    public var body: some View {
        if status.canContinueInterruptedStep == true {
            HStack(spacing: 12) {
                Label("This step was interrupted. The workflow is paused.", symbol: .pauseCircleFill)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if changing {
                    ProgressView().controlSize(.small)
                }
                Button("Continue workflow") { resume() }
                    .disabled(changing || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-continue-interrupted-step")
            }
            .padding(12)
            .background(.regularMaterial, in: .rect(cornerRadius: 12))
            .padding(8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workflow-interruption-banner")
            .alert("Could not continue workflow", isPresented: Binding(get: { error != nil }, set: {
                if !$0 {
                    error = nil
                }
            })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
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
                _ = try await endpoint.request(.resume(status.runID, expectedRevision: run.summary.revision, roundLimit: nil), hostID: status.hostID)
            } catch { self.error = error.localizedDescription }
        }
    }
}
