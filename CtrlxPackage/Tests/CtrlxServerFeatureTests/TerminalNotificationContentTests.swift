import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerFeature

struct TerminalNotificationContentTests {
    @Test
    func scheduledFailurePreservesBotAcrossPushAndDesktopNotifications() throws {
        let target = OrbiterNotificationTarget(hostID: UUID(), botID: UUID())
        let push = NotificationContent(title: "Bot", body: "Unavailable", eventType: "orbie.scheduled", pairId: "office", orbiter: target)
        #expect(push.forPeer(supportsStableAgentNotifications: false).orbiter == nil)
        let payload = try JSONEncoder().encode(push.forPeer(supportsStableAgentNotifications: true))
        let decoded = try JSONDecoder().decode(NotificationContent.self, from: payload)
        #expect(decoded.orbiter == target && decoded.agentID == nil)
        let live = AgentNotificationMessage(pairId: "office", sessionId: nil, title: decoded.title, body: decoded.body, timestamp: decoded.timestamp, eventType: decoded.eventType, orbiter: decoded.orbiter)
        let received = try JSONDecoder().decode(AgentNotificationMessage.self, from: JSONEncoder().encode(live)).withPairId("viewer")
        let notice = AgentNotificationPresentation(title: received.title, body: received.body, paneState: nil, eventType: received.eventType, orbiter: received.orbiter)
        let content = TerminalNotificationService.content(paneId: "system", notification: notice, hostId: received.pairId)
        #expect(OrbiterNotificationTarget(userInfo: content.userInfo) == target)
        #expect(AgentID(notificationUserInfo: content.userInfo) == nil)
    }

    @Test(arguments: ["agent.question", "agent.approval"])
    func workflowHumanAttentionKeepsWorkflowCopyAndAgentNavigation(type: String) {
        let target = AgentWorkflowNotificationTarget(hostID: UUID(), runID: UUID(), eventID: UUID())
        let agent = AgentID(hostID: target.hostID, paneID: UUID())
        let presentation = AgentNotificationPresentation(
            title: "Bugfix · Review", subtitle: "Needs your answer", body: "Which directory?",
            paneState: .init(paneId: "%7", sessionName: "work", windowName: "agent"),
            agentID: agent, eventType: type, workflow: target
        )
        let content = TerminalNotificationService.content(paneId: "%7", notification: presentation, hostId: "office")
        #expect(content.title == "Bugfix · Review")
        #expect(content.subtitle == "Needs your answer")
        #expect(content.threadIdentifier == NotificationDelivery.threadIdentifier(target))
        #expect(AgentID(notificationUserInfo: content.userInfo) == agent)
        #expect(!NotificationDelivery.isWorkflow(userInfo: content.userInfo))
    }

    @Test(arguments: [nil, "host-a"] as [String?], ["Session Idle", "Permission: Bash", "Codex wants answers"])
    func nativeContentPreservesContextStatusAndRouting(hostID: String?, title: String) {
        let presentation = AgentNotificationPresentation(
            title: title, body: "intelligence-ui: Task details",
            paneState: PaneState(
                paneId: "%3", sessionName: "work", windowName: "review",
                agentSession: AgentSession(paneId: "%3", detectedProjectPath: "/Projects/intelligence-ui")
            )
        )
        let content = TerminalNotificationService.content(paneId: "%3", notification: presentation, hostId: hostID)

        #expect(content.title == "work · review")
        #expect(content.subtitle == (title == "Session Idle" ? "Finished" : title))
        #expect(content.body == "Task details")
        #expect(content.categoryIdentifier == "terminalNotification")
        #expect(content.userInfo["paneId"] as? String == "%3")
        #expect(content.userInfo["hostId"] as? String == hostID)
    }

    @Test
    func notificationsWithoutPaneMetadataKeepTheirOriginalCopy() {
        let presentation = AgentNotificationPresentation(title: "Custom alert", body: "Original body", paneState: nil)
        let content = TerminalNotificationService.content(paneId: "system", notification: presentation, hostId: nil)
        #expect(content.title == "Custom alert")
        #expect(content.subtitle.isEmpty)
        #expect(content.body == "Original body")
        #expect(content.userInfo["paneId"] as? String == "system")
        #expect(content.userInfo["hostId"] == nil)
    }

    @Test(arguments: [nil, "host-a"] as [String?])
    func workflowCompletionIsExplicitEvenWithoutPaneMetadata(hostID: String?) {
        let workflow = AgentNotificationPresentation(
            title: "Workflow completed", body: "Review", paneState: nil, eventType: NotificationDelivery.workflowCompletionEventType
        )
        let ordinary = AgentNotificationPresentation(title: "Finished", body: "Agent reply", paneState: nil)
        let completion = TerminalNotificationService.content(paneId: "system", notification: workflow, hostId: hostID)
        let fallback = TerminalNotificationService.content(paneId: "system", notification: ordinary, hostId: hostID)
        #expect(NotificationDelivery.isWorkflowCompletion(userInfo: completion.userInfo))
        #expect(!NotificationDelivery.isWorkflowCompletion(userInfo: fallback.userInfo))
        #expect(fallback.userInfo["hostId"] as? String == hostID)
    }

    @Test
    func workflowNotificationCarriesRunIdentityWithoutAnAgentTarget() {
        let target = AgentWorkflowNotificationTarget(hostID: UUID(), runID: UUID(), eventID: UUID())
        let presentation = AgentNotificationPresentation(title: "Workflow completed", body: "Review", paneState: nil, eventType: NotificationDelivery.workflowCompletionEventType, workflow: target)
        let content = TerminalNotificationService.content(paneId: "system", notification: presentation, hostId: "office")
        #expect(AgentWorkflowNotificationTarget(userInfo: content.userInfo) == target)
        #expect(content.userInfo["hostId"] as? String == "office")
        #expect(AgentID(notificationUserInfo: content.userInfo) == nil)
    }

    @Test
    func acceptanceLogRetainsEventStatusAndHostRouting() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-notification-\(UUID()).log")
        defer { try? FileManager.default.removeItem(at: log) }
        let presentation = AgentNotificationPresentation(
            title: "Permission: Bash", body: "work: Needs approval",
            paneState: PaneState(paneId: "%3", sessionName: "work", windowName: "review")
        )
        TerminalNotificationService.e2eTest(logPath: log.path).showNotification("%3", presentation, "host-a")
        #expect(try String(contentsOf: log, encoding: .utf8) == "%3|work · review|Permission: Bash\nNeeds approval|host-a\n")
    }
}
