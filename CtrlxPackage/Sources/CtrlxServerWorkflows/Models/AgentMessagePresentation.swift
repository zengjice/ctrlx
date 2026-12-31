import CtrlxServerCore
import CtrlxCore
import CtrlxNetworking
import Foundation

package enum AgentMessagePresentation {
    private static func actions(
        for message: AgentMessage,
        rawAnswer: String?,
        agentTitles: [String: String],
        offersGiveToOrbie: Bool,
        botPolicy: OrbiterSuggestionPolicy?
    ) -> [RichChatMessage.Action] {
        var actions: [RichChatMessage.Action] = []
        if let rawAnswer {
            actions.append(.init(id: "copy", title: "Copy Reply"))
            if message.answer != nil {
                actions += botPolicy?.actions(for: message) ?? []
            }
            if offersGiveToOrbie, message.answer != nil {
                actions.append(.init(id: "give", title: "Give to Orbie…"))
            }
            for id in OrbieAgentCatalog.candidates(in: rawAnswer) {
                if let title = agentTitles[id] {
                    actions.append(.init(id: "orbiter:\(id)", title: title))
                }
            }
            for id in OrbieAgentCatalog.workflowCandidates(in: rawAnswer) {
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
        if message.isPending || message.recovery?.phase == .resending {
            actions.append(.init(id: "stop", title: "Stop Waiting"))
        }
        return actions
    }

    private static func userText(for message: AgentMessage) -> String {
        let text = message.summaryOf == nil ? message.text : "Automatic review of delegated results"
        return message.retryOf == nil ? text : ""
    }

    package static func make(
        _ message: AgentMessage,
        agentTitles: [String: String],
        offersGiveToOrbie: Bool,
        waitingForUser: [AgentWorkflowInstance] = [],
        botPolicy: OrbiterSuggestionPolicy? = nil
    ) -> RichChatMessage {
        let rawAnswer = message.answer
        let actions = actions(for: message, rawAnswer: rawAnswer, agentTitles: agentTitles, offersGiveToOrbie: offersGiveToOrbie, botPolicy: botPolicy)
        let reports = message.delegationReports.isEmpty ? nil : message.delegationReports.map { $0.displayText(waitingForUser: waitingForUser) }
        return .init(
            id: message.id,
            text: userText(for: message),
            answer: rawAnswer.map(OrbieAgentCatalog.displayAnswer),
            activity: (message.activity ?? []).map(\.text),
            pending: message.isPending,
            issue: message.issue,
            actions: actions,
            activityIDs: message.activity?.map(\.id),
            source: .init(message.instance),
            completionTurn: message.completionTurn,
            recovery: message.recovery,
            delegationReports: reports,
            isVerifiedBotReply: message.verifiedBotReply != nil
        )
    }

    /// Overlay role metadata onto a native history row verified to belong to `message`.
    package static func decorate(
        _ row: RichChatMessage,
        saved message: AgentMessage,
        agentTitles: [String: String],
        offersGiveToOrbie: Bool,
        waitingForUser: [AgentWorkflowInstance] = [],
        botPolicy: OrbiterSuggestionPolicy? = nil
    ) -> RichChatMessage {
        let rawAnswer = row.answer ?? message.answer
        let rawStarts = row.answer != nil ? row.answerSegmentStarts : nil
        let transformed = rawAnswer.map { OrbieAgentCatalog.displayAnswer($0, segmentStarts: rawStarts) }
        let actions = actions(for: message, rawAnswer: rawAnswer, agentTitles: agentTitles, offersGiveToOrbie: offersGiveToOrbie, botPolicy: botPolicy)
        let reports = message.delegationReports.isEmpty ? nil : message.delegationReports.map { $0.displayText(waitingForUser: waitingForUser) }
        return .init(
            id: message.id,
            text: userText(for: message),
            answer: transformed?.text,
            answerSegmentStarts: transformed?.segmentStarts,
            activity: row.activity,
            pending: message.isPending,
            issue: message.issue ?? row.issue,
            actions: actions,
            activityIDs: row.activityIDs,
            source: row.source,
            completionTurn: message.completionTurn ?? row.completionTurn,
            recovery: message.recovery,
            delegationReports: reports,
            isVerifiedBotReply: message.verifiedBotReply != nil
        )
    }
}

package enum AgentMessageFileContext {
    package static func resolve(saved: AgentWorkflowInstance, current: AgentWorkflowInstance, pane: PaneState) throws -> RepositoryFileContext {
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

extension AgentWorkflowInstance {
    /// Matches exact live binding and directory. Empty conversation IDs match only
    /// on both sides for engines that create their native conversation on first input.
    package func matchesExpectedSendTarget(_ expected: Self) -> Bool {
        guard workingDirectory == expected.workingDirectory else { return false }
        if conversationID.isEmpty, expected.conversationID.isEmpty {
            return AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: pluginID)
                && matchesProcess(expected)
        }
        guard !conversationID.isEmpty, !expected.conversationID.isEmpty else { return false }
        return matchesBinding(expected)
    }

    /// Matches a persisted delivery's recorded binding for same-UUID resend or receipt
    /// checks across first-input conversation binding, restart, or pane resume.
    package func matchesSavedReceiptTarget(_ expected: Self) -> Bool {
        guard hostID == expected.hostID, pluginID == expected.pluginID, workingDirectory == expected.workingDirectory else {
            return false
        }
        if matchesBinding(expected) || matchesConversation(expected) {
            return true
        }
        if expected.conversationID.isEmpty, matchesProcess(expected) {
            return true
        }
        return !conversationID.isEmpty && conversationID == expected.conversationID
    }
}
