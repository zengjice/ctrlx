#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI
    import UniformTypeIdentifiers

    enum ProjectCompanionTabKind: String, Hashable, Sendable {
        case files
        case browser
        case simulator
    }

    enum ProjectCompanionSelection: Equatable, Hashable, Sendable {
        case terminal
        case file(UUID)
        case browser(UUID)
        case simulator(UUID)
    }

    struct ProjectCompanionTabItem: Identifiable, Equatable, Hashable, Sendable {
        let selection: ProjectCompanionSelection
        let title: String
        let kind: ProjectCompanionTabKind

        var id: ProjectCompanionSelection {
            selection
        }

        var symbol: Symbols {
            switch kind {
            case .files: .folder
            case .browser: .globe
            case .simulator: .iphone
            }
        }
    }

    /// Mixed-Host Project workbench on macOS.
    ///
    /// Renders Agent tabs across Local Mac and paired Remote Hosts inside one unified
    /// Project workspace with independent per-pane routing (#4): each split side resolves
    /// its own `ProjectPaneRoute` (`WindowPaneLayoutView` for Local Mac,
    /// `RemoteWindowPaneLayoutView` for paired Remote Hosts) and linked Files / Browser /
    /// Simulator companion tabs keyed by `route.viewIdentity` so identical tmux pane IDs
    /// (`%1`) from different Hosts never collide.
    @MainActor
    struct MacProjectWorkbenchView: View {
        let projectID: UUID
        @Bindable var workbenchState: ProjectWorkbenchState
        let onOpenInRoom: (ProjectPaneRoute) -> Void
        let onForkRoute: (ProjectPaneRoute) -> Void
        let onCreateLocalAgent: (UUID) -> Void
        let onCreateRemoteAgent: (PairedHost, UUID) -> Void
        let onOpenLocalURL: (URL, String, LocalRoom?, LocalTmuxWindow, String, BrowserLinkBehavior?) -> Bool
        let onOpenRemoteURL: (URL, String, String, String, String, BrowserLinkBehavior?) -> Bool
        let companionTabs: (ProjectPaneRoute) -> [ProjectCompanionTabItem]
        let onOpenCompanion: (ProjectPaneRoute, ProjectCompanionTabKind) -> ProjectCompanionSelection?
        let onCloseCompanion: (ProjectPaneRoute, ProjectCompanionSelection) -> Void
        let companionContent: (ProjectPaneRoute, ProjectCompanionSelection) -> AnyView
        let latestOpenedCompanion: (ProjectPaneRoute) -> ProjectCompanionSelection?

        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(TmuxService.self) private var tmuxService
        @Environment(MirrorWindowManager.self) private var windowManager
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast

        @State private var dragInitialRatio: CGFloat?
        @State private var isDividerHovered = false
        @State private var isDividerDragging = false
        @State private var didSnapToCenter = false
        @State private var actionError: String?
        @State private var retryingBindID: UUID?
        @State private var selectedCompanionByAgent: [AgentID: ProjectCompanionSelection] = [:]
        @State private var creatingProjectForAgent: AgentID?
        @State private var newProjectName = ""

        private var store: WorkspaceProjectStore {
            coordinator.workspaceProjectStore
        }

        private var project: WorkspaceProject? {
            store.project(id: projectID)
        }

        private var connectedRemoteHosts: [PairedHost] {
            settings.pairedHosts.filter {
                store.allowsRemoteHost(pairID: $0.id)
                    && coordinator.viewerConnectionManager?.connection(for: $0.id)?.isHostConnected == true
            }
        }

        private var pendingBindsForProject: [PendingProjectAgentBind] {
            store.pendingBinds.filter { $0.projectID == projectID }
        }

        var body: some View {
            if let project {
                let routes = MacProjectRouteResolver.routes(
                    for: project,
                    coordinator: coordinator,
                    tmuxService: tmuxService,
                    windowManager: windowManager,
                    settings: settings
                )
                let summary = ProjectLiveSummary(routes: routes)
                let leftRoute = workbenchState.resolvedLeft(in: routes)
                let rightRoute = workbenchState.resolvedRight(in: routes)
                let activeRoute = workbenchState.activeRoute(in: routes)

                VStack(spacing: 0) {
                    projectTabBar(project: project, routes: routes, summary: summary, activeRoute: activeRoute)
                    if let banner = store.offlineReadOnlyBannerText {
                        offlineBanner(banner)
                    }
                    if !pendingBindsForProject.isEmpty {
                        pendingBindsBanner
                    }
                    Divider()
                    workbenchContent(project: project, routes: routes, left: leftRoute, right: rightRoute)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .onChange(of: routes.map(\.agentID), initial: true) { _, _ in
                    workbenchState.reconcile(routes: routes)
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

        private func projectTabBar(
            project: WorkspaceProject,
            routes: [ProjectPaneRoute],
            summary: ProjectLiveSummary,
            activeRoute: ProjectPaneRoute?
        ) -> some View {
            let color = project.color.flatMap(RoomColor.init(rawValue:))
            return HStack(spacing: 0) {
                HStack(spacing: 6) {
                    RoomColorBar(color: color, width: 3)
                        .frame(height: 18)
                    if let emoji = project.emoji, !emoji.isEmpty {
                        RoomEmojiBadge(emoji: emoji)
                            .font(.caption)
                    } else {
                        Symbols.folderFill.image
                            .font(.caption)
                            .foregroundStyle(color?.swiftUIColor ?? Color.accentColor)
                    }
                    Text(project.name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if summary.hostCount > 1 {
                        Text("\(summary.hostCount) Hosts")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: .capsule)
                    }
                }
                .padding(.horizontal, 10)

                Divider()
                    .frame(height: 20)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 1) {
                        ForEach(routes) { route in
                            let isLeft = workbenchState.resolvedLeft(in: routes)?.agentID == route.agentID
                            let isRight = workbenchState.isSplit && workbenchState.resolvedRight(in: routes)?.agentID == route.agentID
                            let isSelected = isLeft || isRight

                            Button {
                                workbenchState.select(route.agentID)
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(statusDotColor(for: route))
                                        .frame(width: 7, height: 7)
                                    Text(route.title)
                                        .font(.caption.weight(isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                    Text(route.hostDisplayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: .capsule)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .tabStripItemStyle(
                                isSelected: isSelected,
                                isOnRightSplit: isRight,
                                isSplit: workbenchState.isSplit
                            )
                            .onDrag {
                                guard route.isOnline, let windowStableID = route.windowStableID else {
                                    return NSItemProvider()
                                }
                                let payload = WorkbenchTabDrag(
                                    workspaceID: nil,
                                    hostID: route.pairID,
                                    sessionName: route.sessionName ?? "",
                                    tab: .window(windowStableID),
                                    agentID: route.agentID
                                )
                                let provider = NSItemProvider()
                                if let data = try? JSONEncoder().encode(payload) {
                                    provider.registerDataRepresentation(
                                        forTypeIdentifier: UTType.ctrlxWorkbenchTab.identifier,
                                        visibility: .ownProcess
                                    ) { completion in
                                        completion(data, nil)
                                        return nil
                                    }
                                }
                                return provider
                            }
                            .contextMenu {
                                tabContextMenu(for: route, in: project, routes: routes)
                            }
                            .accessibilityIdentifier("project-tab-\(route.agentID.paneID.uuidString)")
                        }
                    }
                    .padding(.horizontal, 4)
                }

                Divider()
                    .frame(height: 20)

                HStack(spacing: 6) {
                    if let activeRoute, activeRoute.isOnline {
                        Button {
                            onOpenInRoom(activeRoute)
                        } label: {
                            Label("Open in Room", symbol: .arrowUpRightSquare)
                                .labelStyle(.iconOnly)
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Open focused Agent in its Room (\(activeRoute.sessionName ?? activeRoute.hostDisplayName))")
                        .accessibilityIdentifier("project-open-in-room")
                    }

                    if routes.count >= 2 {
                        Button {
                            if workbenchState.isSplit {
                                workbenchState.closeSplit()
                            } else if let target = activeRoute {
                                workbenchState.toggleSplit(for: target.agentID, in: routes)
                            }
                        } label: {
                            (workbenchState.isSplit ? Symbols.rectangleSplit2x1Fill : Symbols.rectangleSplit2x1).image
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help(workbenchState.isSplit ? "Close Split View" : "Split Side-by-Side")
                        .accessibilityIdentifier("project-toggle-split")
                    }

                    newAgentMenu(projectID: project.id)
                }
                .padding(.horizontal, 8)
            }
            .frame(height: 34)
            .background(settings.theme.chromeBackgroundColor)
        }

        private func newAgentMenu(projectID: UUID) -> some View {
            let allowsLocal = store.allowsLocalHostForProjects()
            return Menu {
                if allowsLocal {
                    Button {
                        onCreateLocalAgent(projectID)
                    } label: {
                        Label("New Agent on This Mac…", symbol: .laptopcomputer)
                    }
                }
                if !connectedRemoteHosts.isEmpty {
                    if allowsLocal {
                        Divider()
                    }
                    ForEach(connectedRemoteHosts) { host in
                        Button {
                            onCreateRemoteAgent(host, projectID)
                        } label: {
                            Label("New Agent on \(host.displayName)…", symbol: .laptopcomputer)
                        }
                    }
                }
            } label: {
                Label("New Agent", symbol: .plus)
                    .font(.caption.weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!store.canMutate || (!allowsLocal && connectedRemoteHosts.isEmpty))
            .help(store.canMutate ? "Create a new Agent on any Host in this Project" : "Reconnect to add Agents to this Project")
            .accessibilityIdentifier("project-new-agent-menu")
        }

        @ViewBuilder
        private func tabContextMenu(
            for route: ProjectPaneRoute,
            in project: WorkspaceProject,
            routes: [ProjectPaneRoute]
        ) -> some View {
            if routes.count >= 2 {
                let isRight = workbenchState.isSplit && workbenchState.resolvedRight(in: routes)?.agentID == route.agentID
                Button {
                    workbenchState.toggleSplit(for: route.agentID, in: routes)
                } label: {
                    Label(isRight ? "Close Split" : "Open in Right Split", symbol: .rectangleSplit2x1)
                }
            }

            if route.isOnline {
                Button {
                    onForkRoute(route)
                } label: {
                    Label("Fork…", symbol: .arrowTriangleBranch)
                }

                Button {
                    onOpenInRoom(route)
                } label: {
                    Label("Open in Room", symbol: .arrowUpRightSquare)
                }
            }

            let otherProjects = store.projects.filter { $0.id != project.id }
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
            .disabled(!store.canMutate)

            Divider()
            Button(role: .destructive) {
                Task { await moveMember(route.agentID, to: nil) }
            } label: {
                Label("Remove from Project", symbol: .xmark)
            }
            .disabled(!store.canMutate)
        }

        private func offlineBanner(_ text: String) -> some View {
            HStack(spacing: 6) {
                Symbols.wifiSlash.image
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.10))
        }

        private var pendingBindsBanner: some View {
            VStack(spacing: 4) {
                ForEach(pendingBindsForProject) { pending in
                    HStack(spacing: 8) {
                        Symbols.exclamationmarkTriangle.image
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("Created “\(pending.agentDisplayName)” in Rooms, but adding it to this Project failed: \(pending.lastError)")
                            .font(.caption)
                            .lineLimit(2)
                        Spacer()
                        Button("Retry Bind") {
                            retryingBindID = pending.id
                            Task {
                                defer { retryingBindID = nil }
                                do {
                                    try await store.retryPendingBind(id: pending.id)
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(retryingBindID == pending.id || !store.canMutate)
                        .accessibilityIdentifier("project-retry-bind-\(pending.id.uuidString)")

                        Button {
                            store.dismissPendingBind(id: pending.id)
                        } label: {
                            Symbols.xmark.image
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
                }
            }
        }

        @ViewBuilder
        private func workbenchContent(
            project: WorkspaceProject,
            routes: [ProjectPaneRoute],
            left: ProjectPaneRoute?,
            right: ProjectPaneRoute?
        ) -> some View {
            if routes.isEmpty {
                ContentUnavailableView {
                    Label("No Agents in \(project.name)", symbol: .sparkles)
                } description: {
                    Text("Create a new Agent on This Mac or a paired Host, or move an existing Agent tab here from Rooms via context menu or drag-and-drop.")
                } actions: {
                    newAgentMenu(projectID: project.id)
                        .buttonStyle(.borderedProminent)
                }
            } else if workbenchState.isSplit, let left, let right {
                GeometryReader { proxy in
                    let totalWidth = proxy.size.width
                    let leftWidth = max(0, totalWidth * workbenchState.splitRatio - SplitLayout.dividerWidth / 2)
                    HStack(spacing: 0) {
                        paneHostContainer(route: left, side: .left)
                            .frame(width: leftWidth)
                            .frame(maxHeight: .infinity)
                        splitDivider(totalWidth: totalWidth)
                        paneHostContainer(route: right, side: .right)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if let left {
                paneContent(for: left)
                    .id(left.viewIdentity)
            }
        }

        private func paneHostContainer(route: ProjectPaneRoute, side: ProjectWorkbenchState.SplitSide) -> some View {
            let isFocused = workbenchState.focusedSide == side
            return VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor(for: route))
                        .frame(width: 6, height: 6)
                    Text(route.title)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                    Text(route.hostDisplayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if side == .right {
                        Button {
                            workbenchState.closeSplit()
                        } label: {
                            Symbols.xmark.image
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("Close split pane")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isFocused ? Color.accentColor.opacity(0.08) : Color.clear)
                .onTapGesture {
                    workbenchState.focusedSide = side
                }

                Divider()

                paneContent(for: route)
                    .id(route.viewIdentity)
                    .simultaneousGesture(TapGesture().onEnded {
                        workbenchState.focusedSide = side
                    })
            }
        }

        @ViewBuilder
        private func paneContent(for route: ProjectPaneRoute) -> some View {
            if !route.isOnline {
                offlinePanePlaceholder(for: route)
            } else {
                let companions = companionTabs(route)
                let currentSelection: ProjectCompanionSelection = {
                    let stored = selectedCompanionByAgent[route.agentID] ?? .terminal
                    if stored == .terminal || companions.contains(where: { $0.selection == stored }) {
                        return stored
                    }
                    return .terminal
                }()
                VStack(spacing: 0) {
                    companionStrip(for: route, companions: companions, selection: currentSelection)
                    Divider()
                    if currentSelection != .terminal {
                        companionContent(route, currentSelection)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        terminalPaneContent(for: route)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .onChange(of: latestOpenedCompanion(route)) { _, opened in
                    if let opened {
                        selectedCompanionByAgent[route.agentID] = opened
                    }
                }
            }
        }

        private func companionStrip(
            for route: ProjectPaneRoute,
            companions: [ProjectCompanionTabItem],
            selection: ProjectCompanionSelection
        ) -> some View {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        Button {
                            selectedCompanionByAgent[route.agentID] = .terminal
                        } label: {
                            Label("Agent", symbol: .terminal)
                                .font(.caption2.weight(selection == .terminal ? .semibold : .regular))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    selection == .terminal ? Color.accentColor.opacity(0.16) : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("project-companion-terminal")

                        ForEach(companions) { item in
                            let isSelected = selection == item.selection
                            HStack(spacing: 4) {
                                Button {
                                    selectedCompanionByAgent[route.agentID] = item.selection
                                } label: {
                                    Label(item.title, symbol: item.symbol)
                                        .font(.caption2.weight(isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    onCloseCompanion(route, item.selection)
                                    if isSelected {
                                        selectedCompanionByAgent[route.agentID] = .terminal
                                    }
                                } label: {
                                    Symbols.xmark.image
                                        .font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08),
                                in: Capsule()
                            )
                        }
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Button {
                        onForkRoute(route)
                    } label: {
                        Symbols.arrowTriangleBranch.image
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Fork this Agent into this Project")
                    .accessibilityIdentifier("project-pane-fork")

                    Menu {
                        Button {
                            if let next = onOpenCompanion(route, .files) {
                                selectedCompanionByAgent[route.agentID] = next
                            }
                        } label: {
                            Label("Open Files", symbol: .folder)
                        }
                        Button {
                            if let next = onOpenCompanion(route, .browser) {
                                selectedCompanionByAgent[route.agentID] = next
                            }
                        } label: {
                            Label("Open Browser", symbol: .globe)
                        }
                        Button {
                            if let next = onOpenCompanion(route, .simulator) {
                                selectedCompanionByAgent[route.agentID] = next
                            }
                        } label: {
                            Label("Open iOS Simulator", symbol: .iphone)
                        }
                    } label: {
                        Label("Resources", symbol: .plus)
                            .labelStyle(.iconOnly)
                            .font(.caption2)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Open linked Files, Browser, or iOS Simulator for this Agent")
                    .accessibilityIdentifier("project-open-companion-menu")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(settings.theme.chromeBackgroundColor.opacity(0.6))
        }

        @ViewBuilder
        private func terminalPaneContent(for route: ProjectPaneRoute) -> some View {
            if route.host == .local {
                if
                    let tmuxPaneID = route.tmuxPaneID,
                    let window = tmuxService.windows.first(where: { $0.panes.contains { $0.paneId == tmuxPaneID } }) {
                    let localRoom = tmuxService.room(named: window.sessionName)
                    let directoryPath = windowManager.paneStates[tmuxPaneID]?.currentPath
                        ?? FileManager.default.homeDirectoryForCurrentUser.path
                    WindowPaneLayoutView(
                        window: window,
                        onOpenURL: { url, paneID, behavior in
                            let handled = onOpenLocalURL(url, directoryPath, localRoom, window, paneID, behavior)
                            if handled, let opened = latestOpenedCompanion(route) {
                                selectedCompanionByAgent[route.agentID] = opened
                            }
                            return handled
                        }
                    )
                } else {
                    offlinePanePlaceholder(for: route)
                }
            } else if
                let pairID = route.pairID,
                let connection = coordinator.viewerConnectionManager?.connection(for: pairID),
                connection.isHostConnected,
                let tmuxPaneID = route.tmuxPaneID,
                let remoteWindow = coordinator.remoteRoomStore?.windows(for: pairID).first(where: {
                    $0.panes.contains { $0.paneId == tmuxPaneID }
                }) {
                RemoteWindowPaneLayoutView(
                    window: remoteWindow,
                    connection: connection,
                    settings: settings,
                    onOpenURL: { url, paneID, behavior in
                        let handled = onOpenRemoteURL(url, pairID, remoteWindow.sessionName, remoteWindow.id, paneID, behavior)
                        if handled, let opened = latestOpenedCompanion(route) {
                            selectedCompanionByAgent[route.agentID] = opened
                        }
                        return handled
                    }
                )
            } else {
                offlinePanePlaceholder(for: route)
            }
        }

        private func offlinePanePlaceholder(for route: ProjectPaneRoute) -> some View {
            ContentUnavailableView {
                Label(route.title, symbol: .wifiSlash)
            } description: {
                Text(route.subtitle ?? "\(route.hostDisplayName) is currently offline.")
            } actions: {
                if store.canMutate {
                    Button("Remove from Project", role: .destructive) {
                        Task { await moveMember(route.agentID, to: nil) }
                    }
                }
            }
        }

        private func splitDivider(totalWidth: CGFloat) -> some View {
            let active = isDividerHovered || isDividerDragging
            return ZStack {
                Rectangle()
                    .fill(
                        isDividerDragging
                            ? Color.accentColor.opacity(0.85)
                            : (active ? Color.accentColor.opacity(0.45) : Color.primary.opacity(contrast == .increased ? 0.35 : 0.14))
                    )
                    .frame(width: active ? 2 : 1)
                    .ctrlxAnimation(.snappy, value: active, skipWhenReduced: true)
            }
            .frame(width: SplitLayout.dividerWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle().inset(by: -4))
            .pointerStyle(.frameResize(position: .leading))
            .onHover { isDividerHovered = $0 }
            .onTapGesture(count: 2) {
                guard abs(workbenchState.splitRatio - 0.5) > 0.001 else { return }
                CtrlxMotion.withAnimation(.standard, reduceMotion: reduceMotion) {
                    workbenchState.splitRatio = 0.5
                }
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        guard totalWidth > 0 else { return }
                        if dragInitialRatio == nil {
                            dragInitialRatio = workbenchState.splitRatio
                            isDividerDragging = true
                            didSnapToCenter = abs(workbenchState.splitRatio - 0.5) <= SplitLayout.centerSnapThreshold
                        }
                        let initial = dragInitialRatio ?? workbenchState.splitRatio
                        let raw = initial + (value.translation.width / totalWidth)
                        let clamped = min(max(raw, SplitLayout.minRatio), SplitLayout.maxRatio)
                        if abs(clamped - 0.5) <= SplitLayout.centerSnapThreshold {
                            workbenchState.splitRatio = 0.5
                            if !didSnapToCenter {
                                didSnapToCenter = true
                                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                            }
                        } else {
                            didSnapToCenter = false
                            workbenchState.splitRatio = clamped
                        }
                    }
                    .onEnded { _ in
                        isDividerDragging = false
                        didSnapToCenter = false
                        dragInitialRatio = nil
                    }
            )
            .help("Drag to resize split · Double-click to reset to 50/50")
            .accessibilityIdentifier("project-split-divider")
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

        private func createAndMoveMember(_ agentID: AgentID, newProjectName name: String) async {
            do {
                let created = try await store.createProject(name: name)
                try await store.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: created.id
                )
                coordinator.activeWorkspaceMode = .project(created.id)
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveMember(_ agentID: AgentID, to targetProjectID: UUID?) async {
            do {
                try await store.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: targetProjectID
                )
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// Reference-backed registry holding per-Project `ProjectWorkbenchState` instances so
    /// switching between Projects preserves each Project's selected tabs and split layout
    /// without mutating SwiftUI `@State` during `body`.
    @MainActor
    final class MacProjectWorkbenchRegistry {
        private var states: [UUID: ProjectWorkbenchState] = [:]

        func state(for projectID: UUID) -> ProjectWorkbenchState {
            if let existing = states[projectID] {
                return existing
            }
            let created = ProjectWorkbenchState()
            states[projectID] = created
            return created
        }
    }

    struct ProjectAgentCreationTarget: Identifiable {
        let id = UUID()
        let projectID: UUID
        let remoteHost: PairedHost?
    }
#endif
