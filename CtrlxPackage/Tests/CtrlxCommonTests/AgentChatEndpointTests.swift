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

extension AgentChatEndpointTests {
    @Test
    func pagePreviewIsIsolatedAndDoesNotRestoreActions() throws {
        let cache = AgentChatPageCache()
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: workspace, paneID: "%1", conversationID: "native", displayName: "dev", workingDirectory: "/repo", capabilities: nil, readiness: .ready)
        var pane = PaneState(paneId: "%1", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "runtime"), claudeSessionID: "native")
        pane.workspaceIdentity = workspace
        let target = try #require(AgentChatEndpoint.target(pane: pane))
        let epoch = UUID()
        func endpoint(_ route: String, generation: UUID) -> AgentChatEndpoint {
            .init(id: route, title: "test", pane: { pane }, target: target, connected: { true }, supported: { true }, generation: { generation }) { _ in
                throw AgentWorkflowError("A preview must not contact the Host")
            }
        }
        let original = endpoint("route", generation: epoch)
        var page = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
        page.messages = [.init(id: UUID(), text: "old", answer: "answer")]
        page.historyPageID = UUID()
        page.form = .init(requestID: "pending", request: .permission(.init(title: "Edit", description: "Test")))
        page.pendingMessage = .init(id: UUID(), instance: instance)
        page.workflowID = UUID()
        cache.save(page, for: original)
        let preview = try #require(cache.latest(for: original))
        #expect(preview.messages == page.messages && preview.historyPageID == page.historyPageID)
        #expect(preview.form == nil && preview.workflowID == nil && preview.pendingMessage == nil)
        #expect(cache.latest(for: endpoint("another", generation: epoch)) == nil)
        #expect(cache.latest(for: endpoint("route", generation: UUID())) == nil)
        pane.agentSession?.processRuntimeID = "other"
        #expect(cache.latest(for: original) == nil)
        pane.agentSession?.processRuntimeID = "runtime"
        pane.claudeSessionID = "changed"
        #expect(cache.latest(for: original) == nil)
        pane.claudeSessionID = "native"
        page.historyInvalidated = true
        cache.save(page, for: original)
        #expect(cache.latest(for: original) == nil)
    }

    @Test
    func samePageReturnsOnlyControlsAndReattachesVerifiedHistory() async throws {
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "native", displayName: "dev", workingDirectory: "/repo", capabilities: nil, readiness: .ready)
        let target = AgentChatTarget(workspacePane: instance.workspacePane, pluginID: instance.pluginID, conversationID: instance.conversationID)
        var original = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
        original.messages = [.init(id: UUID(), text: "question", answer: String(repeating: "answer", count: 500))]
        original.historyPageID = UUID()
        original.historyRevision = UUID()
        original.historyGeneration = UUID()
        original.olderPageBeforeID = original.messages.first?.id
        var updated = original
        updated.messages = []
        updated.olderPageBeforeID = nil
        updated.historyUnchanged = true
        updated.pendingQuestionCount = 1
        var reply = AgentChatResponse(hostID: instance.hostID)
        reply.snapshot = updated
        reply.openTiming = .init(identifyMS: 8, historyMS: 2, totalMS: 20)
        let endpoint = AgentChatEndpoint(id: "host", title: "test", target: target, connected: { true }, supported: { true }) { request in
            #expect(request.knownHistoryPage == original.historyPageID && request.observesHistory == true && request.measureOpen == true)
            #expect(request.expectedHostID == instance.hostID && request.expectedInstance == nil)
            return reply
        }
        let restored = try await endpoint.request(.snapshot(endingBefore: nil), previousPage: original, measureOpen: true)
        #expect(restored.snapshot?.messages == original.messages)
        #expect(restored.snapshot?.olderPageBeforeID == original.olderPageBeforeID)
        #expect(restored.snapshot?.pendingQuestionCount == 1 && restored.snapshot?.historyUnchanged == nil)
        #expect(restored.openTiming?.totalMS == 20)
        reply.snapshot?.historyGeneration = UUID()
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.snapshot(endingBefore: nil), previousPage: original, measureOpen: true)
        }
    }
}

extension AgentChatEndpointTests {
    @Test
    func nativeDirectionsRequireCurrentPaneAndConnection() async throws {
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "runtime", workspacePane: workspace, paneID: "%1", conversationID: "native", displayName: "dev", workingDirectory: "/repo", capabilities: nil, readiness: .busy)
        var pane = PaneState(paneId: "%1", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex", processRuntimeID: "runtime"), claudeSessionID: "native")
        pane.workspaceIdentity = workspace
        let target = try #require(AgentChatEndpoint.target(pane: pane))
        var connected = true
        var keys: [TmuxKey] = []
        var snapshot = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
        snapshot.canNavigate = true
        snapshot.navigationSelection = .writer(instance.conversationID)
        let receivedAt = ContinuousClock.now
        let endpoint = AgentChatEndpoint(id: "route", title: "dev", pane: { pane }, target: target, connected: { connected }, supported: { true }, navigate: { key, source, selection, receipt in
            #expect(source == instance && receipt == receivedAt)
            #expect(selection == .writer(instance.conversationID))
            keys.append(key)
        }) { _ in
            Issue.record("Native keys must use the terminal path")
            return .init(hostID: instance.hostID)
        }
        try await endpoint.sendNavigation(.down, snapshot: snapshot, receivedAt: receivedAt)
        try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt)
        #expect(keys == [.down, .up])
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.enter, snapshot: snapshot, receivedAt: receivedAt) }
        connected = false
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt) }
        connected = true
        pane.agentSession?.processRuntimeID = "replacement"
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt) }
        pane.agentSession?.processRuntimeID = instance.processRuntimeID
        pane.claudeSessionID = "replacement"
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt) }
        pane.claudeSessionID = instance.conversationID
        snapshot.canNavigate = nil
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt) }
        snapshot.canNavigate = true
        snapshot.navigationSelection = .writer(instance.conversationID)
        snapshot.navigationSelection = nil
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt) }
        snapshot.navigationSelection = .writer(instance.conversationID)
        snapshot.workflowID = UUID()
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: receivedAt) }
        #expect(keys.count == 2)
    }
}

extension AgentChatEndpointTests {
    @Test(arguments: ["codex", "traex", "antigravity"])
    func firstConversationNavigationNormalizesMissingID(plugin: String) async throws {
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: plugin, processID: 42, processRuntimeID: "runtime", workspacePane: workspace, paneID: "%1", conversationID: "", displayName: "test", workingDirectory: "/repo", capabilities: nil, readiness: .unavailable)
        var pane = PaneState(paneId: "%1", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: plugin, processRuntimeID: "runtime"), claudeSessionID: nil)
        pane.workspaceIdentity = workspace
        var keys: [TmuxKey] = []
        var snapshot = AgentChatSnapshot(hostID: instance.hostID, instance: instance)
        snapshot.canNavigate = true
        snapshot.navigationSelection = .writer(instance.conversationID)
        let endpoint = try AgentChatEndpoint(id: "test", title: "test", pane: { pane }, target: #require(AgentChatEndpoint.target(pane: pane)), connected: { true }, supported: { true }, navigate: { key, _, _, _ in keys.append(key) }) { _ in .init(hostID: instance.hostID) }
        try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: .now)
        try await endpoint.sendNavigation(.down, snapshot: snapshot, receivedAt: .now)
        pane.claudeSessionID = "allocated"
        await #expect(throws: AgentWorkflowError.self) { try await endpoint.sendNavigation(.up, snapshot: snapshot, receivedAt: .now) }
        #expect(keys == [.up, .down])
    }
}
