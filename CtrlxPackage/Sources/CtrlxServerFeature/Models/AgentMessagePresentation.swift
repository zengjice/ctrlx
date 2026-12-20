import CtrlxCommon
import CtrlxNetworking
import Foundation

enum AgentMessagePresentation {
    static func make(_ message: AgentMessage, agentTitles: [String: String], offersGiveToOrbie: Bool, waitingForUser: [AgentWorkflowInstance] = [], botPolicy: OrbiterSuggestionPolicy? = nil) -> RichChatMessage {
        var actions: [RichChatMessage.Action] = []
        if message.answer != nil {
            actions.append(.init(id: "copy", title: "Copy Reply"))
            actions += botPolicy?.actions(for: message) ?? []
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
        for report in message.delegationReports {
            if let id = report.workflowID, !actions.contains(where: { $0.id == "workflow-run:\(id)" }) {
                actions.append(.init(id: "workflow-run:\(id)", title: "Open Workflow Run"))
            }
            if let id = report.destination, let title = agentTitles[id], !actions.contains(where: { $0.id == "orbiter:\(id)" }) {
                actions.append(.init(id: "orbiter:\(id)", title: title))
            } else if let id = report.destination, agentTitles[id] == nil, !id.hasPrefix("bot/"), !actions.contains(where: { $0.id == "executor:\(id)" }) {
                let title = String(report.text.prefix(while: { $0 != "·" }).prefix(40))
                actions.append(.init(id: "executor:\(id)", title: "Open Agent Tab · \(title)"))
            }
        }
        if message.attachments?.isEmpty == false {
            actions.append(.init(id: "attachments", title: "Saved Attachments…"))
        }
        if message.isPending {
            actions.append(.init(id: "stop", title: "Stop Waiting"))
        }
        let text = message.summaryOf == nil ? message.text : "Automatic review of delegated results"
        return .init(id: message.id, text: message.retryOf == nil ? text : "", answer: message.answer.map(OrbieAgentCatalog.displayAnswer), activity: (message.activity ?? []).map(\.text), pending: message.isPending, issue: message.issue, actions: actions, activityIDs: message.activity?.map(\.id), source: .init(message.instance), completionTurn: message.completionTurn, recovery: message.recovery, delegationReports: message.delegationReports.isEmpty ? nil : message.delegationReports.map { $0.displayText(waitingForUser: waitingForUser) })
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
