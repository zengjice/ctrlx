#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI
    import UniformTypeIdentifiers

    struct WindowTabsPanel: View {
        let hostID: String
        let windows: [TmuxWindow]
        let files: [FileBrowserTab]
        var browsers: [RemoteBrowserTab] = []
        var simulators: [RemoteSimulatorTab] = []
        let selectedWindowID: String?
        let selectedFileID: UUID?
        var selectedBrowserID: UUID?
        var selectedSimulatorID: UUID?
        let selectedRoomTab: RoomTabID?
        let lastSelectedGroupTabs: [RoomTabGroup: RoomTabID]
        var canCloseSimulator = false
        var canCreateIndependentResources = false
        let isConnected: Bool
        let isCreatingWindow: Bool
        let onChoose: (WindowTabAction) -> Void
        let onReorderWindows: ([String]) async throws -> Void
        var topLevelTabOrder: [IOSTopLevelTabID] = []
        var ordersTabGroups = false
        var onReorderGroups: ([IOSTopLevelTabID], [IOSTopLevelTabID]?) -> Void = { _, _ in }
        var onReorderTopLevel: ([IOSTopLevelTabID]) -> Void = { _ in }
        let linkedTabOrder: [PaneLinkedTabID]
        let onReorderLinkedTabs: ([PaneLinkedTabID]) -> Void
        var sharedSessionID: UUID?
        var sharedTabLayout: RoomTabLayout?
        var onEditSharedTabs: ((RoomTabLayout.Edit) async throws -> Void)?
        var moveOptions: ((TmuxWindow) -> AgentTabMoveOptions?)?
        var resolvedHostUUID: UUID?
        var unifiedRoomTabs: UnifiedRoomTabsOverride?
        var onSelectRoomAgent: ((AgentID) -> Void)?
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @State private var creatingRoomFor: AgentTabMoveOptions?
        @State private var newRoomName = ""
        @State private var creatingWorkspaceRoomFor: (
            hostID: UUID,
            paneID: UUID,
            expectedSource: WorkspaceRoomStore.ExpectedMemberSource
        )?
        @State private var newWorkspaceRoomName = ""
        @State private var workspaceRoomMoveError: String?
        @Environment(\.dismiss) private var dismiss
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var pendingWindowOrder: [String]?
        @State private var reorderError: String?
        @State private var expandedGroup: RoomTabGroup?
        @State private var dropInsertion: TabDropInsertion?

        private var orderedWindows: [TmuxWindow] {
            guard let pendingWindowOrder else { return windows }
            return RemoteRoomOrder.applying(pendingWindowOrder, to: windows, sessionName: \.stableId)
        }

        private var linkedTabs: IOSPaneLinkedTabs {
            IOSPaneLinkedTabs(files: files, browsers: browsers, simulators: simulators, windows: orderedWindows, storedOrder: linkedTabOrder, ordersGroups: ordersTabGroups)
        }

        private var unifiedRoomItems: [UnifiedRoomTabItem] {
            guard let unifiedRoomTabs else { return [] }
            return UnifiedRoomTabsBuilder.items(
                routes: unifiedRoomTabs.routes,
                activeAgentID: unifiedRoomTabs.activeAgentID,
                activeWindow: orderedWindows.first,
                isTerminalVisible: selectedFileID == nil && selectedBrowserID == nil && selectedSimulatorID == nil,
                panesByAgentID: unifiedRoomTabs.panesByAgentID
            )
        }

        private var hasVisibleResources: Bool {
            !linkedTabs.items.isEmpty
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let layout = sharedTabLayout {
                        ScrollView {
                            VStack(spacing: 16) {
                                if unifiedRoomTabs != nil {
                                    if hasVisibleResources {
                                        LazyVStack(spacing: 0) { sharedTabs(layout, excludingWindows: true) }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(.background)
                                    }
                                    if !unifiedRoomItems.isEmpty {
                                        LazyVStack(spacing: 0) {
                                            ForEach(unifiedRoomItems) { item in
                                                unifiedRoomRow(item)
                                                    .frame(minHeight: 44)
                                                    .padding(.horizontal, 14)
                                                    .tabSeparator()
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.background)
                                    }
                                } else {
                                    LazyVStack(spacing: 0) { sharedTabs(layout, excludingWindows: false) }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.background)
                                }
                                VStack(alignment: .leading, spacing: 0) { newTabButtons }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.background)
                            }
                            .padding(.bottom, 16)
                        }
                        .background(Color(uiColor: .systemGroupedBackground))
                        .ctrlxScrollEdgeEffect(for: .top)
                    } else {
                        List {
                            legacyTabs
                            Section { newTabButtons }
                        }
                        .listStyle(.grouped)
                    }
                }
                .navigationTitle("Tabs")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .accessibilityIdentifier("window-tabs-panel")
            .alert("Move to New Folder Session", isPresented: .init(
                get: { creatingRoomFor != nil },
                set: {
                    if !$0 {
                        creatingRoomFor = nil
                    }
                }
            ), presenting: creatingRoomFor) { options in
                TextField("Folder Label", text: $newRoomName)
                Button("Move") { choose(.moveAgentTab(options.request(.newRoom(newRoomName)))) }
                    .disabled(newRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) { }
            } message: { options in
                Text(options.explanation)
            }
            .task(id: pendingWindowOrder) {
                guard let order = pendingWindowOrder else { return }
                defer { pendingWindowOrder = nil }
                do {
                    try await onReorderWindows(order)
                } catch is CancellationError { }
                catch { reorderError = error.localizedDescription }
            }
            .alert("Could Not Update Tabs", isPresented: .init(
                get: { reorderError != nil },
                set: {
                    if !$0 {
                        reorderError = nil
                    }
                }
            )) {
                Button("OK") { reorderError = nil }
            } message: {
                Text(reorderError ?? "")
            }
            .alert("Move to New Room", isPresented: .init(
                get: { creatingWorkspaceRoomFor != nil },
                set: {
                    if !$0 {
                        creatingWorkspaceRoomFor = nil
                    }
                }
            )) {
                TextField("Room Name", text: $newWorkspaceRoomName)
                Button("Create & Move") {
                    let trimmed = newWorkspaceRoomName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let target = creatingWorkspaceRoomFor, let store = workspaceRoomStore, !trimmed.isEmpty {
                        creatingWorkspaceRoomFor = nil
                        newWorkspaceRoomName = ""
                        Task {
                            do {
                                _ = try await store.createRoomAndAssignMember(
                                    name: trimmed,
                                    hostID: target.hostID,
                                    paneID: target.paneID,
                                    expectedSource: target.expectedSource
                                )
                            } catch {
                                workspaceRoomMoveError = error.localizedDescription
                            }
                        }
                    }
                }
                .disabled(newWorkspaceRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {
                    creatingWorkspaceRoomFor = nil
                    newWorkspaceRoomName = ""
                }
            }
            .alert("Could Not Move to Room", isPresented: .init(
                get: { workspaceRoomMoveError != nil },
                set: {
                    if !$0 {
                        workspaceRoomMoveError = nil
                    }
                }
            )) {
                Button("OK") { workspaceRoomMoveError = nil }
            } message: {
                Text(workspaceRoomMoveError ?? "")
            }
        }

        @ViewBuilder private var newTabButtons: some View {
            Button { choose(.newTerminal) } label: {
                Label("New Terminal", symbol: .terminal)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(!isConnected || isCreatingWindow)
            Button { choose(.newAgent) } label: {
                Label("New Agent…", symbol: .sparkles)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(!isConnected || isCreatingWindow)
            .accessibilityIdentifier("new-agent-window")
            if canCreateIndependentResources {
                Group {
                    Button { choose(.newResource(.files)) } label: {
                        Label("New Files", symbol: .folder)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    Button { choose(.newResource(.browser)) } label: {
                        Label("New Browser", symbol: .globe)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    Button { choose(.newResource(.simulator)) } label: {
                        Label("New iOS Simulator", symbol: .iphone)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }.disabled(!isConnected)
            }
        }

        @ViewBuilder private var legacyTabs: some View {
            if unifiedRoomTabs != nil {
                if !unifiedRoomItems.isEmpty {
                    Section("Agents") {
                        ForEach(unifiedRoomItems) { item in
                            unifiedRoomRow(item)
                        }
                    }
                }
            } else {
                Section("Windows") {
                    ForEach(orderedWindows, id: \.stableId) { window in
                        windowRow(window).moveDisabled(!isConnected || pendingWindowOrder != nil)
                    }
                    .onMove { source, destination in
                        guard isConnected, pendingWindowOrder == nil else { return }
                        let ids = windows.map(\.stableId)
                        let reordered = RemoteRoomOrder.moving(ids, fromOffsets: source, toOffset: destination)
                        if reordered != ids {
                            pendingWindowOrder = reordered
                        }
                    }
                }
            }
            ForEach(linkedTabs.resourceGroups) { group in
                let id = RoomTabGroup.resource(group.kind)
                let members = group.items.map(\.roomTabID)
                let displayedID = groupTitleMember(id, members: members) ?? members.first
                let displayedItem = displayedID.flatMap { target in group.items.first { $0.roomTabID == target } } ?? group.items.first
                let title = displayedItem.map(resourceTitle) ?? group.kind.displayName
                Section {
                    IOSTabGroupHeader(
                        isExpanded: expansion(id),
                        onSelect: displayedItem.map { item in { selectResource(item) } }
                    ) {
                        resourceGroupLabel(title, kind: group.kind, count: group.items.count)
                    }
                    if expandedGroup == id {
                        ForEach(group.items, id: \.self) { linkedRow($0) }
                            .onMove { source, destination in
                                onReorderLinkedTabs(linkedTabs.moving(source, to: destination, in: group))
                            }
                    }
                }
            }
        }

        private var resources: [RoomTabID: PaneLinkedTabID] {
            Dictionary(linkedTabs.items.map { ($0.roomTabID, $0) }, uniquingKeysWith: { first, _ in first })
        }

        private var sharedWindows: [RoomTabID: TmuxWindow] {
            Dictionary(orderedWindows.compactMap { window in
                window.roomTabID.map { ($0, window) }
            }, uniquingKeysWith: { first, _ in first })
        }

        private func sharedTabs(_ layout: RoomTabLayout, excludingWindows: Bool) -> some View {
            let windows = sharedWindows
            let resources = resources
            let entries = linkedTabs.sharedEntries(layout, topLevelOrder: topLevelTabOrder)
            let tabs = entries.flatMap(\.tabs).filter { !excludingWindows || resources[$0] != nil }
            return Group {
                if !excludingWindows {
                    ForEach(orderedWindows.filter { $0.roomTabID == nil }, id: \.stableId) { window in
                        windowRow(window).frame(minHeight: 44).padding(.horizontal, 14).tabSeparator()
                    }
                }
                ForEach(entries) { entry in
                    switch entry {
                    case let .tab(tab):
                        if !excludingWindows || resources[tab] != nil {
                            editTarget(tab, layout: layout) { sharedRow(tab, windows: windows, resources: resources) }
                        }
                    case let .group(group, tabs):
                        let displayedTabs = excludingWindows ? tabs.filter { resources[$0] != nil } : tabs
                        if let first = displayedTabs.first {
                            VStack(spacing: 0) {
                                let displayed = groupTitleMember(group, members: displayedTabs) ?? first
                                let mergeTargets = RoomTabEntry.mergeTargets(
                                    for: entry,
                                    selected: selectedRoomTab,
                                    lastSelected: lastSelectedGroupTabs[group]
                                )
                                let title: String = switch group {
                                case let .resource(kind):
                                    groupTitleMember(group, members: displayedTabs).map { tabTitle($0, windows: windows, resources: resources) }
                                        ?? kind.displayName
                                case .manual:
                                    tabTitle(displayed, windows: windows, resources: resources)
                                }
                                let panes = displayedTabs.compactMap { windows[$0] }.flatMap(\.panes)
                                let attention = AgentAttention(panes: panes)
                                let canDragGroup: Bool = {
                                    if tabs.allSatisfy(linkedTabs.isPrivateFile) {
                                        return true
                                    }
                                    guard isConnected, layout.supportsGroupReordering == true else { return false }
                                    if group.isAutomatic {
                                        return layout.supportsResourceKindGroups == true
                                    }
                                    return true
                                }()
                                IOSTabGroupHeader(
                                    isExpanded: expansion(group),
                                    progress: panes.effectiveProgress,
                                    canUngroup: isConnected,
                                    onSelect: { selectRoomTab(displayed, windows: windows, resources: resources) },
                                    onUngroup: group.isAutomatic ? nil : { edit(.ungroup(first)) }
                                ) {
                                    switch group {
                                    case let .resource(kind):
                                        resourceGroupLabel(title, kind: kind, count: displayedTabs.count, attention: attention)
                                    case let .manual(uuid):
                                        groupLabel(title, count: displayedTabs.count, colorKey: uuid.uuidString, attention: attention)
                                    }
                                }
                                .onDrag {
                                    guard let sessionID = sharedSessionID, canDragGroup else { return NSItemProvider() }
                                    return IOSRoomTabDrag.provider(hostID: hostID, sessionID: sessionID, tab: first, group: tabs)
                                }
                                .accessibilityHint("Tap to open the current tab, or drag to reorder this group.")
                                .tabSeparator()
                                .tabInsertionLine(dropInsertion?.line, at: entry.id)
                                .modifier(dropTarget(at: entry.id, layout: layout, destination: .group(tabs, mergeTargets: mergeTargets)))

                                if expandedGroup == group {
                                    ForEach(displayedTabs, id: \.self) { tab in
                                        editTarget(tab, layout: layout, members: tabs) { sharedRow(tab, windows: windows, resources: resources) }
                                    }
                                    .padding(.leading, 14)
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                    }
                }
                if
                    (isConnected && tabs.filter(linkedTabs.isShareable).count > 1)
                    || (entries.count > 1 && entries.contains { entry in
                        if case let .tab(tab) = entry {
                            return linkedTabs.isPrivateFile(tab)
                        }
                        return false
                    }) {
                    Color.clear.frame(height: 14).contentShape(.rect)
                        .modifier(dropTarget(layout: layout, destination: .end))
                        .accessibilityHidden(true)
                }
            }
        }

        @ViewBuilder
        private func editTarget<Content: View>(
            _ tab: RoomTabID, layout: RoomTabLayout, members: [RoomTabID]? = nil, @ViewBuilder content: () -> Content
        ) -> some View {
            let row = content().frame(minHeight: 44).padding(.leading, 14).padding(.trailing, members == nil ? 14 : 0).contentShape(.rect)
                .tabSeparator()
                .tabInsertionLine(dropInsertion?.line, at: .tab(tab))
            Group {
                if let sessionID = sharedSessionID, linkedTabs.isPrivateFile(tab) || (isConnected && linkedTabs.isShareable(tab)) {
                    row.onDrag { IOSRoomTabDrag.provider(hostID: hostID, sessionID: sessionID, tab: tab) }
                } else {
                    row
                }
            }
            .modifier(dropTarget(at: .tab(tab), layout: layout, destination: .row(tab, members: members)))
        }

        @ViewBuilder
        private func sharedRow(_ tab: RoomTabID, windows: [RoomTabID: TmuxWindow], resources: [RoomTabID: PaneLinkedTabID]) -> some View {
            if let window = windows[tab] {
                windowRow(window)
            } else if let resource = resources[tab] {
                linkedRow(resource)
            }
        }

        private func tabTitle(_ tab: RoomTabID, windows: [RoomTabID: TmuxWindow], resources: [RoomTabID: PaneLinkedTabID]) -> String {
            if let window = windows[tab] {
                return window.windowName.isEmpty ? "Window \(window.windowIndex)" : window.windowName
            }
            return resources[tab].map(resourceTitle) ?? "Tabs"
        }

        private func resourceTitle(_ resource: PaneLinkedTabID) -> String {
            switch resource {
            case let .file(id): return files.first { $0.id == id }?.title ?? "Files"
            case let .browser(id):
                let title = browsers.first { $0.id == id }?.title ?? ""
                return title.isEmpty ? "Browser" : title
            case let .simulator(id): return simulators.first { $0.id == id }?.title ?? "Simulator"
            }
        }

        private func groupTitleMember(_ group: RoomTabGroup, members: [RoomTabID]) -> RoomTabID? {
            RoomTabEntry.titleMember(in: members, selected: selectedRoomTab, lastSelected: lastSelectedGroupTabs[group])
        }

        private func selectRoomTab(
            _ tab: RoomTabID,
            windows: [RoomTabID: TmuxWindow],
            resources: [RoomTabID: PaneLinkedTabID]
        ) {
            if let window = windows[tab] {
                choose(.window(stableID: window.stableId, operation: .select))
            } else if let resource = resources[tab] {
                selectResource(resource)
            }
        }

        private func selectResource(_ resource: PaneLinkedTabID) {
            switch resource {
            case let .file(id): choose(.selectFiles(id))
            case let .browser(id): choose(.selectBrowser(id))
            case let .simulator(id): choose(.selectSimulator(id))
            }
        }

        private func resourceGroupLabel(
            _ title: String,
            kind: ResourceTabKind,
            count: Int,
            attention: AgentAttention? = nil
        ) -> some View {
            HStack(spacing: 8) {
                PaneTabGroupStyle.symbol(for: kind).image
                    .font(.subheadline)
                Text(title).lineLimit(1)
                Spacer()
                if let attention {
                    attention.symbol.image
                        .foregroundStyle(.orange)
                        .accessibilityLabel(attention.accessibilityLabel)
                }
                Text(count.formatted()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(width: IOSTabRowMetrics.indicatorWidth)
            }
            .foregroundStyle(PaneTabGroupStyle.color(for: kind))
            .accessibilityElement(children: .combine)
        }

        private func groupLabel(_ title: String, count: Int, colorKey: String?, attention: AgentAttention? = nil) -> some View {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                if let attention {
                    attention.symbol.image
                        .foregroundStyle(.orange)
                        .accessibilityLabel(attention.accessibilityLabel)
                }
                Text(count.formatted()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(width: IOSTabRowMetrics.indicatorWidth)
            }
            .foregroundStyle(PaneTabGroupStyle.color(for: colorKey))
            .accessibilityElement(children: .combine)
        }

        private func expansion(_ group: RoomTabGroup) -> Binding<Bool> {
            Binding(
                get: { expandedGroup == group },
                set: { expanded in
                    CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                        expandedGroup = expanded ? group : nil
                    }
                }
            )
        }

        private func dropTarget(
            at row: IOSPaneLinkedTabs.RowID? = nil, layout: RoomTabLayout, destination: IOSRoomTabDrop.Destination
        ) -> IOSTabDropTarget {
            let drop = IOSRoomTabDrop(
                hostID: hostID, sessionID: sharedSessionID, tabs: linkedTabs, layout: layout,
                topLevelOrder: topLevelTabOrder, isConnected: isConnected, destination: destination
            )
            return IOSTabDropTarget(drop: drop) { hover in
                if let hover {
                    let next = insertionLine(for: hover.source, action: hover.action).map { TabDropInsertion(target: row, line: $0) }
                    if dropInsertion != next {
                        dropInsertion = next
                    }
                } else if let dropInsertion, dropInsertion.target == row {
                    self.dropInsertion = nil
                }
            } apply: { action in
                switch action {
                case let .moveTopLevel(order): onReorderTopLevel(order)
                case let .moveLinked(order): onReorderLinkedTabs(order)
                case let .moveGroup(change, order):
                    if let change {
                        edit(change) { onReorderGroups(order, topLevelTabOrder) }
                    } else {
                        onReorderGroups(order, nil)
                    }
                case let .shared(change): edit(change)
                }
            } onFailure: {
                reorderError = $0.localizedDescription
            }
        }

        private func insertionLine(for source: RoomTabID, action: IOSRoomTabDrop.Action) -> IOSPaneLinkedTabs.InsertionLine? {
            guard !action.groupsTabs, let layout = sharedTabLayout else { return nil }
            var model = linkedTabs
            let entries = model.sharedEntries(layout, topLevelOrder: topLevelTabOrder)
            var projectedLayout = layout
            var projectedOrder = topLevelTabOrder
            switch action {
            case let .shared(edit):
                guard let projected = model.projecting(edit, in: layout, topLevelOrder: projectedOrder) else { return nil }
                projectedLayout = projected
            case let .moveTopLevel(order):
                projectedOrder = order
            case let .moveLinked(order):
                model.storedOrder = order
            case let .moveGroup(change, order):
                if let change {
                    guard let projected = model.projecting(change, in: layout, topLevelOrder: projectedOrder) else { return nil }
                    projectedLayout = projected
                }
                projectedOrder = order
                model.ordersGroups = true
            }
            let reordered = model.sharedEntries(projectedLayout, topLevelOrder: projectedOrder)
            let movesGroup = switch action {
            case .shared(.moveGroup),
                 .moveGroup: true
            default: false
            }
            if movesGroup, let slot = reordered.firstIndex(where: { $0.tabs.contains(source) }) {
                if let next = reordered.dropFirst(slot + 1).first {
                    return .before(next.id)
                }
                guard let previous = reordered.prefix(slot).last else { return nil }
                if case let .group(id, members) = previous, id == expandedGroup, let last = members.last {
                    return .after(.tab(last))
                }
                return .after(previous.id)
            }
            return IOSPaneLinkedTabs.insertionLine(for: source, from: entries, to: reordered, expandedGroup: expandedGroup, preserveGroupPositions: layout.ordersGroups == true || model.ordersGroups)
        }

        private func edit(_ change: RoomTabLayout.Edit, onSuccess: @escaping () -> Void = { }) {
            Task {
                do {
                    try await onEditSharedTabs?(change)
                    onSuccess()
                } catch { reorderError = error.localizedDescription }
            }
        }

        @ViewBuilder
        private func linkedRow(_ item: PaneLinkedTabID) -> some View {
            let sourceBadge = linkedTabs.sourcePaneID(item).map { linkedTabs.title(for: $0) }
            switch item {
            case let .file(id):
                if let tab = files.first(where: { $0.id == id }) {
                    fileRow(tab, sourceBadge: sourceBadge)
                }
            case let .simulator(id):
                if let tab = simulators.first(where: { $0.id == id }) {
                    IOSTabSelectionRow(
                        id: "select-simulator-\(id)",
                        isSelected: selectedSimulatorID == id,
                        canClose: isConnected && canCloseSimulator,
                        select: { choose(.selectSimulator(id)) },
                        close: { choose(.closeSimulator(id)) }
                    ) {
                        HStack(spacing: 6) {
                            Label(tab.title, symbol: .iphone).lineLimit(1)
                            if let sourceBadge {
                                sourceBadgeView(sourceBadge)
                            }
                        }
                    }
                }
            case let .browser(id):
                if let tab = browsers.first(where: { $0.id == id }) {
                    IOSTabSelectionRow(
                        id: "select-browser-\(id)",
                        isSelected: selectedBrowserID == id,
                        canClose: isConnected,
                        select: { choose(.selectBrowser(id)) },
                        close: { choose(.closeBrowser(id)) }
                    ) {
                        HStack(spacing: 6) {
                            Label(tab.title.isEmpty ? "Browser" : tab.title, symbol: .globe).lineLimit(1)
                            if let sourceBadge {
                                sourceBadgeView(sourceBadge)
                            }
                        }
                    }
                }
            }
        }

        private func sourceBadgeView(_ label: String) -> some View {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(.quaternary, in: Capsule())
                .lineLimit(1)
        }

        @ViewBuilder
        private func unifiedRoomRow(_ item: UnifiedRoomTabItem) -> some View {
            let row = UnifiedRoomTabRow(
                item: item,
                canClose: item.canClose && isConnected,
                onSelect: {
                    if item.isCurrentActiveAgent, let stableID = item.activeWindowStableID {
                        choose(.window(stableID: stableID, operation: .select))
                    } else {
                        onSelectRoomAgent?(item.agentID)
                        dismiss()
                    }
                },
                onClose: {
                    if let stableID = item.activeWindowStableID {
                        choose(.window(stableID: stableID, operation: .close))
                    }
                }
            )
            if let workspaceRoomStore {
                row.contextMenu {
                    workspaceRoomMoveMenu(
                        hostUUID: item.agentID.hostID,
                        paneUUID: item.agentID.paneID,
                        store: workspaceRoomStore
                    )
                }
            } else {
                row
            }
        }

        @ViewBuilder
        private func windowRow(_ window: TmuxWindow) -> some View {
            let name = window.windowName.isEmpty ? "Window \(window.windowIndex)" : window.windowName
            let options = moveOptions?(window)
            let paneUUID = window.activePane?.workspaceIdentity?.paneID ?? window.panes.first?.workspaceIdentity?.paneID
            let canMoveWorkspaceRoom = resolvedHostUUID != nil
                && paneUUID != nil
                && workspaceRoomStore?.allowsRemoteHost(pairID: hostID) == true
            if canMoveWorkspaceRoom || options != nil {
                windowSelection(window, name: name)
                    .contextMenu {
                        if let hostUUID = resolvedHostUUID, let paneUUID, let workspaceRoomStore, workspaceRoomStore.allowsRemoteHost(pairID: hostID) {
                            workspaceRoomMoveMenu(hostUUID: hostUUID, paneUUID: paneUUID, store: workspaceRoomStore)
                        } else if let options {
                            moveMenu(options)
                        }
                    }
            } else {
                windowSelection(window, name: name)
            }
        }

        private func workspaceRoomMoveMenu(hostUUID: UUID, paneUUID: UUID, store: WorkspaceRoomStore) -> some View {
            let agentID = AgentID(hostID: hostUUID, paneID: paneUUID)
            let current = store.room(containing: agentID)
            let capturedSource = WorkspaceRoomStore.ExpectedMemberSource(roomID: current?.id, revision: current?.revision)
            let enabled = store.canMutate
            return Menu {
                ForEach(IOSWorkspaceRoomRouteResolver.orderedRooms(store.rooms)) { room in
                    if room.id == current?.id {
                        Button { } label: { Label(room.name, symbol: .checkmark) }
                            .disabled(true)
                    } else {
                        Button(room.name) {
                            Task {
                                do {
                                    try await store.assignMember(
                                        hostID: hostUUID,
                                        paneID: paneUUID,
                                        to: room.id,
                                        expectedSource: capturedSource
                                    )
                                } catch {
                                    workspaceRoomMoveError = error.localizedDescription
                                }
                            }
                        }
                        .disabled(!enabled)
                    }
                }
                if !store.rooms.isEmpty {
                    Divider()
                }
                Button {
                    newWorkspaceRoomName = ""
                    creatingWorkspaceRoomFor = (hostID: hostUUID, paneID: paneUUID, expectedSource: capturedSource)
                } label: {
                    Label("New Room…", symbol: .plus)
                }
                .disabled(!enabled)
                if current != nil {
                    Divider()
                    Button(role: .destructive) {
                        Task {
                            do {
                                try await store.assignMember(
                                    hostID: hostUUID,
                                    paneID: paneUUID,
                                    to: nil,
                                    expectedSource: capturedSource
                                )
                            } catch {
                                workspaceRoomMoveError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("Remove from Room", symbol: .xmark)
                    }
                    .disabled(!enabled)
                }
            } label: {
                Label("Move to Room…", symbol: .arrowRight)
            }
            .disabled(!enabled)
            .accessibilityIdentifier("move-agent-tab-to-room")
        }

        private func moveMenu(_ options: AgentTabMoveOptions) -> some View {
            let sourceDir: String? = options.rooms
                .first(where: { $0.id == options.source.sessionID })?
                .directory
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedSource = sourceDir.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.path }
            let eligibleRooms = options.rooms.filter { room in
                if room.id == options.source.sessionID {
                    return true
                }
                guard let normalizedSource else { return false }
                let trimmed = room.directory.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return false }
                return URL(fileURLWithPath: trimmed).standardizedFileURL.path == normalizedSource
            }
            return Menu {
                Section {
                    ForEach(eligibleRooms) { room in
                        if room.id == options.source.sessionID {
                            Button { } label: { Label(room.name, symbol: .checkmark) }
                                .disabled(true)
                        } else {
                            Button(room.name) { choose(.moveAgentTab(options.request(.room(room.id)))) }
                        }
                    }
                } header: {
                    Text(options.explanation)
                }
                Button {
                    newRoomName = ""
                    creatingRoomFor = options
                } label: {
                    Label("New Folder Session…", symbol: .folderBadgePlus)
                }
            } label: {
                Label("Move to Folder…", symbol: .arrowRight)
            }
            .disabled(!isConnected || isCreatingWindow || pendingWindowOrder != nil)
            .accessibilityIdentifier("move-agent-tab")
        }

        private func windowSelection(_ window: TmuxWindow, name: String) -> some View {
            let progress = window.panes.effectiveProgress
            return IOSTabSelectionRow(
                id: "select-window-\(window.stableId)",
                isSelected: selectedWindowID == window.stableId && selectedFileID == nil && selectedBrowserID == nil && selectedSimulatorID == nil,
                canClose: isConnected, progress: progress,
                select: { choose(.window(stableID: window.stableId, operation: .select)) },
                close: { choose(.window(stableID: window.stableId, operation: .close)) }
            ) {
                Label(name, symbol: window.hasClaude ? .sparkles : .terminal).lineLimit(1)
                if let attention = window.attention {
                    attention.symbol.image.foregroundStyle(.orange).accessibilityLabel(attention.accessibilityLabel)
                }
            }
        }

        private func fileRow(_ tab: FileBrowserTab, sourceBadge: String? = nil) -> some View {
            IOSTabSelectionRow(
                id: "select-files-\(tab.id)",
                isSelected: selectedFileID == tab.id,
                canClose: tab.hostTab == nil || isConnected,
                select: { choose(.selectFiles(tab.id)) },
                close: { choose(.closeFiles(tab.id)) }
            ) {
                HStack(spacing: 6) {
                    Label(tab.title, symbol: .folder).lineLimit(1)
                    if let sourceBadge {
                        sourceBadgeView(sourceBadge)
                    }
                }
            }
        }

        private func choose(_ action: WindowTabAction) {
            onChoose(action)
            dismiss()
        }
    }

    @MainActor
    struct UnifiedRoomTabRow: View {
        let item: UnifiedRoomTabItem
        let canClose: Bool
        let onSelect: () -> Void
        let onClose: () -> Void

        var body: some View {
            IOSTabSelectionRow(
                id: "select-room-agent-\(item.agentID.hostID.uuidString)-\(item.agentID.paneID.uuidString)",
                isSelected: item.isTerminalSelected,
                canClose: canClose,
                showsCloseButton: item.canClose,
                progress: item.progress,
                select: onSelect,
                close: onClose
            ) {
                HStack(spacing: 8) {
                    (item.isAgent ? Symbols.sparkles : Symbols.terminal).image
                        .foregroundStyle(item.isOnline ? Color.primary : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.title)
                                .foregroundStyle(item.isOnline ? Color.primary : Color.secondary)
                                .lineLimit(1)
                            if item.showsHostName {
                                Text(item.hostDisplayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        if let subtitle = item.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if let attention = item.attention {
                        attention.symbol.image
                            .foregroundStyle(.orange)
                            .accessibilityLabel(attention.accessibilityLabel)
                    }
                }
            }
        }
    }

    @MainActor
    struct UnifiedRoomOfflineTabsSheet: View {
        let items: [UnifiedRoomTabItem]
        let onSelectAgent: (AgentID) -> Void
        @Environment(WorkspaceRoomStore.self) private var workspaceRoomStore: WorkspaceRoomStore?
        @Environment(\.dismiss) private var dismiss
        @State private var creatingWorkspaceRoomFor: (
            hostID: UUID,
            paneID: UUID,
            expectedSource: WorkspaceRoomStore.ExpectedMemberSource
        )?
        @State private var newWorkspaceRoomName = ""
        @State private var workspaceRoomMoveError: String?

        var body: some View {
            NavigationStack {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            let row = UnifiedRoomTabRow(
                                item: item,
                                canClose: false,
                                onSelect: {
                                    onSelectAgent(item.agentID)
                                    dismiss()
                                },
                                onClose: { }
                            )
                            .frame(minHeight: 44)
                            .padding(.horizontal, 14)
                            .tabSeparator()
                            if let workspaceRoomStore {
                                row.contextMenu {
                                    moveMenu(
                                        hostUUID: item.agentID.hostID,
                                        paneUUID: item.agentID.paneID,
                                        store: workspaceRoomStore
                                    )
                                }
                            } else {
                                row
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background)
                    .padding(.bottom, 16)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .ctrlxScrollEdgeEffect(for: .top)
                .navigationTitle("Tabs")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .accessibilityIdentifier("offline-room-tabs-panel")
            .alert("Move to New Room", isPresented: .init(
                get: { creatingWorkspaceRoomFor != nil },
                set: {
                    if !$0 {
                        creatingWorkspaceRoomFor = nil
                    }
                }
            )) {
                TextField("Room Name", text: $newWorkspaceRoomName)
                Button("Create & Move") {
                    let trimmed = newWorkspaceRoomName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let target = creatingWorkspaceRoomFor, let store = workspaceRoomStore, !trimmed.isEmpty {
                        creatingWorkspaceRoomFor = nil
                        newWorkspaceRoomName = ""
                        Task {
                            do {
                                _ = try await store.createRoomAndAssignMember(
                                    name: trimmed,
                                    hostID: target.hostID,
                                    paneID: target.paneID,
                                    expectedSource: target.expectedSource
                                )
                            } catch {
                                workspaceRoomMoveError = error.localizedDescription
                            }
                        }
                    }
                }
                .disabled(newWorkspaceRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {
                    creatingWorkspaceRoomFor = nil
                    newWorkspaceRoomName = ""
                }
            }
            .alert("Could Not Move to Room", isPresented: .init(
                get: { workspaceRoomMoveError != nil },
                set: {
                    if !$0 {
                        workspaceRoomMoveError = nil
                    }
                }
            )) {
                Button("OK") { workspaceRoomMoveError = nil }
            } message: {
                Text(workspaceRoomMoveError ?? "")
            }
        }

        private func moveMenu(hostUUID: UUID, paneUUID: UUID, store: WorkspaceRoomStore) -> some View {
            let agentID = AgentID(hostID: hostUUID, paneID: paneUUID)
            let current = store.room(containing: agentID)
            let capturedSource = WorkspaceRoomStore.ExpectedMemberSource(roomID: current?.id, revision: current?.revision)
            let enabled = store.canMutate
            return Menu {
                ForEach(IOSWorkspaceRoomRouteResolver.orderedRooms(store.rooms)) { room in
                    if room.id == current?.id {
                        Button { } label: { Label(room.name, symbol: .checkmark) }
                            .disabled(true)
                    } else {
                        Button(room.name) {
                            Task {
                                do {
                                    try await store.assignMember(
                                        hostID: hostUUID,
                                        paneID: paneUUID,
                                        to: room.id,
                                        expectedSource: capturedSource
                                    )
                                } catch {
                                    workspaceRoomMoveError = error.localizedDescription
                                }
                            }
                        }
                        .disabled(!enabled)
                    }
                }
                if !store.rooms.isEmpty {
                    Divider()
                }
                Button {
                    newWorkspaceRoomName = ""
                    creatingWorkspaceRoomFor = (hostID: hostUUID, paneID: paneUUID, expectedSource: capturedSource)
                } label: {
                    Label("New Room…", symbol: .plus)
                }
                .disabled(!enabled)
                if current != nil {
                    Divider()
                    Button(role: .destructive) {
                        Task {
                            do {
                                try await store.assignMember(
                                    hostID: hostUUID,
                                    paneID: paneUUID,
                                    to: nil,
                                    expectedSource: capturedSource
                                )
                            } catch {
                                workspaceRoomMoveError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("Remove from Room", symbol: .xmark)
                    }
                    .disabled(!enabled)
                }
            } label: {
                Label("Move to Room…", symbol: .arrowRight)
            }
            .disabled(!enabled)
            .accessibilityIdentifier("move-agent-tab-to-room")
        }
    }

    private struct TabDropInsertion: Equatable {
        let target: IOSPaneLinkedTabs.RowID?
        let line: IOSPaneLinkedTabs.InsertionLine
    }

    private extension View {
        func tabInsertionLine(_ line: IOSPaneLinkedTabs.InsertionLine?, at row: IOSPaneLinkedTabs.RowID) -> some View {
            overlay(alignment: line == .before(row) ? .top : .bottom) {
                if line == .before(row) || line == .after(row) {
                    DropInsertionIndicator(axis: .vertical)
                }
            }
        }

        func tabSeparator() -> some View {
            background(alignment: .bottom) {
                Divider().opacity(0.55).padding(.horizontal, 14)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

#endif
