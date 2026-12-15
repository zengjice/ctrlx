import CtrlxCommon
import CtrlxNetworking
import Testing
@testable import CtrlxFeature

@Suite("Agent input presentation")
struct AgentInputPresentationTests {
    @Test("Disconnecting clears Home protection without losing the selection needed after reconnect")
    @MainActor
    func disconnectAndReconnect() throws {
        let store = RoomStore()
        let pane = PaneState(paneId: "%1", sessionName: "work")
        let snapshot = SessionStateMessage(pairId: "host", paneStates: [pane.paneId: pane])
        store.handleStateUpdate(snapshot)
        let window = try #require(store.windows(for: "host").first)
        let activePaneID = pane.paneId
        let chatPaneIDs: Set<String> = [activePaneID]
        #expect(AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: activePaneID, chatPaneIDs: chatPaneIDs
        ))

        store.clearRooms(for: "host")
        #expect(store.windows(for: "host").isEmpty)
        #expect(WindowSelectionReconciliation.resolve(
            selectedWindowId: window.id, candidates: [], selectedPaneId: activePaneID
        ) == .unchanged)
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: store.windows(for: "host").first,
            activePaneID: activePaneID, chatPaneIDs: chatPaneIDs
        ))

        store.handleStateUpdate(snapshot)
        let restored = try #require(store.windows(for: "host").first)
        #expect(AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: restored,
            activePaneID: activePaneID, chatPaneIDs: chatPaneIDs
        ))
    }

    @Test("A surviving window cannot use a removed pane's Chat preference")
    func removedPane() throws {
        let window = try #require(TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work"),
        ]).first)
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: "%2", chatPaneIDs: ["%1", "%2"]
        ))
    }

    @Test("Only the focused Chat split pane protects the Home gesture", arguments: ["%1", "%2", nil] as [String?])
    func focusedSplitPane(activePaneID: String?) throws {
        let window = try #require(TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work", isActive: true),
            PaneState(paneId: "%2", sessionName: "work", paneIndex: 1),
        ]).first)
        #expect(AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: activePaneID, chatPaneIDs: ["%2"]
        ) == (activePaneID == "%2"))
    }

    @Test("Hidden screens, resource tabs and Terminal mode keep the system default")
    func otherSurfaces() throws {
        let window = try #require(TmuxWindow.groupPanes([
            PaneState(paneId: "%1", sessionName: "work"),
        ]).first)
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: false, visibleWindow: window,
            activePaneID: "%1", chatPaneIDs: ["%1"]
        ))
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: nil,
            activePaneID: "%1", chatPaneIDs: ["%1"]
        ))
        #expect(!AgentInputPresentation.defersHomeGesture(
            isViewVisible: true, visibleWindow: window,
            activePaneID: "%1", chatPaneIDs: []
        ))
    }

    @Test("Quick input follows its setting and keyboard mode")
    func quickInputVisibility() {
        #expect(!AgentInputPresentation.showsResponseForm(
            isBlocking: false,
            quickInputEnabled: false,
            keyboardActive: false
        ))
        #expect(AgentInputPresentation.showsResponseForm(
            isBlocking: false,
            quickInputEnabled: true,
            keyboardActive: false
        ))
        #expect(!AgentInputPresentation.showsResponseForm(
            isBlocking: false,
            quickInputEnabled: true,
            keyboardActive: true
        ))
    }

    @Test("Blocking forms remain visible in every input mode")
    func blockingFormVisibility() {
        #expect(AgentInputPresentation.showsResponseForm(
            isBlocking: true,
            quickInputEnabled: false,
            keyboardActive: true
        ))
        #expect(AgentInputPresentation.showsResponseForm(
            isBlocking: true,
            quickInputEnabled: true,
            keyboardActive: false
        ))
    }
}
