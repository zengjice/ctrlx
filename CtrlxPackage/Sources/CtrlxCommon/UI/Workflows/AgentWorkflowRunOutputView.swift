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
    let copyText: (String) -> Void
    @State private var text: String?
    @State private var attachments: [AgentWorkflowAttachment]?
    @State private var error: String?
    @State private var retry = 0
    @State private var expanded = false
    @State private var copied = false

    private var isLongOutput: Bool {
        guard let text else { return false }
        return text.count > 480 || text.components(separatedBy: "\n").count > 10
    }

    var body: some View {
        Section("Latest output") {
            HStack {
                Text("\(nodeName) · Round \(invocation.round)")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("workflow-run-output-source")
                Spacer()
                if let text, !text.isEmpty {
                    Button {
                        copyText(text)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", symbol: copied ? .checkmark : .docOnClipboard)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("workflow-run-copy-output")
                }
            }
            if invocation.operatorConfirmedAt != nil {
                Text("Reply confirmed by operator; native Stop completion was not verified.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("workflow-operator-confirmed-output-notice")
            }
            if let text {
                if text.isEmpty {
                    Text("This step returned no text.").foregroundStyle(.secondary)
                } else {
                    Text(verbatim: text)
                        .textSelection(.enabled)
                        .lineLimit(expanded || !isLongOutput ? nil : 10)
                        .accessibilityIdentifier("workflow-run-output-\(invocation.id)")
                    if isLongOutput {
                        Button(expanded ? "Collapse output" : "Show full output") {
                            expanded.toggle()
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("workflow-run-output-toggle")
                    }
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
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                copied = false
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
