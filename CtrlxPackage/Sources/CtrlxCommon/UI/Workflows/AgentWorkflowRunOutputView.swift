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
            if let error {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
                Button("Retry loading output") { retry += 1 }
                    .disabled(!endpoint.isConnected)
                    .accessibilityIdentifier("workflow-run-retry-output")
            } else if !endpoint.isConnected, text == nil || attachments == nil {
                Text("Connect to the Host to load this output.").foregroundStyle(.secondary)
            } else if text == nil || attachments == nil {
                ProgressView("Loading output…")
            }
        }
        .task(id: "\(endpoint.isConnected):\(refresh):\(retry)") {
            guard endpoint.isConnected, text == nil || attachments == nil else { return }
            error = nil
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
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}
