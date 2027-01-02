#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    struct UnifiedRoomNotesOverride {
        let badge: RoomNotesBadge?
        let isEnabled: Bool
        let openNotes: (Bool) -> Void
    }

    struct UnifiedRoomTabsOverride {
        let roomID: UUID
        let routes: [WorkspaceRoomPaneRoute]
        let activeAgentID: AgentID?
        let panesByAgentID: [AgentID: PaneState]
        let onSelectAgent: (AgentID) -> Void
    }

    struct CreatedWorkspacePaneReceipt: Sendable {
        let paneID: String
        let sessionName: String
        let routedToDirectorySession: Bool
        let createdPaneScope: WorkspaceIdentityScope?
        let expectedSourceSession: WorkspacePaneIdentity?
        let excludedSourcePaneID: UUID?
    }

    struct RoomWorkspaceDestination: View {
        let destination: RoomNavigation
        @Binding var initialSessionFit: NewRoomSizing.InitialFit?
        let automaticallyFitOnEntry: Bool
        let onMoved: (RoomNavigation) -> Void
        var onAgentForked: ((CreatedWorkspacePaneReceipt) -> Void)?
        var onWindowCreated: ((CreatedWorkspacePaneReceipt) -> Void)?
        var scopedPaneID: String?
        var scopedWorkspaceRoomID: UUID?
        var scopedAgentID: AgentID?
        var unifiedNotesOverride: UnifiedRoomNotesOverride?
        var onOpenRoomTabs: (() -> Void)?
        var onSelectUnifiedResource: ((WorkspaceRoomResourceTabID) -> Void)?
        var unifiedTabsOverride: UnifiedRoomTabsOverride?
        var roomTabSwipe: WorkspaceRoomTabSwipeBridge?
        @Environment(RoomStore.self) private var roomStore
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @State private var pendingMove: MoveAgentTab?
        private var moving: Bool {
            pendingMove != nil
        }

        @State private var moveError: String?
        @Environment(IOSFileBrowserWorkspaceStore.self) private var workspaces
        @Environment(ViewerConnectionManager.self) private var connections
        @Environment(IOSSettings.self) private var settings
        @Environment(\.dismiss) private var dismiss
        @State private var observedReference: ViewerWorkspaceReference?
        @State private var initialPaneSelection: InitialPaneSelection

        init(
            destination: RoomNavigation,
            initialSessionFit: Binding<NewRoomSizing.InitialFit?>,
            automaticallyFitOnEntry: Bool,
            onMoved: @escaping (RoomNavigation) -> Void,
            onAgentForked: ((CreatedWorkspacePaneReceipt) -> Void)? = nil,
            onWindowCreated: ((CreatedWorkspacePaneReceipt) -> Void)? = nil,
            scopedPaneID: String? = nil,
            scopedWorkspaceRoomID: UUID? = nil,
            scopedAgentID: AgentID? = nil,
            unifiedNotesOverride: UnifiedRoomNotesOverride? = nil,
            onOpenRoomTabs: (() -> Void)? = nil,
            onSelectUnifiedResource: ((WorkspaceRoomResourceTabID) -> Void)? = nil,
            unifiedTabsOverride: UnifiedRoomTabsOverride? = nil,
            roomTabSwipe: WorkspaceRoomTabSwipeBridge? = nil
        ) {
            self.destination = destination
            self.onMoved = onMoved
            self.onAgentForked = onAgentForked
            self.onWindowCreated = onWindowCreated
            self.scopedPaneID = scopedPaneID
            self.scopedWorkspaceRoomID = scopedWorkspaceRoomID
            self.scopedAgentID = scopedAgentID
            self.unifiedNotesOverride = unifiedNotesOverride
            self.onOpenRoomTabs = onOpenRoomTabs
            self.onSelectUnifiedResource = onSelectUnifiedResource
            self.unifiedTabsOverride = unifiedTabsOverride
            self.roomTabSwipe = roomTabSwipe
            self._initialSessionFit = initialSessionFit
            self.automaticallyFitOnEntry = automaticallyFitOnEntry
            self._initialPaneSelection = State(initialValue: .init(paneID: destination.paneSelection?.paneID))
        }

        private var catalog: ViewerWorkspaceCatalog? {
            workspaces.catalogs[destination.hostId]
        }

        private var reference: ViewerWorkspaceReference? {
            let original = destination.reference ?? observedReference
            return initialPaneSelection.isPending ? original : original?.sessionReference
        }

        private var sessionName: String? {
            destination.resolvedMountedSessionName(reference: reference, catalog: catalog)
        }

        /// The room can disappear before the response arrives, so the parent
        /// destination owns the operation, not the terminal view or Tabs sheet.
        private func moveTab(_ request: MoveAgentTab) async {
            do {
                let pairID = destination.hostId
                let route = try await connections.moveAgentTab(request, pairID: pairID, store: roomStore)
                try Task.checkCancellation()
                let target = ViewerWorkspaceReference(pairID: pairID, hostID: request.hostID, sessionID: route.identity.sessionID)
                onMoved(.init(
                    sessionName: route.sessionName,
                    hostId: pairID,
                    reference: target,
                    paneSelection: .init(paneID: route.paneID),
                    targetAgentID: AgentID(hostID: request.hostID, paneID: route.identity.paneID)
                ))
            } catch {
                guard !Task.isCancelled else { return }
                pendingMove = nil
                moveError = error.localizedDescription
            }
        }

        private var resolvedTargetAgentID: AgentID? {
            IOSWorkspaceNavigationDestination.resolvedTargetAgentID(
                for: destination,
                catalog: roomStore.workspaceCatalogsByHost[destination.hostId],
                panes: roomStore.panes(for: destination.hostId)
            )
        }

        private var deferredRoomRedirectTrigger: DeferredRoomRedirectPolicy.Trigger {
            let targetIsLiveInCatalog: Bool = {
                guard let agentID = resolvedTargetAgentID else { return false }
                return roomStore.workspaceCatalogsByHost[destination.hostId]?
                    .resolve(agentID: agentID, pairID: destination.hostId).value != nil
            }()
            return .init(
                claimedAgentIDs: workspaceRoomStore?.claimedAgentIDs ?? [],
                allowsWorkspaceRoom: workspaceRoomStore?.allowsRemoteHost(pairID: destination.hostId) != false,
                targetIsLiveInCatalog: targetIsLiveInCatalog
            )
        }

        var body: some View {
            Group {
                if
                    let sessionName,
                    let connection = connections.connection(for: destination.hostId),
                    let workspace = workspaces.workspace(hostID: destination.hostId, sessionName: sessionName) {
                    WindowLayoutView(
                        sessionName: sessionName, hostId: destination.hostId,
                        relayClient: connection.relayClient, settings: settings, fileWorkspace: workspace,
                        initialSessionFit: $initialSessionFit, automaticallyFitOnEntry: automaticallyFitOnEntry,
                        restoresSelection: destination.restoresSelection, initialPaneSelection: $initialPaneSelection,
                        onMoveAgentTab: moving ? nil : { request in
                            if pendingMove == nil {
                                pendingMove = request
                            }
                        },
                        onOpenRoom: onMoved,
                        onAgentForked: onAgentForked,
                        onWindowCreated: onWindowCreated,
                        scopedPaneID: scopedPaneID,
                        scopedWorkspaceRoomID: scopedWorkspaceRoomID,
                        scopedAgentID: scopedAgentID,
                        unifiedNotesOverride: unifiedNotesOverride,
                        onOpenRoomTabs: onOpenRoomTabs,
                        onSelectUnifiedResource: onSelectUnifiedResource,
                        unifiedTabsOverride: unifiedTabsOverride,
                        roomTabSwipe: roomTabSwipe
                    )
                    .id(workspace.recoveryID)
                } else {
                    ContentUnavailableView(
                        "Folder Unavailable",
                        symbol: .exclamationmarkTriangle,
                        description: "The saved folder will reconnect when its Host workspace is available."
                    )
                }
            }
            .toolbarVisibility(.hidden, for: .tabBar)
            .onChange(of: deferredRoomRedirectTrigger, initial: true) {
                guard
                    let agentID = resolvedTargetAgentID,
                    DeferredRoomRedirectPolicy.shouldRedirect(
                        scopedPaneID: scopedPaneID,
                        allowsDeferredRedirect: initialPaneSelection.allowsDeferredRoomRedirect,
                        targetAgentID: agentID,
                        allowsWorkspaceRoom: deferredRoomRedirectTrigger.allowsWorkspaceRoom,
                        ownsTargetInRoom: workspaceRoomStore?.room(containing: agentID) != nil,
                        targetIsLiveInCatalog: deferredRoomRedirectTrigger.targetIsLiveInCatalog
                    ) else { return }
                initialPaneSelection.cancel()
                onMoved(destination)
            }
            .onAppear {
                if let sessionName {
                    settings.recordRoomVisit(hostID: destination.hostId, sessionName: sessionName)
                }
            }
            .onDisappear {
                if let sessionName {
                    settings.recordRoomVisit(hostID: destination.hostId, sessionName: sessionName)
                }
            }
            .task(id: pendingMove) {
                if let pendingMove {
                    await moveTab(pendingMove)
                }
            }
            .overlay {
                if moving {
                    ProgressView("Moving Tab…").padding().background(.regularMaterial, in: .rect(cornerRadius: 14))
                }
            }
            .alert("Could Not Move Tab", isPresented: .init(get: { moveError != nil }, set: {
                if !$0 {
                    moveError = nil
                }
            })) {
                Button("OK") {
                    if let reference, let catalog, catalog.sessionName(for: reference) == nil {
                        dismiss()
                    }
                }
            } message: { Text(moveError ?? "") }
            .onChange(of: catalog, initial: true) { previous, current in
                if
                    !moving, let reference, let previous, let current,
                    previous.scope == current.scope,
                    previous.sessionName(for: reference) != nil, current.sessionName(for: reference) == nil {
                    dismiss()
                    return
                }
                if reference == nil {
                    observedReference = destination.observedWorkspaceReference(in: current)
                }
            }
        }
    }
#endif
