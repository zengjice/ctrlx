import Foundation
import Testing
@testable import CtrlxNetworking

struct AgentWorkflowNotificationCopyTests {
    @Test(arguments: [AgentWorkflowNotification.Kind.completed, .attention])
    func subtitleCapturesRunParticipants(kind: AgentWorkflowNotification.Kind) throws {
        var run = run(names: ["bugfix dev", "bugfix review"])
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: kind)
        run.instances[0].displayName = "Renamed after notification"

        #expect(event.subtitle == "bugfix dev · bugfix review")
        #expect(event.title == "Bugfix · \(kind == .completed ? "Workflow completed" : "Needs attention")")
        #expect(event.body == "Round 1")
        #expect(try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONEncoder().encode(event)) == event)
    }

    @Test
    func olderSavedNotificationsRemainReadable() throws {
        let run = run(names: ["Developer"])
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        json.removeValue(forKey: "subtitle")
        let oldEvent = try JSONDecoder().decode(AgentWorkflowNotification.self, from: JSONSerialization.data(withJSONObject: json))

        #expect(oldEvent.subtitle == nil)
        #expect(oldEvent.target == event.target)
        #expect(oldEvent.title == event.title && oldEvent.body == event.body)
    }

    @Test(arguments: [[], [" \n"]] as [[String]])
    func noParticipantNamesOmitsSubtitle(names: [String]) {
        let run = run(names: names)
        #expect(AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .completed).subtitle == nil)
    }

    @Test
    func longParticipantNamesStayWithinPushBudget() throws {
        let run = run(names: [" 开发者 ", String(repeating: "👩🏽‍💻审查", count: 100)])
        let event = AgentWorkflowNotification(run: run, hostID: run.definition.hostID, kind: .attention)
        let subtitle = try #require(event.subtitle)
        #expect(subtitle.hasPrefix("开发者 · 👩🏽‍💻审查"))
        #expect(subtitle.hasSuffix("…"))
        #expect(subtitle.utf8.count <= NotificationContent.maximumContextSubtitleBytes)
    }

    private func run(names: [String]) -> AgentWorkflowRun {
        let hostID = UUID()
        let node = AgentWorkflowNode(name: "Task", content: .init(text: "Done"))
        return AgentWorkflowRun(
            definition: .init(name: "Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
            instances: names.enumerated().map { index, name in
                .init(
                    hostID: hostID, pluginID: "codex", processID: Int32(100 + index), processRuntimeID: "runtime-\(index)",
                    workspacePane: .init(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%\(index)", conversationID: "native-\(index)", displayName: name, workingDirectory: "/work",
                    capabilities: nil, readiness: .ready
                )
            }, createdAt: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600)
        )
    }
}
