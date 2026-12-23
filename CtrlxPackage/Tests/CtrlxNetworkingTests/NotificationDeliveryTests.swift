import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("iOS APNs notification delivery")
struct NotificationDeliveryTests {
    @Test("Run grouping replaces all its event kinds without crossing Hosts, pairs or runs")
    func runGrouping() {
        let first = AgentWorkflowNotificationTarget(hostID: UUID(), runID: UUID(), eventID: UUID())
        let next = AgentWorkflowNotificationTarget(hostID: first.hostID, runID: first.runID, eventID: UUID())
        let other = AgentWorkflowNotificationTarget(hostID: first.hostID, runID: UUID(), eventID: UUID())
        let otherHost = AgentWorkflowNotificationTarget(hostID: UUID(), runID: first.runID, eventID: UUID())
        var info: [AnyHashable: Any] = first.userInfo
        info["pairId"] = "office"
        #expect(NotificationDelivery.threadIdentifier(first) == NotificationDelivery.threadIdentifier(next))
        #expect(NotificationDelivery.matchesWorkflow(userInfo: info, pairID: "office", target: next))
        #expect(!NotificationDelivery.matchesWorkflow(userInfo: info, pairID: "home", target: next))
        #expect(!NotificationDelivery.matchesWorkflow(userInfo: info, pairID: "office", target: other))
        #expect(!NotificationDelivery.matchesWorkflow(userInfo: info, pairID: "office", target: otherHost))
        #expect(NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: ["eventType": "agent.approval"]))
        #expect(!NotificationDelivery.isWorkflow(userInfo: ["eventType": "agent.question"]))
    }

    @Test("Question metadata survives the APNs content round trip")
    func foregroundQuestion() throws {
        let content = NotificationContent(
            title: "cm · dev", body: "Which directory?", eventType: "agent.question",
            pairId: "office", paneId: "%7"
        )
        let decoded = try JSONDecoder().decode(NotificationContent.self, from: JSONEncoder().encode(content))
        #expect(decoded.action == nil)
        #expect(try NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: userInfo(for: decoded)))
    }

    @Test("Older Host structured questions alert even with cli.notify event type")
    func legacyStructuredQuestion() throws {
        let action = NotificationActionContext(
            sessionId: "%7", pluginId: "codex", requestId: "request",
            form: .askUserQuestion(.init(questions: [.init(
                id: "directory", question: "Which directory?",
                options: [.init(id: "current", label: "Current")], allowsFreeText: true
            )]))
        )
        let content = NotificationContent(
            title: "cm · dev", body: "Which directory?", eventType: "cli.notify",
            pairId: "office", paneId: "%7", action: action
        )
        let decoded = try JSONDecoder().decode(NotificationContent.self, from: JSONEncoder().encode(content))
        #expect(decoded.eventType == "cli.notify")
        #expect(try NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: userInfo(for: decoded)))
    }

    @Test("Permission requests alert while malformed contexts remain quiet")
    func nonQuestionActions() throws {
        let content = NotificationContent(
            title: "Permission", body: "Allow tool?", eventType: "cli.notify", pairId: "office",
            action: .init(sessionId: "%7", pluginId: "codex", requestId: "request", form: .permission(.init(alwaysSuggestionID: nil)))
        )
        #expect(try NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: userInfo(for: content)))
        let malformedContextIsVisible = NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: [
            "eventType": "cli.notify", NotificationUserInfoKey.actionContext: "invalid JSON",
        ])
        #expect(!malformedContextIsVisible)
    }

    @Test("Ordinary remote activity stays quiet in foreground", arguments: ["cli.notify", "badge.update", ""])
    func foregroundActivity(event: String) {
        #expect(!NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: ["eventType": event]))
    }

    @Test("Workflow completion keeps its type through both Viewer transports")
    func workflowCompletionRouting() throws {
        let type = NotificationDelivery.workflowCompletionEventType
        let content = NotificationContent(title: "Workflow completed", body: "Review", eventType: type, pairId: "office")
        let push = try JSONDecoder().decode(NotificationContent.self, from: JSONEncoder().encode(content.forPeer(supportsStableAgentNotifications: false)))
        #expect(try NotificationDelivery.isWorkflowCompletion(userInfo: userInfo(for: push)))

        let live = AgentNotificationMessage(pairId: content.pairId, sessionId: nil, title: content.title, body: content.body, timestamp: content.timestamp, eventType: type)
        let remote = try JSONDecoder().decode(AgentNotificationMessage.self, from: JSONEncoder().encode(live)).withPairId("remote-office")
        #expect(remote.eventType == type && remote.pairId == "remote-office")

        let legacy = Data(#"{"pairId":"office","title":"Finished","body":"Agent reply","timestamp":0}"#.utf8)
        #expect(try JSONDecoder().decode(AgentNotificationMessage.self, from: legacy).eventType == nil)
        #expect(!NotificationDelivery.isWorkflowCompletion(userInfo: ["pairId": "office", "eventType": "cli.notify"]))
    }

    @Test(arguments: [NotificationDelivery.workflowCompletionEventType, NotificationDelivery.workflowAttentionEventType])
    func workflowRoutesSurviveOldPeerNegotiationAndAlertInForeground(type: String) throws {
        let target = AgentWorkflowNotificationTarget(hostID: UUID(), runID: UUID(), eventID: UUID())
        let content = NotificationContent(title: "Workflow", body: "Review", eventType: type, pairId: "office", workflow: target)
        let decoded = try JSONDecoder().decode(NotificationContent.self, from: JSONEncoder().encode(content.forPeer(supportsStableAgentNotifications: false)))
        #expect(decoded.workflow == target && decoded.agentID == nil)
        #expect(AgentWorkflowNotificationTarget(userInfo: target.userInfo) == target)
        #expect(NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: ["eventType": type]))
        let live = AgentNotificationMessage(pairId: "office", sessionId: nil, title: content.title, body: content.body, timestamp: content.timestamp, eventType: type, workflow: target)
        let remote = try JSONDecoder().decode(AgentNotificationMessage.self, from: JSONEncoder().encode(live)).withPairId("authenticated-route")
        #expect(remote.workflow == target && remote.pairId == "authenticated-route")
        #expect(AgentWorkflowNotificationTarget(userInfo: ["workflowRunID": UUID().uuidString]) == nil)
    }

    @Test("R4: Awaiting workflow reply downgrades to workflow attention when stable Agent identity is stripped")
    func awaitingWorkflowReplyCapabilityNegotiationFallback() throws {
        let hostID = UUID()
        let agent = AgentID(hostID: hostID, paneID: UUID())
        let target = AgentWorkflowNotificationTarget(hostID: hostID, runID: UUID(), eventID: UUID())
        let content = NotificationContent(
            title: "Waiting for reply · Bugfix",
            subtitle: "Office Mac · Initial development · Developer",
            body: "Which option do you prefer?",
            eventType: "agent.question",
            pairId: "office",
            paneId: "%2",
            agentID: agent,
            workflow: target
        )

        // Supported peer keeps stable Agent identity and agent.question routing.
        let supported = try JSONDecoder().decode(
            NotificationContent.self,
            from: JSONEncoder().encode(content.forPeer(supportsStableAgentNotifications: true))
        )
        #expect(supported.agentID == agent && supported.paneId == "%2" && supported.workflow == target)
        #expect(supported.eventType == "agent.question")
        #expect(try !NotificationDelivery.isWorkflow(userInfo: userInfo(for: supported)))

        // Unsupported peer strips Agent identity and falls back to workflow.attention while keeping run grouping.
        let unsupported = try JSONDecoder().decode(
            NotificationContent.self,
            from: JSONEncoder().encode(content.forPeer(supportsStableAgentNotifications: false))
        )
        #expect(unsupported.agentID == nil && unsupported.paneId == nil && unsupported.workflow == target)
        #expect(unsupported.eventType == NotificationDelivery.workflowAttentionEventType)
        let unsupportedInfo = try userInfo(for: unsupported)
        #expect(NotificationDelivery.isWorkflow(userInfo: unsupportedInfo))
        #expect(NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: unsupportedInfo))
        let unsupportedWorkflow = try #require(unsupported.workflow)
        #expect(NotificationDelivery.threadIdentifier(target) == NotificationDelivery.threadIdentifier(unsupportedWorkflow))

        // Re-advertising capability restores direct Agent routing on subsequent sends.
        let restored = content.forPeer(supportsStableAgentNotifications: true)
        #expect(restored.agentID == agent && restored.paneId == "%2" && restored.eventType == "agent.question")

        // Ordinary non-workflow questions and approvals preserve their event types when stripped.
        let ordinaryQuestion = NotificationContent(
            title: "Question", body: "Which path?", eventType: "agent.question",
            pairId: "office", paneId: "%2", agentID: agent
        ).forPeer(supportsStableAgentNotifications: false)
        #expect(ordinaryQuestion.agentID == nil && ordinaryQuestion.paneId == nil && ordinaryQuestion.eventType == "agent.question")

        let approval = NotificationContent(
            title: "Needs approval · Bugfix", body: "Allow Bash?", eventType: "agent.approval",
            pairId: "office", paneId: "%2", agentID: agent, workflow: target
        ).forPeer(supportsStableAgentNotifications: false)
        #expect(approval.agentID == nil && approval.paneId == nil && approval.eventType == "agent.approval")
    }

    @Test("Local question follow-ups and delivery failures remain visible")
    func localNotifications() {
        #expect(NotificationDelivery.shouldPresentInForeground(isRemote: false, userInfo: [:]))
        #expect(!NotificationDelivery.shouldPresentInForeground(isRemote: true, userInfo: [:]))
    }

    @Test("Dedupe follows stable targets across moves and never a reused raw ID")
    func notificationScope() {
        let agent = AgentID(hostID: UUID(), paneID: UUID())
        let other = AgentID(hostID: agent.hostID, paneID: UUID())
        func info(_ id: AgentID, _ pair: String, _ pane: String) -> [AnyHashable: Any] {
            var result: [AnyHashable: Any] = ["pairId": pair, "paneId": pane]
            for (key, value) in id.notificationUserInfo {
                result[key] = value
            }
            return result
        }
        let delivered = [info(agent, "home", "%0"), info(other, "home", "%0"), info(agent, "office", "%0"), info(agent, "home", "%9"), ["pairId": "home", "paneId": "%0"]]
        let replaced = delivered.indices.filter { NotificationDelivery.matchesAgent(userInfo: delivered[$0], pairId: "home", agentID: agent) }
        #expect(replaced == [0, 3])
    }

    /// Matches the NSE's decrypted metadata and JSON action-context representation.
    private func userInfo(for content: NotificationContent) throws -> [AnyHashable: Any] {
        var result: [AnyHashable: Any] = ["eventType": content.eventType]
        if let action = content.action {
            result[NotificationUserInfoKey.actionContext] = try String(decoding: JSONEncoder().encode(action), as: UTF8.self)
        }
        return result
    }
}
