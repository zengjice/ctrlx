#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// Mixed-Host Project workspace on iOS.
    ///
    /// Aggregates Agent tabs from multiple paired Hosts into one horizontal tab strip
    /// and mounts each selected tab's live `RoomWorkspaceDestination` keyed by
    /// `route.viewIdentity` (`host + hostID + paneUUID`) so two Hosts sharing tmux pane
    /// IDs (`%1`) never collide (#4).
    struct IOSProjectWorkspaceView: View {
        let projectID: UUID

        @Environment(RoomStore.self) private var roomStore
        @Environment(IOSFileBrowserWorkspaceStore.self) private var fileWorkspaces
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(IOSSettings.self) private var settings
        @Environment(WorkspaceProjectStore.self) private var projectStore: WorkspaceProjectStore?

        @State private var selectedAgentID: AgentID?
        @State private var initialSessionFit: NewRoomSizing.InitialFit?
        @State private var hostForNewAgent: PairedHost?
        @State private var creatingSelection: ProjectPickerSelection?
        @State private var creationError: String?
        @State private var actionError: String?
        @State private var retryingBindID: UUID?
        @State private var creatingProjectForAgent: AgentID?
        @State private var newProjectName = ""

        private var project: WorkspaceProject? {
            projectStore?.project(id: projectID)
        }

        private var connectedHosts: [PairedHost] {
            settings.pairedHosts.filter {
                projectStore?.allowsRemoteHost(pairID: $0.id) != false
                    && connectionManager.connection(for: $0.id)?.isHostConnected == true
            }
        }

        private var pendingBindsForProject: [PendingProjectAgentBind] {
            projectStore?.pendingBinds.filter { $0.projectID == projectID } ?? []
        }

        var body: some View {
            if let project {
                let routes = IOSProjectRouteResolver.routes(
                    for: project,
                    roomStore: roomStore,
                    connectionManager: connectionManager,
                    settings: settings,
                    projectStore: projectStore
                )
                let activeRoute = routes.first(where: { $0.agentID == selectedAgentID })
                    ?? routes.first(where: \.isOnline)
                    ?? routes.first

                VStack(spacing: 0) {
                    if let banner = projectStore?.offlineReadOnlyBannerText {
                        HStack(spacing: 6) {
                            Symbols.wifiSlash.image
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(banner)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.10))
                    }

                    if !pendingBindsForProject.isEmpty {
                        pendingBindsBanner
                    }

                    if !routes.isEmpty {
                        tabStrip(routes: routes, activeRoute: activeRoute)
                        Divider()
                    }

                    activeContent(project: project, activeRoute: activeRoute)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .navigationTitle(project.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        newAgentMenu
                    }
                    if let activeRoute {
                        ToolbarItem(placement: .topBarTrailing) {
                            activeRouteActionsMenu(route: activeRoute, in: project)
                        }
                    }
                }
                .onChange(of: routes.map(\.agentID), initial: true) { _, ids in
                    if let current = selectedAgentID, !ids.contains(current) {
                        selectedAgentID = routes.first(where: \.isOnline)?.agentID ?? ids.first
                    } else if selectedAgentID == nil {
                        selectedAgentID = routes.first(where: \.isOnline)?.agentID ?? ids.first
                    }
                }
                .sheet(item: $hostForNewAgent) { host in
                    ProjectPickerSheet(
                        host: host,
                        creatingSelection: creatingSelection,
                        creationError: creationError
                    ) { request in
                        Task { await createAgent(on: host, request: request, projectID: project.id) }
                    }
                }
                .alert("Move to New Project", isPresented: Binding(
                    get: { creatingProjectForAgent != nil },
                    set: {
                        if !$0 {
                            creatingProjectForAgent = nil
                        }
                    }
                )) {
                    TextField("Project name", text: $newProjectName)
                    Button("Create & Move") {
                        let trimmed = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let agentID = creatingProjectForAgent, !trimmed.isEmpty {
                            creatingProjectForAgent = nil
                            newProjectName = ""
                            Task { await createAndMoveMember(agentID, newProjectName: trimmed) }
                        }
                    }
                    .disabled(newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) {
                        creatingProjectForAgent = nil
                        newProjectName = ""
                    }
                }
                .alert("Project Action Failed", isPresented: Binding(
                    get: { actionError != nil },
                    set: {
                        if !$0 {
                            actionError = nil
                        }
                    }
                )) {
                    Button("OK") { actionError = nil }
                } message: {
                    Text(actionError ?? "")
                }
            } else {
                ContentUnavailableView(
                    "Project Not Found",
                    symbol: .folder,
                    description: "This Project was deleted or belongs to another account."
                )
            }
        }

        private func tabStrip(routes: [ProjectPaneRoute], activeRoute: ProjectPaneRoute?) -> some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(routes) { route in
                        let isSelected = activeRoute?.agentID == route.agentID
                        Button {
                            selectedAgentID = route.agentID
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(statusDotColor(for: route))
                                    .frame(width: 7, height: 7)
                                Text(route.title)
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                Text(route.hostDisplayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.10),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("ios-project-tab-\(route.agentID.paneID.uuidString)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }

        private var newAgentMenu: some View {
            Menu {
                if connectedHosts.isEmpty {
                    Text("No paired Hosts online")
                } else {
                    ForEach(connectedHosts) { host in
                        Button {
                            creationError = nil
                            hostForNewAgent = host
                        } label: {
                            Label("New Agent on \(host.displayName)…", symbol: .laptopcomputer)
                        }
                    }
                }
            } label: {
                Symbols.plus.image
            }
            .disabled(projectStore?.canMutate != true || connectedHosts.isEmpty)
            .accessibilityIdentifier("ios-project-new-agent")
        }

        private func activeRouteActionsMenu(route: ProjectPaneRoute, in project: WorkspaceProject) -> some View {
            let canMutate = projectStore?.canMutate == true
            let otherProjects = (projectStore?.projects ?? []).filter { $0.id != project.id }
            return Menu {
                Menu {
                    ForEach(otherProjects) { target in
                        Button(target.name) {
                            Task { await moveMember(route.agentID, to: target.id) }
                        }
                    }
                    if !otherProjects.isEmpty {
                        Divider()
                    }
                    Button {
                        newProjectName = ""
                        creatingProjectForAgent = route.agentID
                    } label: {
                        Label("New Project…", symbol: .plus)
                    }
                } label: {
                    Label("Move to Project…", symbol: .arrowRight)
                }
                .disabled(!canMutate)

                Button(role: .destructive) {
                    Task { await moveMember(route.agentID, to: nil) }
                } label: {
                    Label("Remove from Project", symbol: .xmark)
                }
                .disabled(!canMutate)

                Divider()
                Button {
                    Task { _ = await projectStore?.refresh() }
                } label: {
                    Label("Refresh Project", symbol: .arrowClockwise)
                }
            } label: {
                Symbols.ellipsisCircle.image
            }
            .accessibilityIdentifier("ios-project-actions-menu")
        }

        private var pendingBindsBanner: some View {
            VStack(spacing: 4) {
                ForEach(pendingBindsForProject) { pending in
                    HStack(spacing: 8) {
                        Symbols.exclamationmarkTriangle.image
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("Created “\(pending.agentDisplayName)” in Rooms, but adding to Project failed.")
                            .font(.caption2)
                            .lineLimit(2)
                        Spacer()
                        Button("Retry") {
                            retryingBindID = pending.id
                            Task {
                                defer { retryingBindID = nil }
                                do {
                                    try await projectStore?.retryPendingBind(id: pending.id)
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(retryingBindID == pending.id || projectStore?.canMutate != true)
                        Button {
                            projectStore?.dismissPendingBind(id: pending.id)
                        } label: {
                            Symbols.xmark.image
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
                }
            }
        }

        @ViewBuilder
        private func activeContent(project: WorkspaceProject, activeRoute: ProjectPaneRoute?) -> some View {
            if let route = activeRoute {
                if
                    route.isOnline,
                    let pairID = route.pairID,
                    let sessionName = route.sessionName,
                    let tmuxPaneID = route.tmuxPaneID {
                    let ref = fileWorkspaces.catalogs[pairID]?.reference(sessionName: sessionName)
                    let nav = RoomNavigation(
                        sessionName: sessionName,
                        hostId: pairID,
                        reference: ref,
                        paneSelection: .init(paneID: tmuxPaneID)
                    )
                    RoomWorkspaceDestination(
                        destination: nav,
                        initialSessionFit: $initialSessionFit,
                        automaticallyFitOnEntry: true,
                        onMoved: { _ in },
                        onAgentForked: { forkedPaneID, expectedSession in
                            Task {
                                await bindForkedAgent(
                                    paneIDString: forkedPaneID,
                                    expectedSession: expectedSession,
                                    pairID: pairID,
                                    hostDisplayName: route.hostDisplayName,
                                    projectID: project.id
                                )
                            }
                        }
                    )
                    .id(route.viewIdentity)
                } else {
                    ContentUnavailableView {
                        Label(route.title, symbol: .wifiSlash)
                    } description: {
                        Text(route.subtitle ?? "\(route.hostDisplayName) is currently offline.")
                    } actions: {
                        if projectStore?.canMutate == true {
                            Button("Remove from Project", role: .destructive) {
                                Task { await moveMember(route.agentID, to: nil) }
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Agents in \(project.name)", symbol: .sparkles)
                } description: {
                    Text("Tap + to start a new Agent on a paired Host, or move an existing Agent from Rooms → Tabs → Move to Project.")
                }
            }
        }

        private func createAgent(on host: PairedHost, request: RoomLaunchRequest, projectID: UUID) async {
            guard creatingSelection == nil else { return }
            creationError = nil
            let agentProject = request.project
            creatingSelection = agentProject.map { .project($0.id) } ?? .newTerminal
            defer { creatingSelection = nil }

            let sessionName = agentProject?.name ?? settings.newRoomName
            let grid = NewRoomSizing.creationGrid(
                automaticFit: settings.newSessionAutoFit,
                width: settings.newSessionWidth,
                height: settings.newSessionHeight
            )
            let command = CreateTmuxSession(
                sessionName: sessionName,
                width: grid.columns,
                height: grid.rows,
                workingDirectory: agentProject?.path,
                configDir: agentProject?.configDir,
                pluginID: agentProject?.pluginID ?? AgentLaunchDefaults.pluginID,
                requireAgentLaunch: request.requiresAgentLaunch,
                worktree: request.worktree,
                providerID: request.providerID
            )
            let result = await connectionManager.sendCommand(
                command,
                paneId: "",
                hostId: host.id,
                timeout: request.worktree == nil ? 15 : 180
            )
            switch result {
            case let .success(response):
                hostForNewAgent = nil
                await connectionManager.requestSessionState(for: host.id)
                guard let paneIDString = response.paneId else { return }
                let expectedScope = response.createdPaneScope
                let pollResult = await RemoteProjectBindPoller.poll(
                    isConnected: { connectionManager.connection(for: host.id)?.isHostConnected == true },
                    lookup: {
                        guard
                            let paneState = roomStore.paneState(for: paneIDString, hostId: host.id),
                            connectionManager.connection(for: host.id)?.relayClient.workspaceInputState.createdSessionBinding(
                                pane: paneState,
                                scope: expectedScope
                            ) != nil,
                            let paneUUID = paneState.workspaceIdentity?.paneID,
                            let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID ?? expectedScope?.hostID else {
                            return nil
                        }
                        let displayName = paneState.windowName.isEmpty ? paneState.sessionName : paneState.windowName
                        return (hostID: hostUUID, paneID: paneUUID, displayName: displayName)
                    },
                    requestRefresh: { await connectionManager.requestSessionState(for: host.id) }
                )
                switch pollResult {
                case let .ready(hostUUID, paneUUID, displayName):
                    await bindCreatedAgent(
                        hostID: hostUUID,
                        paneID: paneUUID,
                        displayName: displayName,
                        projectID: projectID
                    )
                case .disconnected:
                    actionError = "Agent created in Rooms on \(host.displayName), but connection was interrupted before its pane identity was received. Reconnect and move it into this Project from Rooms."
                case .timedOut:
                    actionError = "Agent created in Rooms on \(host.displayName), but its pane identity was not received in time. You can move it into this Project from Rooms."
                case .cancelled:
                    break
                }
            case let .failure(error):
                creationError = "Failed to create Agent on \(host.displayName): \(error.localizedDescription)"
            }
        }

        private func bindCreatedAgent(hostID: UUID, paneID: UUID, displayName: String, projectID: UUID) async {
            guard let projectStore else { return }
            let projectName = projectStore.project(id: projectID)?.name ?? "Project"
            do {
                try await projectStore.assignMember(
                    hostID: hostID,
                    paneID: paneID,
                    to: projectID,
                    enforceCurrentSource: false
                )
                selectedAgentID = AgentID(hostID: hostID, paneID: paneID)
            } catch {
                projectStore.recordPendingBind(
                    projectID: projectID,
                    projectName: projectName,
                    hostID: hostID,
                    paneID: paneID,
                    agentDisplayName: displayName,
                    error: error
                )
            }
        }

        private func bindForkedAgent(
            paneIDString: String,
            expectedSession: WorkspacePaneIdentity?,
            pairID: String,
            hostDisplayName: String,
            projectID: UUID
        ) async {
            let pollResult = await RemoteProjectBindPoller.poll(
                isConnected: { connectionManager.connection(for: pairID)?.isHostConnected == true },
                lookup: {
                    guard
                        let paneState = roomStore.paneState(for: paneIDString, hostId: pairID),
                        let identity = paneState.workspaceIdentity,
                        let hostUUID = roomStore.workspaceCatalogsByHost[pairID]?.scope.hostID else {
                        return nil
                    }
                    if let expectedSession {
                        guard identity.isSameSession(as: expectedSession), identity.paneID != expectedSession.paneID else {
                            return nil
                        }
                    }
                    let displayName = paneState.windowName.isEmpty ? paneState.sessionName : paneState.windowName
                    return (hostID: hostUUID, paneID: identity.paneID, displayName: displayName)
                },
                requestRefresh: { await connectionManager.requestSessionState(for: pairID) }
            )
            switch pollResult {
            case let .ready(hostUUID, paneUUID, displayName):
                await bindCreatedAgent(
                    hostID: hostUUID,
                    paneID: paneUUID,
                    displayName: displayName,
                    projectID: projectID
                )
            case .disconnected:
                actionError = "Forked Agent created in Rooms on \(hostDisplayName), but connection was interrupted before its pane identity was received. Reconnect and move it into this Project from Rooms."
            case .timedOut:
                actionError = "Forked Agent created in Rooms on \(hostDisplayName), but its pane identity was not received in time. Move it into this Project from Rooms."
            case .cancelled:
                break
            }
        }

        private func createAndMoveMember(_ agentID: AgentID, newProjectName name: String) async {
            guard let projectStore else { return }
            do {
                let created = try await projectStore.createProject(name: name)
                try await projectStore.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: created.id
                )
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveMember(_ agentID: AgentID, to targetProjectID: UUID?) async {
            guard let projectStore else { return }
            do {
                try await projectStore.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: targetProjectID
                )
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func statusDotColor(for route: ProjectPaneRoute) -> Color {
            if !route.isOnline {
                return .secondary.opacity(0.45)
            }
            if route.needsAttention || route.hasPendingQuestions {
                return .orange
            }
            if route.isWorking {
                return .blue
            }
            return .green
        }
    }
#endif
