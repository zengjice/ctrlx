import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowRunOutputView: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let runID: UUID
    let invocation: AgentWorkflowInvocationSummary
    let nodeName: String
    let refresh: Int
    @State private var text: String?
    @State private var attachments: [AgentWorkflowAttachment]?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Section("Latest output") {
            Text("\(nodeName) · Round \(invocation.round)")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("workflow-run-output-source")
            if invocation.operatorConfirmedAt != nil {
                Text("Saved reply confirmed by operator; original background completion was not verified.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let text {
                if text.isEmpty {
                    Text("This step returned no text.").foregroundStyle(.secondary)
                } else {
                    Text(verbatim: text).textSelection(.enabled)
                        .accessibilityIdentifier("workflow-run-output-\(invocation.id)")
                }
            }
            if let attachments {
                ForEach(attachments) { AgentWorkflowAttachmentLabel(attachment: $0) }
            }
            if let error, endpoint.isReady {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
                Button("Retry loading output") { retry += 1 }
                    .disabled(!endpoint.isReady)
                    .accessibilityIdentifier("workflow-run-retry-output")
            } else if endpoint.isReady, text == nil || attachments == nil {
                ProgressView("Loading output…")
            }
        }
        .task(id: "\(endpoint.isReady):\(refresh):\(retry)") {
            error = nil
            guard endpoint.isReady, text == nil || attachments == nil else { return }
            do {
                if text == nil {
                    let value = try await endpoint.text(runID: runID, invocationID: invocation.id, part: .result, hostID: hostID)
                    try Task.checkCancellation()
                    text = value
                }
                if attachments == nil {
                    let files = try await endpoint.attachments(invocation.resultAttachmentIDs, hostID: hostID)
                    try Task.checkCancellation()
                    attachments = files
                }
            } catch is CancellationError {
                // A different output or connection cancels the old read.
            } catch {
                if !Task.isCancelled, endpoint.isReady {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}
