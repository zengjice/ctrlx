#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxServerCore
    import CtrlxServerRuntime
    import SwiftUI

    enum WorkspaceRoomCompanionTabKind: String, Hashable, Sendable {
        case files
        case browser
        case simulator
    }

    enum WorkspaceRoomCompanionSelection: Equatable, Hashable, Sendable {
        case terminal
        case file(UUID)
        case browser(UUID)
        case simulator(UUID)
    }

    struct WorkspaceRoomCompanionTabItem: Identifiable, Equatable, Hashable, Sendable {
        let selection: WorkspaceRoomCompanionSelection
        let title: String
        let kind: WorkspaceRoomCompanionTabKind

        var id: WorkspaceRoomCompanionSelection {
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

    /// Unified mixed-Host Room workbench on macOS.
    ///
    /// Renders Agent tabs across Local Mac and paired Remote Hosts inside one top-level
    /// Room workspace with pane-isolated rendering (`scopedToPane(paneID:)`), independent
    /// per-pane routing, unified Room Notes routed via `WorkspaceRoomNotesPolicy`, and
    /// linked Files / Browser / Simulator companion tabs keyed by `route.viewIdentity`.
    @MainActor
    struct MacWorkspaceRoomWorkbenchView: View {
        let roomID: UUID
        @Bindable var workbenchState: WorkspaceRoomWorkbenchState
        let onForkRoute: (WorkspaceRoomPaneRoute) -> Void
        let onOpenNotes: (WorkspaceRoom, Bool) -> Void
        let onCreateLocalAgent: (UUID) -> Void
        let onCreateRemoteAgent: (PairedHost, UUID) -> Void
        let onOpenLocalURL: (URL, String, LocalRoom?, LocalTmuxWindow, String, BrowserLinkBehavior?) -> Bool
        let onOpenRemoteURL: (URL, String, String, String, String, BrowserLinkBehavior?) -> Bool
        let companionTabs: (WorkspaceRoomPaneRoute) -> [WorkspaceRoomCompanionTabItem]
        let onOpenCompanion: (WorkspaceRoomPaneRoute, WorkspaceRoomCompanionTabKind) -> WorkspaceRoomCompanionSelection?
        let onCloseCompanion: (WorkspaceRoomPaneRoute, WorkspaceRoomCompanionSelection) -> Void
        let companionContent: (WorkspaceRoomPaneRoute, WorkspaceRoomCompanionSelection) -> AnyView
        let latestOpenedCompanion: (WorkspaceRoomPaneRoute) -> WorkspaceRoomCompanionSelection?
        var onUserNavigation: (() -> Void)?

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
        @State private var selectedCompanionByAgent: [AgentID: WorkspaceRoomCompanionSelection] = [:]
        @State private var creatingRoomForAgent: AgentID?
        @State private var newRoomName = ""

        private var store: WorkspaceRoomStore {
            coordinator.workspaceRoomStore
        }

        private var room: WorkspaceRoom? {
            store.room(id: roomID)
        }

        private var connectedRemoteHosts: [PairedHost] {
            settings.pairedHosts.filter {
                store.allowsRemoteHost(pairID: $0.id)
                    && coordinator.viewerConnectionManager?.connection(for: $0.id)?.isHostConnected == true
            }
        }

        private var pendingBindsForRoom: [PendingRoomAgentBind] {
            store.pendingBinds.filter { $0.roomID == roomID }
        }

        var body: some View {
            if let room {
                let routes = MacWorkspaceRoomRouteResolver.routes(
                    for: room,
                    coordinator: coordinator,
                    tmuxService: tmuxService,
                    windowManager: windowManager,
                    settings: settings
                )
                let summary = WorkspaceRoomLiveSummary(routes: routes)
                let leftRoute = workbenchState.resolvedLeft(in: routes)
                let rightRoute = workbenchState.resolvedRight(in: routes)
                let activeRoute = workbenchState.activeRoute(in: routes)

                VStack(spacing: 0) {
                    roomTabBar(room: room, routes: routes, summary: summary, activeRoute: activeRoute)
                    if let banner = store.offlineReadOnlyBannerText {
                        offlineBanner(banner)
                    }
                    if !pendingBindsForRoom.isEmpty {
                        pendingBindsBanner
                    }
                    Divider()
                    workbenchContent(room: room, routes: routes, left: leftRoute, right: rightRoute)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .onChange(of: routes.map(\.agentID), initial: true) { _, _ in
                    workbenchState.reconcile(routes: routes)
                }
                .alert("Move to New Room", isPresented: Binding(
                    get: { creatingRoomForAgent != nil },
                    set: {
                        if !$0 {
                            creatingRoomForAgent = nil
                        }
                    }
                )) {
                    TextField("Room name", text: $newRoomName)
                    Button("Create & Move") {
                        let trimmed = newRoomName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let agentID = creatingRoomForAgent, !trimmed.isEmpty {
                            creatingRoomForAgent = nil
                            newRoomName = ""
                            Task { await createAndMoveMember(agentID, newRoomName: trimmed) }
                        }
                    }
                    .disabled(newRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) {
                        creatingRoomForAgent = nil
                        newRoomName = ""
                    }
                }
                .alert("Room Action Failed", isPresented: Binding(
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
                    "Room Not Found",
                    symbol: .rectangleStack,
                    description: "This Room was deleted or belongs to another account."
                )
            }
        }

        private func roomTabBar(
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            summary: WorkspaceRoomLiveSummary,
            activeRoute: WorkspaceRoomPaneRoute?
        ) -> some View {
            let color = room.color.flatMap(RoomColor.init(rawValue:))
            return HStack(spacing: 0) {
                HStack(spacing: 6) {
                    RoomColorBar(color: color, width: 3)
                        .frame(height: 18)
                    if let emoji = room.emoji, !emoji.isEmpty {
                        RoomEmojiBadge(emoji: emoji)
                            .font(.caption)
                    } else {
                        Symbols.rectangleStackFill.image
                            .font(.caption)
                            .foregroundStyle(color?.swiftUIColor ?? Color.accentColor)
                    }
                    Text(room.name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if room.isPinned {
                        Symbols.pinFill.image
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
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
                                onUserNavigation?()
                                workbenchState.select(route.agentID)
                                recordLocalRouteInteraction(route)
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
                            .background {
                                if route.isOnline, let windowStableID = route.windowStableID {
                                    WindowTabDragSource(
                                        windowID: windowStableID,
                                        label: route.title,
                                        explicitDrag: WorkbenchTabDrag(
                                            workspaceID: nil,
                                            hostID: route.pairID,
                                            sessionName: route.sessionName ?? "",
                                            tab: .window(windowStableID),
                                            agentID: route.agentID
                                        ),
                                        allowsDetach: false
                                    ) { _ in }
                                }
                            }
                            .contextMenu {
                                tabContextMenu(for: route, in: room, routes: routes)
                            }
                            .accessibilityIdentifier("workspace-room-tab-\(route.agentID.paneID.uuidString)")
                        }
                    }
                    .padding(.horizontal, 4)
                }

                Divider()
                    .frame(height: 20)

                HStack(spacing: 6) {
                    Button {
                        onOpenNotes(room, false)
                    } label: {
                        Label("Notes", symbol: .noteText)
                            .labelStyle(.iconOnly)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Room Notes")
                    .accessibilityIdentifier("workspace-room-notes-button")

                    if routes.count >= 2 {
                        Button {
                            if workbenchState.isSplit {
                                workbenchState.closeSplit()
                            } else if let target = activeRoute {
                                workbenchState.toggleSplit(for: target.agentID, in: routes)
                            }
                            recordFocusedLocalRouteInteraction(in: routes)
                        } label: {
                            (workbenchState.isSplit ? Symbols.rectangleSplit2x1Fill : Symbols.rectangleSplit2x1).image
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help(workbenchState.isSplit ? "Close Split View" : "Split Side-by-Side")
                        .accessibilityIdentifier("workspace-room-toggle-split")
                    }

                    newAgentMenu(roomID: room.id)
                }
                .padding(.horizontal, 8)
            }
            .frame(height: 34)
            .background(settings.theme.chromeBackgroundColor)
        }

        private func newAgentMenu(roomID: UUID) -> some View {
            let allowsLocal = store.allowsLocalHostForRooms()
            return Menu {
                if allowsLocal {
                    Button {
                        onCreateLocalAgent(roomID)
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
                            onCreateRemoteAgent(host, roomID)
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
            .help(store.canMutate ? "Create a new Agent on any Host in this Room" : "Reconnect to add Agents to this Room")
            .accessibilityIdentifier("workspace-room-new-agent-menu")
        }

        @ViewBuilder
        private func tabContextMenu(
            for route: WorkspaceRoomPaneRoute,
            in room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute]
        ) -> some View {
            if routes.count >= 2 {
                let isRight = workbenchState.isSplit && workbenchState.resolvedRight(in: routes)?.agentID == route.agentID
                Button {
                    workbenchState.toggleSplit(for: route.agentID, in: routes)
                    recordFocusedLocalRouteInteraction(in: routes)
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
            }

            let otherRooms = store.rooms.filter { $0.id != room.id }
            Menu {
                ForEach(otherRooms) { target in
                    Button(target.name) {
                        Task { await moveMember(route.agentID, to: target.id) }
                    }
                }
                if !otherRooms.isEmpty {
                    Divider()
                }
                Button {
                    newRoomName = ""
                    creatingRoomForAgent = route.agentID
                } label: {
                    Label("New Room…", symbol: .plus)
                }
            } label: {
                Label("Move to Room…", symbol: .arrowRight)
            }
            .disabled(!store.canMutate)

            Divider()
            Button(role: .destructive) {
                Task { await moveMember(route.agentID, to: nil) }
            } label: {
                Label("Remove from Room", symbol: .xmark)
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
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.10))
        }

        private var pendingBindsBanner: some View {
            VStack(spacing: 4) {
                ForEach(pendingBindsForRoom) { pending in
                    HStack(spacing: 8) {
                        Symbols.exclamationmarkTriangle.image
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("Created “\(pending.agentDisplayName)” on its Host, but adding it to this Room failed: \(pending.lastError)")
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
                        .accessibilityIdentifier("workspace-room-retry-bind-\(pending.id.uuidString)")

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
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            left: WorkspaceRoomPaneRoute?,
            right: WorkspaceRoomPaneRoute?
        ) -> some View {
            if routes.isEmpty {
                ContentUnavailableView {
                    Label("No Agents in \(room.name)", symbol: .sparkles)
                } description: {
                    Text("Create a new Agent on This Mac or a paired Host, or move an existing Agent tab here via context menu or drag-and-drop.")
                } actions: {
                    newAgentMenu(roomID: room.id)
                        .buttonStyle(.borderedProminent)
                }
            } else if workbenchState.isSplit, let left, let right {
                GeometryReader { proxy in
                    let totalWidth = proxy.size.width
                    let leftWidth = max(0, totalWidth * workbenchState.splitRatio - SplitLayout.dividerWidth / 2)
                    HStack(spacing: 0) {
                        paneHostContainer(route: left, side: .left, routes: routes)
                            .frame(width: leftWidth)
                            .frame(maxHeight: .infinity)
                        splitDivider(totalWidth: totalWidth)
                        paneHostContainer(route: right, side: .right, routes: routes)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if let left {
                paneContent(for: left)
                    .id(left.viewIdentity)
            }
        }

        private func paneHostContainer(
            route: WorkspaceRoomPaneRoute,
            side: WorkspaceRoomWorkbenchState.SplitSide,
            routes: [WorkspaceRoomPaneRoute]
        ) -> some View {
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
                            recordFocusedLocalRouteInteraction(in: routes)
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
                    onUserNavigation?()
                    workbenchState.focusedSide = side
                    recordLocalRouteInteraction(route)
                }

                Divider()

                paneContent(for: route)
                    .id(route.viewIdentity)
                    .simultaneousGesture(TapGesture().onEnded {
                        onUserNavigation?()
                        workbenchState.focusedSide = side
                        recordLocalRouteInteraction(route)
                    })
            }
        }

        private func recordFocusedLocalRouteInteraction(in routes: [WorkspaceRoomPaneRoute]) {
            guard let focused = workbenchState.activeRoute(in: routes) else { return }
            recordLocalRouteInteraction(focused)
        }

        private func recordLocalRouteInteraction(_ route: WorkspaceRoomPaneRoute) {
            guard route.host == .local, route.isOnline, let paneID = route.tmuxPaneID else { return }
            coordinator.recordLocalPaneBrowsingInteraction(
                paneID: paneID,
                paneUUID: route.agentID.paneID
            )
        }

        @ViewBuilder
        private func paneContent(for route: WorkspaceRoomPaneRoute) -> some View {
            if !route.isOnline {
                offlinePanePlaceholder(for: route)
            } else {
                let companions = companionTabs(route)
                let currentSelection: WorkspaceRoomCompanionSelection = {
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
            for route: WorkspaceRoomPaneRoute,
            companions: [WorkspaceRoomCompanionTabItem],
            selection: WorkspaceRoomCompanionSelection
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
                        .accessibilityIdentifier("workspace-room-companion-terminal")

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
                    .help("Fork this Agent into this Room")
                    .accessibilityIdentifier("workspace-room-pane-fork")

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
                    .accessibilityIdentifier("workspace-room-open-companion-menu")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(settings.theme.chromeBackgroundColor.opacity(0.6))
        }

        @ViewBuilder
        private func terminalPaneContent(for route: WorkspaceRoomPaneRoute) -> some View {
            if route.host == .local {
                if
                    let tmuxPaneID = route.tmuxPaneID,
                    let window = tmuxService.windows.first(where: { $0.panes.contains { $0.paneId == tmuxPaneID } }),
                    let scopedWindow = window.scopedToPane(paneID: tmuxPaneID) {
                    let localRoom = tmuxService.room(named: scopedWindow.sessionName)
                    let directoryPath = windowManager.paneStates[tmuxPaneID]?.currentPath
                        ?? FileManager.default.homeDirectoryForCurrentUser.path
                    WindowPaneLayoutView(
                        window: scopedWindow,
                        onOpenURL: { url, paneID, behavior in
                            let handled = onOpenLocalURL(url, directoryPath, localRoom, scopedWindow, paneID, behavior)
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
                }),
                let scopedRemoteWindow = remoteWindow.scopedToPane(paneID: tmuxPaneID) {
                RemoteWindowPaneLayoutView(
                    window: scopedRemoteWindow,
                    connection: connection,
                    settings: settings,
                    onOpenURL: { url, paneID, behavior in
                        let handled = onOpenRemoteURL(url, pairID, scopedRemoteWindow.sessionName, scopedRemoteWindow.id, paneID, behavior)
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

        private func offlinePanePlaceholder(for route: WorkspaceRoomPaneRoute) -> some View {
            ContentUnavailableView {
                Label(route.title, symbol: .wifiSlash)
            } description: {
                Text(route.subtitle ?? "\(route.hostDisplayName) is currently offline.")
            } actions: {
                if store.canMutate {
                    Button("Remove from Room", role: .destructive) {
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
            .accessibilityIdentifier("workspace-room-split-divider")
        }

        private func statusDotColor(for route: WorkspaceRoomPaneRoute) -> Color {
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

        private func createAndMoveMember(_ agentID: AgentID, newRoomName name: String) async {
            do {
                let created = try await store.createRoom(name: name)
                try await store.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: created.id
                )
                coordinator.activeWorkspaceMode = .room(created.id)
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func moveMember(_ agentID: AgentID, to targetRoomID: UUID?) async {
            do {
                try await store.assignMember(
                    hostID: agentID.hostID,
                    paneID: agentID.paneID,
                    to: targetRoomID
                )
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// Reference-backed registry holding per-Room `WorkspaceRoomWorkbenchState` instances so
    /// switching between Rooms preserves each Room's selected tabs and split layout
    /// without mutating SwiftUI `@State` during `body`.
    @MainActor
    final class MacWorkspaceRoomWorkbenchRegistry {
        private var states: [UUID: WorkspaceRoomWorkbenchState] = [:]

        func state(for roomID: UUID) -> WorkspaceRoomWorkbenchState {
            if let existing = states[roomID] {
                return existing
            }
            let created = WorkspaceRoomWorkbenchState()
            states[roomID] = created
            return created
        }
    }

    struct WorkspaceRoomAgentCreationTarget: Identifiable {
        let id = UUID()
        let roomID: UUID
        let remoteHost: PairedHost?
    }
#endif
