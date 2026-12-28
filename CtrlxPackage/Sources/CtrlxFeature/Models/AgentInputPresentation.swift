import CtrlxCommon
import CtrlxNetworking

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

    static func supportsTerminalResponseForm(_ request: AgentResponseRequest) -> Bool {
        if case .askUserQuestion = request {
            return false
        }
        return true
    }

    static func showsResponseForm(
        for request: AgentResponseRequest,
        quickInputEnabled: Bool,
        keyboardActive: Bool
    ) -> Bool {
        guard supportsTerminalResponseForm(request) else { return false }
        return showsResponseForm(
            isBlocking: request.isBlocking,
            quickInputEnabled: quickInputEnabled,
            keyboardActive: keyboardActive
        )
    }

    static func showsResponseForm(
        isBlocking: Bool,
        quickInputEnabled: Bool,
        keyboardActive: Bool
    ) -> Bool {
        isBlocking || (quickInputEnabled && !keyboardActive)
    }

    @MainActor
    static func showsWorkflowBanner(
        for status: AgentWorkflowPaneStatus,
        showingBlockingResponseForm: Bool
    ) -> Bool {
        guard AgentWorkflowContinuationBanner.shouldDisplay(for: status) else { return false }
        if showingBlockingResponseForm, status.canContinueInterruptedStep != true, status.status == .paused, status.needsAttention {
            return false
        }
        return true
    }
}
