#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxServerCore
    import CtrlxServerRuntime
    import Foundation

    /// Owns the Mac workbench window/viewer recovery presentation state on behalf of
    /// `AppCoordinator` and wires `WorkbenchPresentationHooks` into `CtrlxServerRuntime`.
    @MainActor
    final class WorkbenchPresentationController {
        let detachedWindows = DetachedTerminalWindows()
        let viewerWorkspaceRecovery: WorkspaceViewerRecovery

        init(modelPreferences: AgentModelPreferences) {
            self.viewerWorkspaceRecovery = WorkspaceViewerRecovery(modelPreferences: modelPreferences)
        }

        func makeHooks() -> WorkbenchPresentationHooks {
            let detachedWindows = detachedWindows
            let viewerWorkspaceRecovery = viewerWorkspaceRecovery
            var hooks = WorkbenchPresentationHooks()

            hooks.clearMainPendingPaneSelection = {
                detachedWindows.mainTabs.pendingPaneSelection = nil
            }

            hooks.revealNotificationSelection = { selection, localPanes, remoteSessions, openMain in
                detachedWindows.reveal(
                    selection,
                    localPanes: localPanes,
                    remoteSessions: remoteSessions,
                    openMain: openMain
                )
            }

            hooks.hasDetachedWorkspace = { workspaceID in
                detachedWindows.workspaces[workspaceID] != nil
            }

            hooks.focusNativeWindow = { workspaceID, activate in
                detachedWindows.focusNativeWindow(workspaceID: workspaceID, activate: activate)
            }

            hooks.updateViewerRecovery = { state in
                viewerWorkspaceRecovery.update(state, windows: detachedWindows)
            }

            hooks.suspendViewerRecovery = { hostID in
                viewerWorkspaceRecovery.suspend(hostID, windows: detachedWindows)
            }

            hooks.restoreViewerScenes = { scenes in
                viewerWorkspaceRecovery.restore(scenes, windows: detachedWindows)
            }

            hooks.captureViewerScenes = {
                viewerWorkspaceRecovery.capture(windows: detachedWindows)
            }

            hooks.retainViewerHosts = { hostIDs in
                viewerWorkspaceRecovery.retainHosts(hostIDs, windows: detachedWindows)
            }

            hooks.captureLocalRecovery = { source, live, resourceRooms, hostFileTabs, sharedLayouts, modelPreferences in
                for store in [detachedWindows.mainTabs] + detachedWindows.workspaces.values.map(\.tabs) {
                    store.capturePresentation?()
                }
                let presentationSessions = WorkspaceRecoveryPresentationMapper.includingResources(resourceRooms, in: live.sessions)
                let captured = WorkspaceRecoveryPresentationMapper.captureLocal(
                    windows: detachedWindows,
                    sessions: presentationSessions,
                    mainID: detachedWindows.mainSceneID,
                    sharedLayouts: sharedLayouts,
                    modelPreferences: modelPreferences,
                    serverID: live.serverID
                )
                let scenes = WorkspaceRecoveryPresentationMapper.preservingUnavailable(
                    captured: captured,
                    source: source,
                    live: live,
                    windows: detachedWindows
                )
                let fileTabs = WorkspaceRecoveryPresentationMapper.captureFiles(hostFileTabs, sessions: live.sessions)
                return (scenes, fileTabs)
            }

            hooks.presentLocalRecovery = { snapshot, live, resourceRooms, hostFileTabs, modelPreferences, sharedLayouts, setSharedLayout in
                let stores = [detachedWindows.mainTabs] + detachedWindows.workspaces.values.map(\.tabs)
                var alreadyPresented: [UUID: Set<UUID>] = [:]
                for store in stores {
                    alreadyPresented.merge(store.restoredRecoveryWindowIDs) { $0.union($1) }
                }
                let presentationSessions = WorkspaceRecoveryPresentationMapper.includingResources(resourceRooms, in: live.sessions)
                WorkspaceRecoveryPresentationMapper.restoreLocal(
                    snapshot.scenes,
                    live: .init(serverID: live.serverID, sessions: presentationSessions),
                    savedSessions: snapshot.sessions,
                    windows: detachedWindows,
                    files: hostFileTabs,
                    modelPreferences: modelPreferences
                )
                viewerWorkspaceRecovery.restore(snapshot.viewerScenes, windows: detachedWindows)
                let main = snapshot.scenes.firstIndex(where: \.isMain)
                let savedPresentations = main.map { snapshot.scenes[$0].sessions } ?? []
                for session in live.sessions {
                    let previousWindows = alreadyPresented[session.id] ?? []
                    let savedIndex = savedPresentations.firstIndex { $0.sessionID == session.id }
                    let selection = detachedWindows.mainTabs.restoredSelection ?? detachedWindows.mainTabs.recoverySelection
                    let preferred = selection?.sessionName == session.name ? selection?.windowID : nil
                    let currentLayouts = sharedLayouts()
                    if
                        let tabs = detachedWindows.mainTabs.local[session.name],
                        currentLayouts[session.name] == nil || session.windows.contains(where: { !previousWindows.contains($0.id) }),
                        let request = WorkspaceRecoveryPresentationMapper.restoredSharedTerminalRequest(
                            from: savedIndex.map { savedPresentations[$0] },
                            session: session,
                            tabs: tabs,
                            current: currentLayouts[session.name],
                            previouslyPresented: previousWindows,
                            preferredLeft: preferred
                        ) {
                        setSharedLayout(request)
                    }
                    if let main, let savedIndex, let shared = sharedLayouts()[session.name] {
                        snapshot.scenes[main].sessions[savedIndex].sharedTerminalLayout?.clearRestoredDeferredRightWindow(in: session, shared: shared)
                    }
                }
            }

            return hooks
        }
    }

    public extension AppCoordinator {
        /// Installs the Mac UI workbench presentation controller and debug accessibility settings binding.
        /// Safe to call repeatedly; idempotent after first installation.
        func installWorkbenchPresentation() {
            _ = ensureWorkbenchPresentation()
        }
    }

    extension AppCoordinator {
        @discardableResult
        func ensureWorkbenchPresentation() -> WorkbenchPresentationController {
            if let existing = workbenchPresentationStorage as? WorkbenchPresentationController {
                return existing
            }
            let controller = WorkbenchPresentationController(modelPreferences: agentModelPreferences)
            workbenchPresentationStorage = controller
            workbenchHooks = controller.makeHooks()
            #if DEBUG
                TestAccessibilityServer.liveSettings = settings
            #endif
            return controller
        }

        var detachedWindows: DetachedTerminalWindows {
            ensureWorkbenchPresentation().detachedWindows
        }

        var viewerWorkspaceRecovery: WorkspaceViewerRecovery {
            ensureWorkbenchPresentation().viewerWorkspaceRecovery
        }

        /// Routes to a Workflow participant's terminal pane in the owning main or
        /// detached window without switching the main window's left sidebar tab away
        /// from Workflows.
        func routeToWorkflowAgentPane(
            host: String,
            pane: PaneState,
            openPanesWindow: () -> Void,
            openDetachedWindow: (UUID) -> Void
        ) {
            let hostID = host == "local" ? nil : host
            let windows = detachedWindows
            windows.sourcePaneRequest = .init(hostID: hostID, pane: pane)
            let owner = windows.owner(hostID: hostID, windowID: pane.stableWindowId)
            if !windows.focusNativeWindow(workspaceID: owner) {
                if let owner {
                    openDetachedWindow(owner)
                } else {
                    openPanesWindow()
                }
            }
        }
    }
#endif
