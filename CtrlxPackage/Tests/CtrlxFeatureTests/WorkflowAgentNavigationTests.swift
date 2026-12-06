import CtrlxCommon
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

struct WorkflowAgentNavigationTests {
    @Test("Workflow steps select their pane even when another tab in the Room is already selected", arguments: [false, true])
    func selectsTargetOnce(split: Bool) throws {
        let (instance, catalog) = try fixture()
        let target = try #require(RoomNavigation.workflow(instance: instance, hostID: "office", catalog: catalog))
        let existing = RoomNavigation(sessionName: "work", hostId: "office", reference: target.reference)
        #expect(target != existing, "The Room's SwiftUI identity must change even within the same session")
        #expect(target.sessionName == "work" && target.hostId == "office")
        #expect(target.reference?.sessionID == instance.workspacePane.sessionID)
        #expect(!target.restoresSelection && target.orbieConversationID == nil)

        let other = WindowSelectionCandidate(windowId: "work:0", paneId: "%1", isActive: true, paneIDs: split ? ["%1", "%2"] : ["%1"])
        let targetWindow = WindowSelectionCandidate(windowId: "work:1", paneId: "%2", isActive: false)
        let candidates = split ? [other] : [other, targetWindow]
        #expect(WindowSelectionReconciliation.resolve(
            selectedWindowId: other.windowId, candidates: candidates,
            requestedPaneId: target.paneSelection?.paneID, selectedPaneId: "%1"
        ) == .select(windowId: split ? other.windowId : targetWindow.windowId, paneId: "%2"))
        var selection = InitialPaneSelection(paneID: target.paneSelection?.paneID)
        #expect(selection.resolve(candidates: []) == .unchanged && selection.isPending)
        #expect(selection.resolve(candidates: candidates) == .select(windowId: split ? other.windowId : targetWindow.windowId, paneId: "%2"))
        #expect(selection.resolve(candidates: candidates) == .unchanged && !selection.isPending)
    }

    @Test("Repeated step taps reopen the target after manual tab changes")
    func repeatedStep() throws {
        let (instance, catalog) = try fixture()
        let first = try #require(RoomNavigation.workflow(instance: instance, hostID: "office", catalog: catalog))
        let next = try #require(RoomNavigation.workflow(instance: instance, hostID: "office", catalog: catalog))
        #expect(first.paneSelection?.paneID == "%2" && next.paneSelection?.paneID == "%2")
        #expect(first.reference == next.reference)
        #expect(Set([first, next]).count == 2)
    }

    @Test("Workflow navigation rejects a stale Host, pane or catalog", arguments: ["offline", "pair", "host", "pane", "server"])
    func staleIdentity(reason: String) throws {
        let fixture = try fixture(catalogHostID: reason == "host" ? UUID() : nil)
        var instance = fixture.0
        let catalog = fixture.1
        switch reason {
        case "pane": instance.workspacePane.paneID = UUID()
        case "server": instance.workspacePane.serverID = "restarted"
        default: break
        }
        #expect(RoomNavigation.workflow(
            instance: instance, hostID: reason == "pair" ? "home" : "office", catalog: reason == "offline" ? nil : catalog
        ) == nil)
    }

    private func fixture(catalogHostID: UUID? = nil) throws -> (AgentWorkflowInstance, ViewerWorkspaceCatalog) {
        let hostID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "tmux", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instance = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 123, processRuntimeID: "123:start",
            workspacePane: identity, paneID: "%2", conversationID: "native", displayName: "work · Reviewer", workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let pane = PaneState(paneId: "%2", sessionName: "work", tmuxWindowId: "@2", workspaceIdentity: identity)
        let catalog = try #require(ViewerWorkspaceCatalog(state: .init(
            pairId: "office", paneStates: [pane.paneId: pane], workspaceIdentity: .init(hostID: catalogHostID ?? hostID, serverID: identity.serverID)
        )))
        return (instance, catalog)
    }
}
