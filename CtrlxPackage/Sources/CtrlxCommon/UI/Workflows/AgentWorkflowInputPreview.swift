import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowInputPreview: View {
    let definition: AgentWorkflowDefinition
    let node: AgentWorkflowNode
    let attachments: [UUID: AgentWorkflowAttachment]
    @State private var nextRound = false

    enum ScheduleMode: Equatable {
        case singleRunAfterLoop
        case repeatableAcceptanceVerification
        case loopParticipant
        case singleRun
    }

    static func scheduleMode(definition: AgentWorkflowDefinition, node: AgentWorkflowNode) -> ScheduleMode {
        if definition.isLoopReentrySource(node.id) {
            return .repeatableAcceptanceVerification
        }
        if definition.afterLoopNodeIDs.contains(node.id) {
            return .singleRunAfterLoop
        }
        if definition.loop != nil {
            return .loopParticipant
        }
        return .singleRun
    }

    var body: some View {
        let input = AgentWorkflowPrompt.preview(definition: definition, node: node, round: nextRound ? 2 : 1)
        let mode = Self.scheduleMode(definition: definition, node: node)
        let afterLoop = mode == .singleRunAfterLoop || mode == .repeatableAcceptanceVerification
        let isActive = afterLoop || definition.activeNodeIDs(round: nextRound ? 2 : 1).contains(node.id)
        let textOnly = node.kind == .approval || node.approvalID != nil
        let receivesResults = mode == .repeatableAcceptanceVerification
            || (nextRound && node.id == definition.entryNodeID(round: 2)
                ? definition.loop?.includesResult == true
                : definition.edges.contains { $0.target == node.id && $0.includesResult })
        List {
            Section {
                switch mode {
                case .repeatableAcceptanceVerification:
                    Toggle("Preview re-verification after loop return", isOn: $nextRound)
                    Text("Runs after the loop is approved, and re-runs in later rounds if mandatory checks return to the loop.")
                        .font(.callout).foregroundStyle(.secondary)
                case .singleRunAfterLoop:
                    Text("Runs once after the loop is approved.")
                case .loopParticipant:
                    Toggle("Preview a later round", isOn: $nextRound)
                case .singleRun:
                    EmptyView()
                }
                Text(node.kind == .approval ? "The operator must approve this exact action before the Host can send it." : node.kind == .content
                    ? "This content is forwarded automatically. Upstream outputs are placeholders until execution; the saved output appears in the run's handoff history."
                    : "This shows the task format. Upstream outputs and the invocation ID are placeholders until execution; full outputs appear in the run's handoff history.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section(node.kind == .approval ? "Action for review" : node.kind == .content ? "Text forwarded to downstream nodes" : "Text sent to Agent") {
                if isActive {
                    Text(verbatim: input.text).font(.body.monospaced()).textSelection(.enabled)
                } else {
                    Text("This step runs only in the first round. No task is sent in later rounds.")
                }
            }
            Section("Attachments") {
                if textOnly {
                    Text("Only text is included in the proposal and the approved action.").foregroundStyle(.secondary)
                } else if !isActive || input.attachmentIDs.isEmpty {
                    Text("No initial or preset attachments for this task.").foregroundStyle(.secondary)
                } else {
                    ForEach(input.attachmentIDs, id: \.self) { AgentWorkflowAttachmentLabel(attachment: attachments[$0]) }
                }
                if isActive, receivesResults, !textOnly {
                    Text("Images from upstream content steps are added after those steps complete.").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("\(node.kind == .content ? "Output" : "Input") · \(node.name)")
    }
}
