import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon

@MainActor
struct AgentChatEndpointTests {
    @Test
    func waitsForCapabilitiesBeforeSending() async throws {
        let target = AgentChatTarget(workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "codex", conversationID: "native")
        var ready = false, supported = false, calls = 0
        let endpoint = AgentChatEndpoint(id: "host", title: "dev", target: target, connected: { true }, supported: { supported }, ready: { ready }) { _ in
            calls += 1
            return .init(hostID: UUID())
        }
        do { _ = try await endpoint.request(.snapshot(endingBefore: nil))
            Issue.record("Unknown capabilities must wait")
        } catch { #expect(error.localizedDescription.contains("Waiting")) }
        #expect(calls == 0)
        ready = true
        do { _ = try await endpoint.request(.snapshot(endingBefore: nil))
            Issue.record("Confirmed old Hosts must be rejected")
        } catch { #expect(error.localizedDescription.contains("Update")) }
        #expect(calls == 0)
        supported = true
        _ = try await endpoint.request(.snapshot(endingBefore: nil))
        #expect(calls == 1)
    }

    @Test
    func draftNamespacesPreserveOrbieAndKeepAgentConversationsSeparate() {
        let preferences = PreferencesService.inMemory()
        let orbie = OrbieChatDrafts(preferences: preferences)
        let tabs = ChatDrafts(preferences: preferences, namespace: "agent.chat.draft.")
        orbie.setText("Orbie draft", host: "host", conversation: "native")
        tabs.setText("Agent draft", host: "host", conversation: "native")
        #expect(orbie.draft(host: "host", conversation: "native").text == "Orbie draft")
        #expect(tabs.draft(host: "host", conversation: "native").text == "Agent draft")
        #expect(tabs.draft(host: "other-host", conversation: "native").text.isEmpty)
        #expect(tabs.draft(host: "host", conversation: "other-native").text.isEmpty)
        #expect(ChatDrafts(preferences: preferences, namespace: "agent.chat.draft.").draft(host: "host", conversation: "native").text == "Agent draft")
    }

    @Test
    func rejectsResponsesFromAnotherHostOrConversation() async throws {
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "native", displayName: "dev", workingDirectory: "/repo", capabilities: nil, readiness: .ready)
        let target = AgentChatTarget(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID)
        let wrongHost = AgentChatEndpoint(id: "route", title: "dev", target: target, connected: { true }, supported: { true }) { _ in .init(hostID: UUID()) }
        await #expect(throws: AgentWorkflowError.self) { try await wrongHost.request(.receipt(UUID()), instance: instance) }
        var replacement = instance
        replacement.conversationID = "replacement"
        var response = AgentChatResponse(hostID: instance.hostID)
        response.snapshot = .init(hostID: instance.hostID, instance: replacement)
        let wrongConversation = AgentChatEndpoint(id: "route", title: "dev", target: target, connected: { true }, supported: { true }) { _ in response }
        await #expect(throws: AgentWorkflowError.self) { try await wrongConversation.request(.snapshot(endingBefore: nil), instance: instance) }
    }

    @Test
    func discoveryPinsHostWithoutReusingAnOldProcessBinding() async throws {
        let hostID = UUID()
        let target = AgentChatTarget(workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()), pluginID: "codex", conversationID: nil)
        var response = AgentChatResponse(hostID: hostID)
        let endpoint = AgentChatEndpoint(id: "route", title: "dev", target: target, connected: { true }, supported: { true }) { request in
            #expect(request.expectedHostID == hostID && request.expectedInstance == nil)
            return response
        }
        _ = try await endpoint.request(.snapshot(endingBefore: nil), hostID: hostID)
        response = .init(hostID: UUID())
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.request(.snapshot(endingBefore: nil), hostID: hostID) }
    }
}
