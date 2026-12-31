@testable import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentRuntimeCatalogTests {
    private func observation() -> AgentWorkflowObservation {
        .init(
            pluginID: "codex", processID: 101, processRuntimeID: "501:101:100:0",
            workspacePane: .init(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1", conversationID: "", displayName: "Developer", workingDirectory: "/fixture",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
    }

    @Test
    func confirmedConversationIsSeededWithoutTrustingOldReadiness() async throws {
        let observed = observation()
        let catalog = AgentRuntimeCatalog(hostID: UUID(), scan: { _ in [observed] })
        let original = try #require(await catalog.snapshot(refresh: true).first)
        var confirmed = original
        confirmed.conversationID = "accepted-conversation"
        await catalog.seedConfirmedConversations([confirmed])
        let seeded = try #require(await catalog.snapshot().first)
        #expect(seeded.conversationID == confirmed.conversationID)
        #expect(seeded.id == original.id && seeded.matchesProcess(original))
        #expect(seeded.readiness == .unavailable)
        await #expect(throws: AgentWorkflowCatalogChanged.self) { try await catalog.snapshot(refresh: true) }
        #expect(try await catalog.snapshot() == [seeded], "A stale scan must not erase the confirmed identity")
    }

    @Test(arguments: ["conversation", "process", "runtime", "pane", "server", "plugin"])
    func seedingCannotReplaceAnotherConfirmedIdentity(change: String) async throws {
        var observed = observation()
        if change == "conversation" {
            observed.conversationID = "newer-conversation"
        }
        let initial = observed
        let catalog = AgentRuntimeCatalog(hostID: UUID(), scan: { _ in [initial] })
        let original = try #require(await catalog.snapshot(refresh: true).first)
        var stale = AgentWorkflowObservation(original)
        stale.conversationID = "old-conversation"
        switch change {
        case "process": stale.processID += 1
        case "runtime": stale.processRuntimeID = "another-runtime"
        case "pane": stale.workspacePane.paneID = UUID()
        case "server": stale.workspacePane.serverID = "another-server"
        case "plugin": stale.pluginID = "claude-code"
        default: break
        }
        await catalog.seedConfirmedConversations([stale.instance(hostID: original.hostID, id: original.id)])
        #expect(try await catalog.snapshot() == [original])
    }
}
