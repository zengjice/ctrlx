import CtrlxCommon

enum AgentInputPresentation {
    static func defersHomeGesture(
        isViewVisible: Bool,
        visibleWindow: TmuxWindow?,
        activePaneID: String?,
        chatPaneIDs: Set<String>
    ) -> Bool {
        guard isViewVisible, let activePaneID, chatPaneIDs.contains(activePaneID) else { return false }
        return visibleWindow?.panes.contains { $0.paneId == activePaneID } == true
    }

    static func showsResponseForm(
        isBlocking: Bool,
        quickInputEnabled: Bool,
        keyboardActive: Bool
    ) -> Bool {
        isBlocking || (quickInputEnabled && !keyboardActive)
    }
}
