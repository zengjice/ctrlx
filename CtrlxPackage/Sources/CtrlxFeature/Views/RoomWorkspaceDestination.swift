#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    struct RoomWorkspaceDestination: View {
        let destination: RoomNavigation
        @Binding var initialSessionFit: NewRoomSizing.InitialFit?
        let automaticallyFitOnEntry: Bool
        let onMoved: (RoomNavigation) -> Void
        var onAgentForked: ((String, WorkspacePaneIdentity?) -> Void)?
        @Environment(RoomStore.self) private var roomStore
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
            onAgentForked: ((String, WorkspacePaneIdentity?) -> Void)? = nil
        ) {
            self.destination = destination
            self.onMoved = onMoved
            self.onAgentForked = onAgentForked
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
            if let reference {
                return catalog?.sessionName(for: reference)
            }
            return destination.sessionName
        }

        /// The room can disappear before the response arrives, so the parent
        /// destination owns the operation, not the terminal view or Tabs sheet.
        private func moveTab(_ request: MoveAgentTab) async {
            do {
                let pairID = destination.hostId
                let route = try await connections.moveAgentTab(request, pairID: pairID, store: roomStore)
                try Task.checkCancellation()
                let target = ViewerWorkspaceReference(pairID: pairID, hostID: request.hostID, sessionID: route.identity.sessionID)
                onMoved(.init(sessionName: route.sessionName, hostId: pairID, reference: target, paneSelection: .init(paneID: route.paneID)))
            } catch {
                guard !Task.isCancelled else { return }
                pendingMove = nil
                moveError = error.localizedDescription
            }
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
                        onAgentForked: onAgentForked
                    )
                    .id(workspace.recoveryID)
                } else {
                    ContentUnavailableView(
                        "Room Unavailable",
                        symbol: .exclamationmarkTriangle,
                        description: "The saved room will reconnect when its Host workspace is available."
                    )
                }
            }
            .toolbarVisibility(.hidden, for: .tabBar)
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
                    observedReference = catalog?.reference(sessionName: destination.sessionName)
                }
            }
        }
    }
#endif
