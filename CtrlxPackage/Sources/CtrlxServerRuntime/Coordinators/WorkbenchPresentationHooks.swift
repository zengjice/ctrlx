#if os(macOS)
    import CtrlxServerWorkflows
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxServerCore
    import Foundation

    /// Lightweight UI presentation and recovery hooks injected by `CtrlxServerFeature`
    /// into `AppCoordinator` (`CtrlxServerRuntime`) so Runtime stays free of SwiftUI,
    /// `DetachedTerminalWindows`, `WorkspaceViewerRecovery`, and `WorkspaceRecoveryPresentationMapper`.
    @MainActor
    package struct WorkbenchPresentationHooks {
        package var clearMainPendingPaneSelection: () -> Void = { }

        package var revealNotificationSelection: (
            _ selection: PendingMenuBarSelection,
            _ localPanes: [PaneInfo],
            _ remoteSessions: RoomStore?,
            _ openMain: () -> Void
        ) -> UUID? = { _, _, _, openMain in
            openMain()
            return nil
        }

        package var hasDetachedWorkspace: (_ workspaceID: UUID) -> Bool = { _ in false }

        package var focusNativeWindow: (_ workspaceID: UUID?, _ activate: () -> Void) -> Void = { _, activate in
            activate()
        }

        package var updateViewerRecovery: (_ state: SessionStateMessage) -> Void = { _ in }
        package var suspendViewerRecovery: (_ hostID: String) -> Void = { _ in }
        package var restoreViewerScenes: (_ scenes: [WorkspaceRecoveryScene]?) -> Void = { _ in }
        package var captureViewerScenes: () -> [WorkspaceRecoveryScene] = { [] }
        package var retainViewerHosts: (_ hostIDs: Set<String>) -> Void = { _ in }

        package var captureLocalRecovery: (
            _ source: WorkspaceRecoverySnapshot,
            _ live: WorkspaceTmuxState,
            _ resourceRooms: [ResourceRoom],
            _ hostFileTabs: [HostFileTab],
            _ sharedLayouts: [String: SharedTerminalLayout],
            _ modelPreferences: AgentModelPreferences
        ) -> (scenes: [WorkspaceRecoveryScene], fileTabs: [WorkspaceRecoveryFileTab]) = { _, _, _, _, _, _ in
            ([], [])
        }

        package var presentLocalRecovery: (
            _ snapshot: inout WorkspaceRecoverySnapshot,
            _ live: WorkspaceTmuxState,
            _ resourceRooms: [ResourceRoom],
            _ hostFileTabs: [HostFileTab],
            _ modelPreferences: AgentModelPreferences,
            _ sharedLayouts: () -> [String: SharedTerminalLayout],
            _ setSharedLayout: (SetSharedTerminalLayout) -> Void
        ) -> Void = { _, _, _, _, _, _, _ in }

        package init() { }
    }
#endif
