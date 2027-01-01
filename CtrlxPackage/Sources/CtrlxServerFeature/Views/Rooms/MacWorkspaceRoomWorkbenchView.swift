#if os(macOS)
    import AppKit
    import CtrlxCommon
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxServerCore
    import CtrlxServerRuntime
    import SwiftUI
    import UniformTypeIdentifiers

    extension UTType {
        static var ctrlxWorkspaceRoomTab: UTType {
            UTType(exportedAs: "com.jicezeng.ctrlx.workspace-room-tab")
        }
    }

    struct WorkspaceRoomTabDrag: Codable, Equatable, Sendable {
        @MainActor static var active: Self?

        let roomID: UUID
        let tab: WorkspaceRoomTabID
        var group: [WorkspaceRoomTabID]?
        var manualGroupID: UUID?
        var resourceKind: ResourceTabKind?
    }

    /// Unified mixed-Host Room workbench on macOS.
    ///
    /// Aggregates Agents AND Files / Browser / Simulator resources across Local Mac and
    /// paired Remote Hosts inside one unified tab strip with `Files → Browser → Simulator`
    /// automatic capsules, single-displayed-member manual merge, synced `WorkspaceRoomTabLayout`,
    /// independent per-Host routing, and mixed-Host split views.
    @MainActor
    struct MacWorkspaceRoomWorkbenchView: View {
        let roomID: UUID
        @Bindable var workbenchState: WorkspaceRoomWorkbenchState
        let onForkRoute: (WorkspaceRoomPaneRoute) -> Void
        let onOpenNotes: (WorkspaceRoom, Bool) -> Void
        let onCreateLocalAgent: (UUID) -> Void
        let onCreateRemoteAgent: (PairedHost, UUID) -> Void
        let onOpenLocalURL: (URL, String, LocalRoom?, LocalTmuxWindow, String, BrowserLinkBehavior?, WorkspaceRoomPaneRoute) -> Bool
        let onOpenRemoteURL: (URL, String, String, String, String, BrowserLinkBehavior?, WorkspaceRoomPaneRoute) -> Bool
        let onOpenTerminalFileLink: (TerminalFileLinkRequest, WorkspaceRoomPaneRoute) -> Void
        let roomResources: (WorkspaceRoom, [WorkspaceRoomPaneRoute]) -> [WorkspaceRoomResourceEntry]
        let onOpenResource: (ResourceTabKind, WorkspaceRoom, WorkspaceRoomPaneRoute, @escaping (WorkspaceRoomTabID) -> Void) -> Void
        let onCloseResource: (WorkspaceRoomResourceEntry) -> Void
        let resourceContent: (WorkspaceRoomResourceEntry, WorkspaceRoom, [WorkspaceRoomPaneRoute]) -> AnyView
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
        @State private var expandedGroup: RoomTabGroup?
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
                let resources = roomResources(room, routes)
                let strip = WorkspaceRoomTabStrip(routes: routes, resources: resources, layout: room.tabLayout)
                let routesByID = Dictionary(uniqueKeysWithValues: routes.map { ($0.agentID, $0) })
                let resourcesByID = Dictionary(uniqueKeysWithValues: resources.map { ($0.id, $0) })
                let summary = WorkspaceRoomLiveSummary(routes: routes)
                let leftTab = workbenchState.resolvedLeftTab(in: routes, resources: resources)
                let rightTab = workbenchState.resolvedRightTab(in: routes, resources: resources)
                let activeTab = workbenchState.activeTab(in: routes, resources: resources)
                let activeRoute = workbenchState.activeRoute(in: routes)

                VStack(spacing: 0) {
                    roomTabBar(
                        room: room,
                        routes: routes,
                        resources: resources,
                        strip: strip,
                        routesByID: routesByID,
                        resourcesByID: resourcesByID,
                        summary: summary,
                        leftTab: leftTab,
                        rightTab: rightTab,
                        activeTab: activeTab,
                        activeRoute: activeRoute
                    )
                    if let banner = store.offlineReadOnlyBannerText {
                        offlineBanner(banner)
                    }
                    if !pendingBindsForRoom.isEmpty {
                        pendingBindsBanner
                    }
                    Divider()
                    workbenchContent(
                        room: room,
                        routes: routes,
                        resources: resources,
                        routesByID: routesByID,
                        resourcesByID: resourcesByID,
                        leftTab: leftTab,
                        rightTab: rightTab
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .onChange(of: strip.catalog, initial: true) { _, _ in
                    workbenchState.reconcile(routes: routes, resources: resources)
                }
                .onChange(of: RoomTabEntry.groupSelection(activeTab, in: strip.entries), initial: true) { _, selected in
                    if let selected {
                        workbenchState.lastSelectedGroupTabs[selected.group] = selected.tab
                    }
                }
                .onChange(of: activeTab) { _, _ in
                    expandedGroup = nil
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

        // MARK: - Unified Room Tab Bar

        private func roomTabBar(
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            summary: WorkspaceRoomLiveSummary,
            leftTab: WorkspaceRoomTabID?,
            rightTab: WorkspaceRoomTabID?,
            activeTab: WorkspaceRoomTabID?,
            activeRoute: WorkspaceRoomPaneRoute?
        ) -> some View {
            let color = room.color.flatMap(RoomColor.init(rawValue:))
            let totalTabs = routes.count + resources.count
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
                    HStack(spacing: 2) {
                        ForEach(strip.entries) { entry in
                            switch entry {
                            case let .tab(tab):
                                singleTabView(
                                    tab,
                                    room: room,
                                    routes: routes,
                                    resources: resources,
                                    strip: strip,
                                    routesByID: routesByID,
                                    resourcesByID: resourcesByID,
                                    leftTab: leftTab,
                                    rightTab: rightTab
                                )
                            case let .group(groupID, members):
                                if let first = members.first {
                                    groupCapsuleView(
                                        groupID: groupID,
                                        first: first,
                                        members: members,
                                        room: room,
                                        routes: routes,
                                        resources: resources,
                                        strip: strip,
                                        routesByID: routesByID,
                                        resourcesByID: resourcesByID,
                                        leftTab: leftTab,
                                        rightTab: rightTab,
                                        activeTab: activeTab
                                    )
                                }
                            }
                        }

                        Color.clear
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                            .onDrop(of: [.ctrlxWorkspaceRoomTab], isTargeted: nil) { providers in
                                handleRoomDrop(providers, room: room, strip: strip) { drag in
                                    if let group = drag.group {
                                        return .moveGroup(group, before: nil, groupID: drag.manualGroupID, resourceKind: drag.resourceKind)
                                    }
                                    return .moveToEnd(drag.tab, after: nil, groupMembership: .leave)
                                }
                            }
                            .accessibilityIdentifier("workspace-room-trailing-drop")
                    }
                    .padding(.horizontal, 4)
                }

                Divider()
                    .frame(height: 20)

                HStack(spacing: 6) {
                    openResourceMenu(room: room, routes: routes, activeRoute: activeRoute)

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

                    if totalTabs >= 2 {
                        Button {
                            if workbenchState.isSplit {
                                workbenchState.closeSplit()
                            } else if let target = activeTab {
                                workbenchState.toggleSplit(for: target, in: routes, resources: resources)
                            }
                            recordFocusedLocalRouteInteraction(in: routes, resources: resources)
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

        @ViewBuilder
        private func singleTabView(
            _ tab: WorkspaceRoomTabID,
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            leftTab: WorkspaceRoomTabID?,
            rightTab: WorkspaceRoomTabID?
        ) -> some View {
            let isLeft = leftTab == tab
            let isRight = workbenchState.isSplit && rightTab == tab
            let isSelected = isLeft || isRight
            switch tab {
            case let .agent(agentID):
                if let route = routesByID[agentID] {
                    Button {
                        onUserNavigation?()
                        workbenchState.selectTab(tab)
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
                    .onDrag {
                        makeRoomTabProvider(
                            roomDrag: WorkspaceRoomTabDrag(roomID: room.id, tab: tab),
                            sidebarAgentRoute: route
                        )
                    } preview: {
                        Text(route.title)
                    }
                    .onDrop(of: [.ctrlxWorkspaceRoomTab], isTargeted: nil) { providers in
                        handleRoomDrop(providers, room: room, strip: strip) { drag in
                            if let group = drag.group {
                                guard !group.contains(tab) else { return nil }
                                return .moveGroup(group, before: tab, groupID: drag.manualGroupID, resourceKind: drag.resourceKind)
                            }
                            guard drag.tab != tab else { return nil }
                            if drag.tab.resourceKind != nil {
                                return .group(drag.tab, with: [tab])
                            }
                            return .move(drag.tab, before: tab, groupMembership: .leave)
                        }
                    }
                    .contextMenu {
                        tabContextMenu(for: route, in: room, routes: routes, resources: resources)
                    }
                    .accessibilityIdentifier("workspace-room-tab-\(route.agentID.paneID.uuidString)")
                }
            case let .resource(ref):
                if let entry = resourcesByID[ref] {
                    Button {
                        onUserNavigation?()
                        workbenchState.selectTab(tab)
                    } label: {
                        HStack(spacing: 5) {
                            PaneTabGroupStyle.symbol(for: entry.kind).image
                                .font(.caption2)
                                .foregroundStyle(PaneTabGroupStyle.color(for: entry.kind))
                            Text(entry.title)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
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
                        makeRoomTabProvider(roomDrag: WorkspaceRoomTabDrag(roomID: room.id, tab: tab))
                    } preview: {
                        Text(entry.title)
                    }
                    .accessibilityIdentifier("workspace-room-resource-tab-\(entry.tabID.uuidString)")
                }
            }
        }

        private func groupCapsuleView(
            groupID: RoomTabGroup,
            first: WorkspaceRoomTabID,
            members: [WorkspaceRoomTabID],
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            leftTab: WorkspaceRoomTabID?,
            rightTab: WorkspaceRoomTabID?,
            activeTab: WorkspaceRoomTabID?
        ) -> some View {
            let color: Color
            let fallbackName: String
            let resourceSymbol: Symbols?
            let manualUUID: UUID?
            let resourceKind: ResourceTabKind?
            switch groupID {
            case let .resource(kind):
                color = PaneTabGroupStyle.color(for: kind)
                fallbackName = kind.displayName
                resourceSymbol = PaneTabGroupStyle.symbol(for: kind)
                manualUUID = nil
                resourceKind = kind
            case let .manual(uuid):
                color = PaneTabGroupStyle.color(for: uuid.uuidString)
                fallbackName = title(for: first, routesByID: routesByID, resourcesByID: resourcesByID)
                resourceSymbol = nil
                manualUUID = uuid
                resourceKind = nil
            }
            let lastSelected = workbenchState.lastSelectedGroupTabs[groupID]
            let displayed = RoomTabEntry.titleMember(in: members, selected: activeTab, lastSelected: lastSelected) ?? first
            let mergeTargets = strip.mergeTargets(
                for: .group(groupID, members),
                selected: activeTab,
                lastSelected: lastSelected
            )
            let name = title(for: displayed, routesByID: routesByID, resourcesByID: resourcesByID)
            let label = name.isEmpty ? fallbackName : name
            let isSelected = (leftTab.map(members.contains) ?? false) || (workbenchState.isSplit && (rightTab.map(members.contains) ?? false))
            let countLabel = members.count == 1 ? "1 tab" : "\(members.count.formatted()) tabs"

            return HStack(spacing: 0) {
                Button {
                    onUserNavigation?()
                    workbenchState.selectTab(displayed)
                    recordLocalTabInteraction(displayed, routesByID: routesByID)
                } label: {
                    HStack(spacing: 5) {
                        if let resourceSymbol {
                            resourceSymbol.image
                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.primary : color)
                                .frame(width: 12)
                                .accessibilityHidden(true)
                        } else {
                            Symbols.checkmarkCircleFill.image
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .frame(width: 12)
                                .opacity(isSelected ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        Text(label)
                            .lineLimit(1)
                            .frame(maxWidth: 125)
                        Text(members.count.formatted())
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 8)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
                }
                .help("\(label) · \(countLabel)\nClick to open the current or last selected tab.")
                .accessibilityLabel("\(label), \(countLabel)")
                .accessibilityIdentifier("workspace-room-group-header-\(groupAccessibilityKey(groupID))")

                Button {
                    expandedGroup = expandedGroup == groupID ? nil : groupID
                } label: {
                    Symbols.chevronDown.image
                        .font(.caption2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                }
                .help("Show Tabs")
                .accessibilityLabel("Show Tabs in \(label)")
                .accessibilityIdentifier("workspace-room-group-disclosure-\(groupAccessibilityKey(groupID))")
            }
            .buttonStyle(.plain)
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(color)
            .background(color.opacity(isSelected ? 0.18 : 0.08), in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(color.opacity(isSelected ? 1 : 0.55), lineWidth: isSelected ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 3)
            .contextMenu {
                if !groupID.isAutomatic {
                    Button("Ungroup Tabs") {
                        Task { await applyRoomTabLayoutEdit(.ungroup(first), strip: strip, roomID: room.id) }
                    }
                }
            }
            .onDrag {
                makeRoomTabProvider(roomDrag: WorkspaceRoomTabDrag(
                    roomID: room.id,
                    tab: first,
                    group: members,
                    manualGroupID: manualUUID,
                    resourceKind: resourceKind
                ))
            } preview: {
                Text("\(label) (\(members.count))")
            }
            .onDrop(of: [.ctrlxWorkspaceRoomTab], isTargeted: nil) { providers in
                handleRoomDrop(providers, room: room, strip: strip) { drag in
                    if let draggingGroup = drag.group {
                        guard Set(draggingGroup) != Set(members) else { return nil }
                        return .moveGroup(draggingGroup, before: first, groupID: drag.manualGroupID, resourceKind: drag.resourceKind)
                    }
                    guard !members.contains(drag.tab), !mergeTargets.isEmpty else { return nil }
                    return .group(drag.tab, with: mergeTargets)
                }
            }
            .popover(isPresented: Binding(
                get: { expandedGroup == groupID },
                set: {
                    if !$0, expandedGroup == groupID {
                        expandedGroup = nil
                    }
                }
            ), arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(members, id: \.self) { member in
                            groupPopoverRow(
                                member: member,
                                groupID: groupID,
                                room: room,
                                routes: routes,
                                resources: resources,
                                strip: strip,
                                routesByID: routesByID,
                                resourcesByID: resourcesByID,
                                leftTab: leftTab,
                                rightTab: rightTab
                            )
                        }
                    }
                    .padding(6)
                }
                .frame(minWidth: 230)
                .frame(height: min(360, CGFloat(members.count) * 38 + 12))
                .fixedSize(horizontal: true, vertical: false)
            }
        }

        @ViewBuilder
        private func groupPopoverRow(
            member: WorkspaceRoomTabID,
            groupID: RoomTabGroup,
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            strip: WorkspaceRoomTabStrip,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            leftTab: WorkspaceRoomTabID?,
            rightTab: WorkspaceRoomTabID?
        ) -> some View {
            let isSelected = leftTab == member || (workbenchState.isSplit && rightTab == member)
            let totalTabs = routes.count + resources.count
            HStack(spacing: 6) {
                Button {
                    onUserNavigation?()
                    workbenchState.selectTab(member)
                    recordLocalTabInteraction(member, routesByID: routesByID)
                    expandedGroup = nil
                } label: {
                    HStack(spacing: 6) {
                        switch member {
                        case let .agent(agentID):
                            if let route = routesByID[agentID] {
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
                        case let .resource(ref):
                            if let entry = resourcesByID[ref] {
                                PaneTabGroupStyle.symbol(for: entry.kind).image
                                    .font(.caption2)
                                    .foregroundStyle(PaneTabGroupStyle.color(for: entry.kind))
                                Text(entry.title)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                Text(entry.hostDisplayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: .capsule)
                                if let sourceTitle = entry.sourceAgentTitle, !sourceTitle.isEmpty {
                                    Text(sourceTitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if case let .resource(ref) = member, let entry = resourcesByID[ref], let sourceAgent = entry.sourceAgentID {
                    Button {
                        onUserNavigation?()
                        workbenchState.selectTab(.agent(sourceAgent))
                        recordLocalTabInteraction(.agent(sourceAgent), routesByID: routesByID)
                        expandedGroup = nil
                    } label: {
                        Symbols.arrowTurnLeftUp.image
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Return to source Agent")
                }

                if totalTabs >= 2 {
                    Button {
                        workbenchState.toggleSplit(for: member, in: routes, resources: resources)
                        recordFocusedLocalRouteInteraction(in: routes, resources: resources)
                        expandedGroup = nil
                    } label: {
                        Symbols.rectangleSplit2x1.image
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Open in Right Split")
                }

                if case let .resource(ref) = member, let entry = resourcesByID[ref], entry.kind != .simulator || entry.pairID == nil {
                    Button {
                        onCloseResource(entry)
                    } label: {
                        Symbols.xmark.image
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Close \(entry.title)")
                }
            }
            .padding(.horizontal, 4)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear, in: .rect(cornerRadius: 5))
            .onDrag {
                makeRoomTabProvider(
                    roomDrag: WorkspaceRoomTabDrag(roomID: room.id, tab: member),
                    sidebarAgentRoute: member.agentID.flatMap { routesByID[$0] }
                )
            } preview: {
                Text(title(for: member, routesByID: routesByID, resourcesByID: resourcesByID))
            }
            .onDrop(of: [.ctrlxWorkspaceRoomTab], isTargeted: nil) { providers in
                handleRoomDrop(providers, room: room, strip: strip) { drag in
                    guard drag.group == nil, drag.tab != member else { return nil }
                    let membership: WorkspaceRoomTabLayout.GroupMembership = groupID.isAutomatic ? .leave : .keep
                    return .move(drag.tab, before: member, groupMembership: membership)
                }
            }
            .contextMenu {
                if !groupID.isAutomatic {
                    Button("Remove from Group") {
                        Task { await applyRoomTabLayoutEdit(.moveToEnd(member, after: nil, groupMembership: .leave), strip: strip, roomID: room.id) }
                    }
                    Button("Ungroup All Tabs") {
                        Task { await applyRoomTabLayoutEdit(.ungroup(member), strip: strip, roomID: room.id) }
                    }
                }
            }
        }

        private func openResourceMenu(
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            activeRoute: WorkspaceRoomPaneRoute?
        ) -> some View {
            let onlineRoutes = routes.filter { $0.isOnline && $0.sessionName != nil }
            let targetRoute = activeRoute.flatMap { $0.isOnline && $0.sessionName != nil ? $0 : nil } ?? onlineRoutes.first
            return Menu {
                if let targetRoute {
                    Section(targetRoute.hostDisplayName) {
                        Button {
                            openResource(.files, room: room, route: targetRoute)
                        } label: {
                            Label("Open Files", symbol: .folder)
                        }
                        Button {
                            openResource(.browser, room: room, route: targetRoute)
                        } label: {
                            Label("Open Browser", symbol: .globe)
                        }
                        Button {
                            openResource(.simulator, room: room, route: targetRoute)
                        } label: {
                            Label("Open iOS Simulator", symbol: .iphone)
                        }
                    }
                    let otherHostRoutes = Self.distinctHostRoutes(from: onlineRoutes, excludingHostID: targetRoute.hostID)
                    if !otherHostRoutes.isEmpty {
                        Divider()
                        ForEach(otherHostRoutes) { route in
                            Menu(route.hostDisplayName) {
                                Button {
                                    openResource(.files, room: room, route: route)
                                } label: {
                                    Label("Open Files", symbol: .folder)
                                }
                                Button {
                                    openResource(.browser, room: room, route: route)
                                } label: {
                                    Label("Open Browser", symbol: .globe)
                                }
                                Button {
                                    openResource(.simulator, room: room, route: route)
                                } label: {
                                    Label("Open iOS Simulator", symbol: .iphone)
                                }
                            }
                        }
                    }
                }
            } label: {
                Label("Open Resource", symbol: .folderBadgePlus)
                    .labelStyle(.iconOnly)
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(targetRoute == nil)
            .help(targetRoute.map { "Open Files, Browser, or iOS Simulator in \(room.name) (\($0.hostDisplayName))" } ?? "No online Agent in this Room")
            .accessibilityIdentifier("workspace-room-open-resource-menu")
        }

        private func openResource(_ kind: ResourceTabKind, room: WorkspaceRoom, route: WorkspaceRoomPaneRoute) {
            onOpenResource(kind, room, route) { openedTab in
                workbenchState.selectTab(openedTab)
            }
        }

        private static func distinctHostRoutes(
            from routes: [WorkspaceRoomPaneRoute],
            excludingHostID: UUID
        ) -> [WorkspaceRoomPaneRoute] {
            var seen: Set<UUID> = [excludingHostID]
            return routes.filter { seen.insert($0.hostID).inserted }
        }

        private func makeRoomTabProvider(
            roomDrag: WorkspaceRoomTabDrag,
            sidebarAgentRoute: WorkspaceRoomPaneRoute? = nil
        ) -> NSItemProvider {
            WorkspaceRoomTabDrag.active = roomDrag
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkspaceRoomTab.identifier, visibility: .ownProcess) { complete in
                do {
                    complete(try JSONEncoder().encode(roomDrag), nil)
                } catch {
                    complete(nil, error)
                }
                return nil
            }
            if
                let route = sidebarAgentRoute,
                route.isOnline,
                let windowStableID = route.windowStableID {
                let sidebarDrag = WorkbenchTabDrag(
                    workspaceID: nil,
                    hostID: route.pairID,
                    sessionName: route.sessionName ?? "",
                    tab: .window(windowStableID),
                    agentID: route.agentID
                )
                provider.registerDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkbenchTab.identifier, visibility: .ownProcess) { complete in
                    do {
                        complete(try JSONEncoder().encode(sidebarDrag), nil)
                    } catch {
                        complete(nil, error)
                    }
                    return nil
                }
            }
            return provider
        }

        private func handleRoomDrop(
            _ providers: [NSItemProvider],
            room: WorkspaceRoom,
            strip: WorkspaceRoomTabStrip,
            makeEdit: @escaping @MainActor (WorkspaceRoomTabDrag) -> WorkspaceRoomTabLayout.Edit?
        ) -> Bool {
            defer { WorkspaceRoomTabDrag.active = nil }
            guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.ctrlxWorkspaceRoomTab.identifier) }) else {
                return false
            }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.ctrlxWorkspaceRoomTab.identifier) { data, _ in
                guard let data, let drag = try? JSONDecoder().decode(WorkspaceRoomTabDrag.self, from: data) else { return }
                Task { @MainActor in
                    guard drag.roomID == room.id, let edit = makeEdit(drag) else { return }
                    await applyRoomTabLayoutEdit(edit, strip: strip, roomID: room.id)
                }
            }
            return true
        }

        private func applyRoomTabLayoutEdit(
            _ edit: WorkspaceRoomTabLayout.Edit,
            strip: WorkspaceRoomTabStrip,
            roomID: UUID
        ) async {
            do {
                _ = try await store.updateRoomTabLayout(roomID: roomID) { current, _ in
                    try strip.applyingOrThrowing(edit, to: current)
                }
            } catch {
                actionError = error.localizedDescription
            }
        }

        private func title(
            for tab: WorkspaceRoomTabID,
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry]
        ) -> String {
            switch tab {
            case let .agent(agentID):
                routesByID[agentID]?.title ?? "Agent"
            case let .resource(ref):
                resourcesByID[ref]?.title ?? ref.kind.displayName
            }
        }

        private func groupAccessibilityKey(_ group: RoomTabGroup) -> String {
            switch group {
            case let .resource(kind): kind.rawValue
            case let .manual(id): id.uuidString
            }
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
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry]
        ) -> some View {
            if routes.count + resources.count >= 2 {
                let isRight = workbenchState.isSplit && workbenchState.resolvedRightTab(in: routes, resources: resources) == .agent(route.agentID)
                Button {
                    workbenchState.toggleSplit(for: .agent(route.agentID), in: routes, resources: resources)
                    recordFocusedLocalRouteInteraction(in: routes, resources: resources)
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

        // MARK: - Content & Split Panes

        @ViewBuilder
        private func workbenchContent(
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
            leftTab: WorkspaceRoomTabID?,
            rightTab: WorkspaceRoomTabID?
        ) -> some View {
            if routes.isEmpty && resources.isEmpty {
                ContentUnavailableView {
                    Label("No Agents in \(room.name)", symbol: .sparkles)
                } description: {
                    Text("Create a new Agent on This Mac or a paired Host, or move an existing Agent tab here via context menu or drag-and-drop.")
                } actions: {
                    newAgentMenu(roomID: room.id)
                        .buttonStyle(.borderedProminent)
                }
            } else if workbenchState.isSplit, let leftTab, let rightTab {
                GeometryReader { proxy in
                    let totalWidth = proxy.size.width
                    let leftWidth = max(0, totalWidth * workbenchState.splitRatio - SplitLayout.dividerWidth / 2)
                    HStack(spacing: 0) {
                        splitPaneContainer(
                            tab: leftTab,
                            side: .left,
                            room: room,
                            routes: routes,
                            resources: resources,
                            routesByID: routesByID,
                            resourcesByID: resourcesByID
                        )
                        .frame(width: leftWidth)
                        .frame(maxHeight: .infinity)
                        splitDivider(totalWidth: totalWidth)
                        splitPaneContainer(
                            tab: rightTab,
                            side: .right,
                            room: room,
                            routes: routes,
                            resources: resources,
                            routesByID: routesByID,
                            resourcesByID: resourcesByID
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if let leftTab {
                tabContent(
                    for: leftTab,
                    room: room,
                    routes: routes,
                    routesByID: routesByID,
                    resourcesByID: resourcesByID
                )
            }
        }

        private func splitPaneContainer(
            tab: WorkspaceRoomTabID,
            side: WorkspaceRoomWorkbenchState.SplitSide,
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry],
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry]
        ) -> some View {
            let isFocused = workbenchState.focusedSide == side
            return VStack(spacing: 0) {
                HStack(spacing: 6) {
                    switch tab {
                    case let .agent(agentID):
                        if let route = routesByID[agentID] {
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
                        }
                    case let .resource(ref):
                        if let entry = resourcesByID[ref] {
                            PaneTabGroupStyle.symbol(for: entry.kind).image
                                .font(.caption2)
                                .foregroundStyle(PaneTabGroupStyle.color(for: entry.kind))
                            Text(entry.title)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                            Text(entry.hostDisplayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if side == .right {
                        Button {
                            workbenchState.closeSplit()
                            recordFocusedLocalRouteInteraction(in: routes, resources: resources)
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
                    recordLocalTabInteraction(tab, routesByID: routesByID)
                }

                Divider()

                tabContent(
                    for: tab,
                    room: room,
                    routes: routes,
                    routesByID: routesByID,
                    resourcesByID: resourcesByID
                )
                .simultaneousGesture(TapGesture().onEnded {
                    onUserNavigation?()
                    workbenchState.focusedSide = side
                    recordLocalTabInteraction(tab, routesByID: routesByID)
                })
            }
        }

        private func recordLocalTabInteraction(
            _ tab: WorkspaceRoomTabID,
            routesByID: [AgentID: WorkspaceRoomPaneRoute]
        ) {
            guard case let .agent(agentID) = tab, let route = routesByID[agentID] else { return }
            recordLocalRouteInteraction(route)
        }

        private func recordFocusedLocalRouteInteraction(
            in routes: [WorkspaceRoomPaneRoute],
            resources: [WorkspaceRoomResourceEntry] = []
        ) {
            guard
                let activeTab = workbenchState.activeTab(in: routes, resources: resources),
                case let .agent(agentID) = activeTab,
                let focused = routes.first(where: { $0.agentID == agentID }) else { return }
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
        private func tabContent(
            for tab: WorkspaceRoomTabID,
            room: WorkspaceRoom,
            routes: [WorkspaceRoomPaneRoute],
            routesByID: [AgentID: WorkspaceRoomPaneRoute],
            resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry]
        ) -> some View {
            switch tab {
            case let .agent(agentID):
                if let route = routesByID[agentID] {
                    if !route.isOnline {
                        offlinePanePlaceholder(for: route)
                    } else {
                        terminalPaneContent(for: route)
                            .id(route.viewIdentity)
                    }
                } else {
                    ContentUnavailableView("Agent Unavailable", symbol: .exclamationmarkTriangle, description: "This Agent is no longer in the Room.")
                }
            case let .resource(ref):
                if let entry = resourcesByID[ref] {
                    VStack(spacing: 0) {
                        resourceBanner(for: entry, room: room)
                        Divider()
                        resourceContent(entry, room, routes)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .id(entry.id)
                } else {
                    ContentUnavailableView("Resource Unavailable", symbol: .exclamationmarkTriangle, description: "This resource is no longer open.")
                }
            }
        }

        private func resourceBanner(for entry: WorkspaceRoomResourceEntry, room: WorkspaceRoom) -> some View {
            HStack(spacing: 8) {
                PaneTabGroupStyle.symbol(for: entry.kind).image
                    .font(.caption)
                    .foregroundStyle(PaneTabGroupStyle.color(for: entry.kind))
                Text(entry.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(entry.hostDisplayName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: .capsule)
                if let sourceTitle = entry.sourceAgentTitle, let sourceAgentID = entry.sourceAgentID {
                    Button {
                        onUserNavigation?()
                        workbenchState.selectTab(.agent(sourceAgentID))
                    } label: {
                        Label("Source: \(sourceTitle)", symbol: .arrowTurnLeftUp)
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Return to source Agent")
                }
                Spacer()
                if entry.kind != .simulator || entry.pairID == nil {
                    Button {
                        onCloseResource(entry)
                    } label: {
                        Symbols.xmark.image
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Close \(entry.title)")
                }
            }
            .padding(.horizontal, 10)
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
                            onOpenLocalURL(url, directoryPath, localRoom, scopedWindow, paneID, behavior, route)
                        }
                    )
                    .environment(\.openTerminalFileLink) { request in
                        onOpenTerminalFileLink(request, route)
                    }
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
                        onOpenRemoteURL(url, pairID, scopedRemoteWindow.sessionName, scopedRemoteWindow.id, paneID, behavior, route)
                    }
                )
                .environment(\.openTerminalFileLink) { request in
                    onOpenTerminalFileLink(request, route)
                }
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
