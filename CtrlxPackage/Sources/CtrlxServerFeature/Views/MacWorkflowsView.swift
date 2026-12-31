#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxServerRuntime
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    @MainActor
    public struct MacWorkflowsView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.openWindow) private var openWindow
        @Environment(\.dismissWindow) private var dismissWindow
        @State private var error: String?
        @State private var opening = false
        private let navigation: AgentWorkflowNavigation?
        private let close: (() -> Void)?

        public init(navigation: AgentWorkflowNavigation? = nil, close: (() -> Void)? = nil) {
            self.navigation = navigation
            self.close = close
        }

        public var body: some View {
            let isStandalone = close == nil
            AgentWorkflowsView(
                endpoints: endpoints,
                openAgent: openAgent,
                createAgent: createAgent,
                close: close ?? { dismissWindow(id: "workflows") },
                navigation: navigation ?? coordinator.standaloneWorkflowNavigation,
                usesSplitView: isStandalone,
                openAllWorkflows: isStandalone ? nil : { route in
                    close?()
                    coordinator.openMainWorkflows(route: route, source: .userSelection, openWindow: openWindow)
                }
            )
            .environment(coordinator.workspaceRoomStore)
            .environment(\.agentChatVoiceCorrection, coordinator.settings.voiceCorrection)
            .frame(minWidth: isStandalone ? 780 : 560, minHeight: isStandalone ? 520 : 480)
            .alert("Could not open Agent", isPresented: Binding(get: { error != nil }, set: {
                if !$0 {
                    error = nil
                }
            })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }

        private func endpoints() -> [AgentWorkflowEndpoint] {
            [coordinator.localWorkflowEndpoint()] + coordinator.settings.pairedHosts.map {
                .remote($0, manager: coordinator.viewerConnectionManager)
            }
        }

        private func createAgent(route: String, hostID: UUID) async throws -> AgentWorkflowAgentCreation {
            if route == "local" {
                return try await coordinator.workflowAgentCreation(hostID: hostID)
            }
            guard let store = coordinator.remoteRoomStore else { throw AgentWorkflowError("The Host is unavailable.") }
            return try .remote(
                hostID: hostID, pairID: route,
                connection: coordinator.viewerConnectionManager?.connection(for: route), store: store
            )
        }

        private func openAgent(host: String, instance: AgentWorkflowInstance) {
            guard !opening, let endpoint = endpoints().first(where: { $0.id == host }) else { return }
            opening = true
            Task {
                defer { opening = false }
                do {
                    let targetRoute: String
                    if instance.hostID == coordinator.workspaceRecovery?.hostID {
                        targetRoute = "local"
                    } else if
                        let matchedRemote = coordinator.settings.pairedHosts.first(where: {
                            coordinator.remoteRoomStore?.workspaceCatalogsByHost[$0.id]?.scope.hostID == instance.hostID
                        }) {
                        targetRoute = matchedRemote.id
                    } else if host != "local" {
                        throw AgentWorkflowError("This Agent runs on another Host that is not paired with this Mac. Pair directly with that Host to open its terminal, or view its outputs in this workflow run.")
                    } else {
                        targetRoute = host
                    }

                    let current: AgentWorkflowInstance = if targetRoute == host {
                        try await endpoint.currentInstance(instance)
                    } else if let targetEndpoint = endpoints().first(where: { $0.id == targetRoute }), targetEndpoint.isReady {
                        (try? await targetEndpoint.currentInstance(instance)) ?? instance
                    } else {
                        instance
                    }

                    let pane: PaneState?
                    if targetRoute == "local" {
                        pane = coordinator.windowManager.paneStates[current.paneID]
                    } else {
                        pane = coordinator.remoteRoomStore?.paneState(for: current.paneID, hostId: targetRoute)
                    }
                    guard
                        let pane, current.workspacePane.isSamePane(as: pane.workspaceIdentity),
                        targetRoute == "local" || coordinator.remoteRoomStore?.workspaceCatalogsByHost[targetRoute]?.scope.hostID == current.hostID else {
                        throw AgentWorkflowError("Waiting for the Host’s current terminal layout. Try again.")
                    }
                    coordinator.routeToWorkflowAgentPane(
                        host: targetRoute,
                        pane: pane,
                        openPanesWindow: { openWindow(id: "panes") },
                        openDetachedWindow: { openWindow(id: "detached-terminal", value: $0) }
                    )
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    @MainActor
    struct MacAgentWorkflowsButton: View {
        @Environment(AppCoordinator.self) private var coordinator
        let endpoint: AgentWorkflowEndpoint
        let pane: WorkspacePaneIdentity
        @State private var showing = false
        @State private var navigation: AgentWorkflowNavigation?

        var body: some View {
            AgentWorkflowControlButton(endpoint: endpoint, pane: pane) {
                let nav = navigation ?? coordinator.makeAuxiliaryWorkflowNavigation()
                navigation = nav
                if !showing {
                    nav.open(for: pane, route: endpoint.id, autoOpenActiveRun: true)
                }
                showing.toggle()
            }
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                if let navigation {
                    MacWorkflowsView(navigation: navigation, close: { showing = false })
                        .frame(width: 560, height: 600)
                }
            }
            .onAppear {
                if let navigation {
                    coordinator.registerAuxiliaryWorkflowNavigation(navigation)
                }
            }
            .onChange(of: showing) { _, isShowing in
                if !isShowing {
                    navigation?.cancelPendingAutoOpenActiveRun(for: endpoint.id, pane: pane)
                }
            }
            .onChange(of: coordinator.settings.pairedHosts.map(\.id)) { _, hostIDs in
                let availableRoutes = Set(["local"] + hostIDs)
                if !availableRoutes.contains(endpoint.id) {
                    coordinator.reconcileRemovedWorkflowHosts(availableRoutes: availableRoutes, fallbackRoute: "local")
                }
            }
            .onDisappear {
                let availableRoutes = Set(["local"] + coordinator.settings.pairedHosts.map(\.id))
                if !availableRoutes.contains(endpoint.id) {
                    coordinator.reconcileRemovedWorkflowHosts(availableRoutes: availableRoutes, fallbackRoute: "local")
                }
                if let navigation {
                    coordinator.unregisterAuxiliaryWorkflowNavigation(navigation)
                }
            }
        }
    }

    @MainActor
    public extension AppCoordinator {
        func openMainWorkflows(
            path: [AgentWorkflowNavigation.Destination]? = nil,
            route: String? = nil,
            source: AgentWorkflowNavigation.PendingNavigationRequest.Source = .userSelection,
            openWindow: OpenWindowAction
        ) {
            prepareMainWorkflowsNavigation(path: path, route: route, source: source)
            NSApp?.setActivationPolicy(.regular)
            openWindow(id: "panes")
            MenuBarExtraView.bringAppToFront()
        }

        func openStandaloneWorkflows(openWindow: OpenWindowAction) {
            if standaloneWorkflowNavigation.path.isEmpty {
                let initialRoute = workflowNavigation.path.first?.route ?? "local"
                standaloneWorkflowNavigation.applyNavigationImmediately(to: [.host(initialRoute)])
            }
            NSApp?.setActivationPolicy(.regular)
            openWindow(id: "workflows")
            MenuBarExtraView.bringAppToFront()
        }
    }
#endif
