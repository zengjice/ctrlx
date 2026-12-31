import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

#if os(macOS)
    import AppKit
#endif

@MainActor
struct AgentRestartAvailabilityTests {
    @Test("Restart support is Host scoped and cleared on downgrade or disconnect")
    func capabilityGate() {
        let store = RoomStore()
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: true) != nil)
        store.handleStateUpdate(.init(pairId: "one", paneStates: [:], supportsAgentRestart: true))
        store.handleStateUpdate(.init(pairId: "two", paneStates: [:]))
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: true) == nil)
        #expect(store.agentRestartUnavailableReason(hostID: "two", isConnected: true) != nil)
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: false) != nil)
        store.handleStateUpdate(.init(pairId: "one", paneStates: [:]))
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: true) != nil)
        store.handleStateUpdate(.init(pairId: "one", paneStates: [:], supportsAgentRestart: true))
        store.clearRooms(for: "one")
        #expect(!store.hostsSupportingAgentRestart.contains("one"))
    }

    @Test("Logout requires its own capability even when the Host can restart")
    func logoutCapabilityGate() {
        let store = RoomStore()
        store.handleStateUpdate(.init(pairId: "one", paneStates: [:], supportsAgentRestart: true, supportsAgentLogout: true))
        store.handleStateUpdate(.init(pairId: "two", paneStates: [:], supportsAgentRestart: true))
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: true, logoutBeforeResume: true) == nil)
        #expect(store.agentRestartUnavailableReason(hostID: "two", isConnected: true) == nil)
        #expect(store.agentRestartUnavailableReason(hostID: "two", isConnected: true, logoutBeforeResume: true) != nil)
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: false, logoutBeforeResume: true) != nil)
        store.handleStateUpdate(.init(pairId: "one", paneStates: [:], supportsAgentRestart: true))
        #expect(store.agentRestartUnavailableReason(hostID: "one", isConnected: true, logoutBeforeResume: true) != nil)
        store.handleStateUpdate(.init(pairId: "one", paneStates: [:], supportsAgentRestart: true, supportsAgentLogout: true))
        store.clearRooms(for: "one")
        #expect(!store.hostsSupportingAgentLogout.contains("one"))
    }

    #if os(macOS)
        init() {
            // NSMenu dispatches actions through NSApp even in a standalone test run.
            _ = NSApplication.shared
        }

        private func isRed(_ item: NSMenuItem) -> Bool {
            item.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed
        }

        @Test("pi supports Exit and Resume without advertising provider logout")
        func piMenuTargets() throws {
            let pane = PaneState(
                paneId: "%1",
                sessionName: "work",
                currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "pi", processRuntimeID: "pi-process"),
                claudeSessionID: UUID().uuidString,
                workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            )
            var chosen: RestartAgentSession?
            let resume = makeNSMenu(items: AgentRestartMenu(panes: [pane], choose: { chosen = $0 }).contextMenuItems)
            #expect(try #require(resume.items.first).isEnabled)
            resume.performActionForItem(at: 0)
            #expect(chosen?.source.pluginID == "pi")
            let logout = makeNSMenu(items: AgentRestartMenu(panes: [pane], logoutBeforeResume: true, choose: { _ in Issue.record("Unexpected logout") }).contextMenuItems)
            let parent = try #require(logout.items.first)
            let explanation = try #require(parent.submenu?.items.first)
            #expect(!explanation.isEnabled && explanation.title.contains("terminal"))
            #expect(isRed(parent))
        }

        @Test("A verified Agent has a direct action; shells and pending restarts cannot trigger it", arguments: [false, true])
        func menuTargets(logout: Bool) throws {
            var pane = PaneState(paneId: "%1", sessionName: "work", currentPath: "/repo", workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
            #expect(AgentRestartMenu(panes: [pane], logoutBeforeResume: logout, choose: { _ in }).contextMenuItems.isEmpty)
            pane.agentSession = .init(paneId: "%1", pluginID: "codex", processRuntimeID: "original")
            pane.claudeSessionID = UUID().uuidString
            var chosen: RestartAgentSession?
            let menu = makeNSMenu(items: AgentRestartMenu(panes: [pane], logoutBeforeResume: logout, choose: { chosen = $0 }).contextMenuItems)
            let item = try #require(menu.items.first)
            #expect(item.isEnabled)
            #expect(item.title == (logout ? "Log Out and Log In" : "Exit and Resume"))
            #expect(isRed(item) == logout)
            menu.performActionForItem(at: 0)
            #expect(chosen?.source.paneID == "%1" && chosen?.source.sessionID == pane.claudeSessionID)
            #expect(chosen?.logoutBeforeResume == logout)
            let firstRequestID = try #require(chosen?.requestID)
            menu.performActionForItem(at: 0)
            #expect(chosen?.requestID != firstRequestID)
            let busy = makeNSMenu(items: AgentRestartMenu(panes: [pane], busyPaneIDs: ["%1"], logoutBeforeResume: logout, choose: { _ in }).contextMenuItems)
            #expect(try !#require(busy.items.first).isEnabled)
            let unavailable = makeNSMenu(items: AgentRestartMenu(panes: [pane], unavailableReason: "Update this Host", logoutBeforeResume: logout, choose: { _ in }).contextMenuItems)
            let parent = try #require(unavailable.items.first)
            #expect(isRed(parent) == logout)
            let child = try #require(parent.submenu?.items.first)
            #expect(!child.isEnabled)
            #expect(isRed(child) == logout)
        }

        @Test("Every source in the logout submenu is red and targets the chosen pane", arguments: [false, true])
        func multipleSources(logout: Bool) throws {
            let panes = (1...2).map { index -> PaneState in
                var pane = PaneState(paneId: "%\(index)", sessionName: "work", paneIndex: index - 1, currentPath: "/repo", workspaceIdentity: .init(serverID: "12:34", sessionID: UUID(), windowID: UUID(), paneID: UUID()))
                pane.agentSession = .init(paneId: pane.paneId, pluginID: "codex", processRuntimeID: "original-\(index)")
                pane.claudeSessionID = UUID().uuidString
                return pane
            }
            var chosen: RestartAgentSession?
            let menu = makeNSMenu(items: AgentRestartMenu(panes: panes, logoutBeforeResume: logout, choose: { chosen = $0 }).contextMenuItems)
            let parent = try #require(menu.items.first)
            #expect(isRed(parent) == logout)
            let children = try #require(parent.submenu)
            #expect(children.items.count == 2)
            #expect(children.items.allSatisfy { isRed($0) == logout })
            children.performActionForItem(at: 1)
            #expect(chosen?.source.paneID == "%2")
            #expect(chosen?.logoutBeforeResume == logout)
        }
    #endif
}
