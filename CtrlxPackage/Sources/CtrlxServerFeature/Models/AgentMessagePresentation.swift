import CtrlxCommon
import CtrlxNetworking
import Foundation

enum AgentMessagePresentation {
    static func make(_ message: AgentMessage, agentTitles: [String: String], offersGiveToOrbie: Bool) -> RichChatMessage {
        var actions: [RichChatMessage.Action] = []
        if message.answer != nil {
            actions.append(.init(id: "copy", title: "Copy Reply"))
            if offersGiveToOrbie {
                actions.append(.init(id: "give", title: "Give to Orbie…"))
            }
            for id in OrbieAgentCatalog.candidates(in: message.answer ?? "") {
                if let title = agentTitles[id] {
                    actions.append(.init(id: "orbiter:\(id)", title: title))
                }
            }
            for id in OrbieAgentCatalog.workflowCandidates(in: message.answer ?? "") {
                actions.append(.init(id: "workflow:\(id.uuidString)", title: "Open Suggested Workflow"))
            }
        }
        if message.attachments?.isEmpty == false {
            actions.append(.init(id: "attachments", title: "Saved Attachments…"))
        }
        if message.isPending {
            actions.append(.init(id: "stop", title: "Stop Waiting"))
        }
        return .init(id: message.id, text: message.retryOf == nil ? message.text : "", answer: message.answer.map(OrbieAgentCatalog.displayAnswer), activity: (message.activity ?? []).map(\.text), pending: message.isPending, issue: message.issue, actions: actions, activityIDs: message.activity?.map(\.id), source: .init(message.instance), completionTurn: message.completionTurn, recovery: message.recovery)
    }
}

enum AgentMessageFileContext {
    static func resolve(saved: AgentWorkflowInstance, current: AgentWorkflowInstance, pane: PaneState) throws -> RepositoryFileContext {
        guard
            saved.hostID == current.hostID, saved.pluginID == current.pluginID,
            !saved.conversationID.isEmpty, saved.conversationID == current.conversationID,
            saved.workingDirectory == current.workingDirectory,
            current.workspacePane.isSamePane(as: pane.workspaceIdentity),
            let context = RepositoryFileContext(pane: pane), context.pluginID == current.pluginID,
            context.sessionID == current.conversationID, context.projectDirectory == current.workingDirectory else {
            throw AgentWorkflowError("The reply’s original Agent workspace is unavailable or changed. Restore its original conversation before opening this file.")
        }
        return context
    }
}
