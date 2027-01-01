import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

extension RoomFileTabsState {
    func placeNewHumanFilesTab(_ id: UUID, windows: [String], panes: [PaneState], shared: SharedWorkbenchTabLayout?, includeGit: Bool) {
        let order = TabDragPayload.reconciledOrder(
            windowIds: windows, fileTabIds: openFileTabs.map(\.id), browserTabIds: openBrowserTabs.map(\.id),
            storedOrder: tabOrder, includeFileExplorer: false, includeGit: includeGit
        )
        let previous = presentedTabOrder(order, panes: panes, layout: shared?.snapshot)
        tabOrder = previous
        placeNewHumanFilesTab(id)
        if let shared, let index = tabOrder.firstIndex(of: .file(id)) {
            if let preceding = tabOrder[..<index].last(where: { candidate in
                guard case .file = candidate else { return false }
                return shared.snapshot.ids[candidate] != nil
                    && manualTabGroups[candidate] == nil
                    && sharedManualTabGroups[candidate] == nil
            }) {
                _ = shared.drop(.file(id), at: .after(preceding), order: previous)
            } else {
                _ = shared.drop(.file(id), at: .end(previous.filter { $0 != .file(id) }), order: previous)
            }
        }
    }

    func resourceKind(for tab: TabDragPayload) -> ResourceTabKind? {
        switch tab {
        case .file:
            return .files
        case let .browser(id):
            if
                remoteSimulatorTabs[id] != nil
                || simulatorStates[id] != nil
                || openBrowserTabs.first(where: { $0.id == id })?.isSimulator == true {
                return .simulator
            }
            return .browser
        case .window,
             .git,
             .fileExplorer:
            return nil
        }
    }

    func sourcePaneID(for tab: TabDragPayload) -> String? {
        let source: String?
        switch tab {
        case let .file(id): source = directoryTabs[id]?.sourcePaneID
        case let .browser(id):
            source = remoteSimulatorTabs[id]?.sourcePaneID ?? remoteBrowserTabs[id]?.sourcePaneID
                ?? simulatorStates[id]?.sourcePane?.paneId ?? agentBrowserStates[id]?.paneID
                ?? openBrowserTabs.first(where: { $0.id == id })?.sourcePaneID
        default: source = nil
        }
        return source.flatMap { $0.isEmpty ? nil : $0 }
    }

    func localTabPanes(sessionName: String, windows: [LocalTmuxWindow], paneStates: [String: PaneState]) -> [PaneState] {
        let ids = PaneLinkedTabs.ordered(windows.map(\.stableId), stored: tabOrder.compactMap(\.windowId))
        let visible = ids.flatMap { id in windows.first { $0.stableId == id }?.panes ?? [] }
            .compactMap { paneStates[$0.paneId] }
        let seen = Set(visible.map(\.paneId))
        return visible + paneStates.values.filter { $0.sessionName == sessionName && !seen.contains($0.paneId) }
            .sorted { ($0.windowIndex, $0.paneIndex) < ($1.windowIndex, $1.paneIndex) }
    }

    func localPresentedTabOrder(windows: [LocalTmuxWindow], panes: [PaneState], layout: SharedWorkbenchTabLayout.Snapshot?) -> [TabDragPayload] {
        let order = TabDragPayload.reconciledOrder(
            windowIds: windows.map(\.stableId),
            fileTabIds: openFileTabs.map(\.id),
            browserTabIds: openBrowserTabs.map(\.id),
            storedOrder: tabOrder,
            includeFileExplorer: false
        )
        return presentedTabOrder(order, panes: panes, layout: layout)
    }

    func groupedTabOrder(
        _ order: [TabDragPayload],
        paneOrder: [String] = ResourceTabKind.canonicalGroupKeys,
        sourcePane: ((TabDragPayload) -> String?)? = nil,
        preserveGroupPositions: Bool = false
    ) -> [TabDragPayload] {
        let groupKey = sourcePane ?? { self.groupID(for: $0)?.autoGroupKey }
        return RoomTabEntry.grouped(
            order,
            preserveGroupPositions: preserveGroupPositions || ordersTabGroups || sharedOrdersTabGroups
        ) { tab in
            if sourcePane == nil, let manual = manualTabGroups[tab] ?? sharedManualTabGroups[tab] {
                return .manual(manual)
            }
            return groupKey(tab).flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource)
        }
        .flatMap(\.tabs)
    }

    func presentedTabOrder(_ order: [TabDragPayload], panes: [PaneState], layout: SharedWorkbenchTabLayout.Snapshot?) -> [TabDragPayload] {
        let sharedGroups = layout?.groups ?? [:]
        func autoGroupKey(_ tab: TabDragPayload) -> String? {
            guard manualTabGroups[tab] == nil, sharedGroups[tab] == nil else { return nil }
            return resourceKind(for: tab)?.autoGroupKey
        }
        let merged = layout?.order(order, localGroups: manualTabGroups, sourcePane: autoGroupKey) ?? order
        return RoomTabEntry.grouped(
            merged,
            preserveGroupPositions: layout?.layout.ordersGroups == true || ordersTabGroups || sharedOrdersTabGroups
        ) { tab in
            if let id = manualTabGroups[tab] ?? sharedGroups[tab] {
                return .manual(id)
            }
            return resourceKind(for: tab).map(RoomTabGroup.resource)
        }
        .flatMap(\.tabs)
    }

    static func paneOrder(for order: [TabDragPayload], panes: [PaneState]) -> [String] {
        let panesByWindow = Dictionary(grouping: panes, by: \.stableWindowId)
        let windows = PaneLinkedTabs.ordered(panes.map(\.stableWindowId), stored: order.compactMap(\.windowId))
        return windows.flatMap { panesByWindow[$0, default: []].map(\.paneId) }
    }

    func groupID(for tab: TabDragPayload) -> RoomTabGroup? {
        if let id = manualTabGroups[tab] ?? sharedManualTabGroups[tab] {
            return .manual(id)
        }
        return resourceKind(for: tab).map(RoomTabGroup.resource)
    }

    func tabStripEntries(_ order: [TabDragPayload]) -> [RoomTabEntry<TabDragPayload>] {
        RoomTabEntry.grouped(order, preserveGroupPositions: ordersTabGroups || sharedOrdersTabGroups, groupID: groupID(for:))
    }

    func panesAfterDrop(
        _ order: [TabDragPayload], hover: WorkbenchTabHover, shared: SharedWorkbenchTabLayout.Snapshot?, leavesSharedGroup: Bool
    ) -> [TabDragPayload: String] {
        let leavingLocal = leavesSharedGroup || localGroup(for: hover.tab, after: hover.placement) == nil ? hover.tab : nil
        let sharedSource = hover.sharedTabID ?? shared?.ids[hover.tab]

        func hasGroupPeer<ID: Hashable>(_ member: ID, excluding source: ID?, in memberships: [ID: UUID]) -> Bool {
            guard member != source, let group = memberships[member] else { return false }
            return memberships.contains { $0.value == group && $0.key != member && $0.key != source }
        }

        var panes: [TabDragPayload: String] = [:]
        for tab in order {
            guard
                let groupKey = tab == hover.tab ? hover.sourcePaneID : resourceKind(for: tab)?.autoGroupKey,
                !hasGroupPeer(tab, excluding: leavingLocal, in: manualTabGroups) else { continue }
            let hasSharedPeer: Bool
            if let shared, let id = tab == hover.tab ? sharedSource : shared.ids[tab] {
                hasSharedPeer = hasGroupPeer(id, excluding: leavesSharedGroup ? sharedSource : nil, in: shared.layout.groups)
            } else {
                hasSharedPeer = hasGroupPeer(tab, excluding: leavesSharedGroup ? hover.tab : nil, in: sharedManualTabGroups)
            }
            if !hasSharedPeer {
                panes[tab] = groupKey
            }
        }
        return panes
    }

    func mergeTab(_ source: TabDragPayload, into targets: [TabDragPayload], visible: [TabDragPayload]) -> Bool {
        guard visible.contains(source), !targets.contains(source), let target = targets.first, visible.contains(target) else { return false }
        let group = manualTabGroups[target] ?? UUID()
        for tab in targets + [source] {
            manualTabGroups[tab] = group
        }
        return true
    }

    func reconcileLocalTabGroups(visible order: [TabDragPayload]) {
        guard !manualTabGroups.isEmpty else { return }
        let visible = Set(order)
        let current = manualTabGroups.filter { visible.contains($0.key) }
        let counts = Dictionary(grouping: current.values, by: { $0 })
        let groups = current.filter { (counts[$0.value]?.count ?? 0) > 1 }
        if groups != manualTabGroups {
            manualTabGroups = groups
        }
    }

    func recordTabDrop(_ source: TabDragPayload, at placement: WorkbenchTabDropPlacement) {
        guard tabOrder.contains(source) else { return }
        tabOrder = placement.placing(source, in: tabOrder)
        updateLocalGroup(for: source, at: placement)
    }

    func updateLocalGroup(for source: TabDragPayload, at placement: WorkbenchTabDropPlacement) {
        if manualTabGroups[source] != nil, localGroup(for: source, after: placement) == nil {
            manualTabGroups.removeValue(forKey: source)
            reconcileLocalTabGroups(visible: tabOrder)
        }
    }

    func localGroup(for source: TabDragPayload, after placement: WorkbenchTabDropPlacement) -> UUID? {
        guard let group = manualTabGroups[source] else { return nil }
        return switch placement {
        case let .before(target, _),
             let .after(target, _): manualTabGroups[target] == group ? group : nil
        case .end: nil
        case .group: group
        }
    }

    func tabOrderKeepingHiddenLinks(_ order: [TabDragPayload]) -> [TabDragPayload] {
        // A partial catalog must not erase saved slots before those tabs arrive.
        var merged = order
        let visible = Set(order)
        for (index, tab) in tabOrder.enumerated() where tab.isLinkedContent && !visible.contains(tab) {
            merged.insert(tab, at: min(index, merged.count))
        }
        return merged
    }

    func recordVisibleTabOrder(_ order: [TabDragPayload]) {
        let merged = tabOrderKeepingHiddenLinks(order)
        if tabOrder != merged {
            tabOrder = merged
        }
    }

    @discardableResult
    func beginTabOrderEdit() -> UInt64 {
        tabOrderEditRevision += 1
        return tabOrderEditRevision
    }

    func moveGroup(
        _ members: [TabDragPayload], at placement: WorkbenchTabDropPlacement, visible order: [TabDragPayload],
        sessionOrder: [TabDragPayload], shared: SharedWorkbenchTabLayout?, onGroupMoved: @escaping ([TabDragPayload]) -> Void = { _ in }
    ) -> Bool {
        let entries = tabStripEntries(order)
        let tabs = self
        guard let reordered = placement.movingGroup(members, in: entries) else { return false }
        let moved = reordered.flatMap(\.tabs)
        let visible = Set(order)
        var replacement = moved.makeIterator()
        let proposed = sessionOrder.map { visible.contains($0) ? replacement.next() ?? $0 : $0 }
        let revision = tabs.beginTabOrderEdit()
        let sourcePane = entries.first { Set($0.tabs) == Set(members) }?.autoGroupKey
        let boundary = placement.groupTarget(in: entries)
        let following = boundary.map { target in Array(moved.drop { $0 != target }) } ?? []
        if
            shared?.moveGroup(members, order: proposed, initialOrder: sessionOrder, localGroups: tabs.manualTabGroups, sourcePaneID: sourcePane, before: following, onSuccess: {
                tabs.recordGroupOrder(proposed, ifUnchangedSince: revision)
                onGroupMoved(members)
            }) == true {
            return true
        }
        tabs.ordersTabGroups = true
        tabs.recordVisibleTabOrder(proposed)
        onGroupMoved(members)
        return true
    }

    func recordGroupOrder(_ order: [TabDragPayload], ifUnchangedSince revision: UInt64) {
        ordersTabGroups = true
        guard tabOrderEditRevision == revision else { return }
        let retained = Set(tabOrder).intersection(order)
        var replacements = order.filter(retained.contains).makeIterator()
        recordVisibleTabOrder(tabOrder.map { retained.contains($0) ? replacements.next() ?? $0 : $0 })
    }

    func restoreLinkedTabOrder(_ saved: [PaneLinkedTabID]?) {
        guard let saved else { return }
        let children = saved.map { id -> TabDragPayload in
            switch id {
            case let .file(id): .file(id)
            case let .browser(id),
                 let .simulator(id): .browser(id)
            }
        }
        let full = PaneLinkedTabs.ordered(tabOrder + children, stored: tabOrder)
        var ordered = PaneLinkedTabs.ordered(full.filter(\.isLinkedContent), stored: children).makeIterator()
        tabOrder = full.map { $0.isLinkedContent ? (ordered.next() ?? $0) : $0 }
    }

    func canReorder(_ source: TabDragPayload, before target: TabDragPayload) -> Bool {
        groupID(for: source)?.autoGroupKey == groupID(for: target)?.autoGroupKey
    }
}

extension RoomTabEntry {
    static func navigationDestination(
        from current: Tab,
        in entries: [Self],
        direction: Int,
        sourcePane: (Tab) -> String? = { _ in nil }
    ) -> PaneLinkedTabs.Destination<Tab>? {
        guard direction == -1 || direction == 1 else { return nil }
        if
            case let .group(.resource, members)? = entries.first(where: { $0.tabs.contains(current) }),
            let index = members.firstIndex(of: current) {
            let next = index + direction
            if members.indices.contains(next) {
                return .tab(members[next])
            }
            if let paneID = sourcePane(current) {
                return .sourcePane(paneID)
            }
            let flat = entries.flatMap(\.tabs)
            guard flat.count > 1, let flatIndex = flat.firstIndex(of: current) else { return nil }
            return .tab(flat[(flatIndex + direction + flat.count) % flat.count])
        }
        let topLevel = entries.flatMap { entry in
            if case .group(.resource, _) = entry {
                return [Tab]()
            }
            return entry.tabs
        }
        guard topLevel.count > 1, let index = topLevel.firstIndex(of: current) else { return nil }
        return .tab(topLevel[(index + direction + topLevel.count) % topLevel.count])
    }
}

extension TabDragPayload {
    var linkedID: PaneLinkedTabID? {
        switch self {
        case let .file(id): .file(id)
        case let .browser(id): .browser(id)
        default: nil
        }
    }

    var isLinkedContent: Bool {
        switch self {
        case .file,
             .browser: true
        default: false
        }
    }
}

struct PaneLinkedTabStrip<Content: View, Accessory: View>: View {
    let order: [TabDragPayload]
    let sessionOrder: [TabDragPayload]
    let tabs: RoomFileTabsState?
    let panes: [PaneState]
    let paneOrder: [String]
    let selection: TabDragPayload?
    let rightSide: Bool
    let title: (TabDragPayload) -> String
    let onSelect: (TabDragPayload) -> Void
    let onDrop: ([TabDragPayload], WorkbenchTabDropPlacement) -> Bool
    let onEndDrop: ([TabDragPayload], WorkbenchTabDropPlacement) -> Bool
    let onUngroup: (TabDragPayload) -> Void
    let onGroupMoved: ([TabDragPayload]) -> Void
    let trailingDropID: String
    @ViewBuilder let content: (TabDragPayload) -> Content
    @ViewBuilder let accessory: () -> Accessory

    @Environment(\.workbenchTabContext) private var workbenchContext
    @State private var expandedGroup: RoomTabGroup?
    @State private var hoveredInsertion: WorkbenchTabHover?

    private var entries: [RoomTabEntry<TabDragPayload>] {
        tabs?.tabStripEntries(order) ?? order.map(RoomTabEntry<TabDragPayload>.tab)
    }

    private var insertion: TabStripInsertion? {
        hoveredInsertion.flatMap { hover in
            TabStripInsertion.resolve(
                hover, order: order, tabs: tabs, paneOrder: paneOrder,
                shared: workbenchContext?.sharedTabLayout, sessionOrder: sessionOrder
            )
        }
    }

    var body: some View {
        let marker = insertion
        let entries = entries
        ForEach(entries) { entry in
            Group {
                switch entry {
                case let .tab(tab): tabTarget(tab)
                case let .group(id, members):
                    if let first = members.first {
                        groupButton(id, first: first, members: members)
                    }
                }
            }
            .overlay(alignment: marker?.side == .after ? .trailing : .leading) {
                if marker?.row == entry.id {
                    DropInsertionIndicator(axis: .horizontal)
                }
            }
        }
        .onChange(of: selection) { expandedGroup = nil }
        accessory()
        trailingDropZone
            .onChange(of: RoomTabEntry.groupSelection(selection, in: entries), initial: true) { _, selected in
                if let selected {
                    tabs?.lastSelectedGroupTabs[rightSide, default: [:]][selected.group] = selected.tab
                }
            }
    }

    private var trailingDropZone: some View {
        let placement = WorkbenchTabDropPlacement.end(entries.flatMap(\.tabs))
        return Color.clear
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                if entries.isEmpty, case .end = hoveredInsertion?.placement {
                    DropInsertionIndicator(axis: .horizontal)
                        .padding(.leading, 4)
                }
            }
            .workbenchDropDestination(rightSide: rightSide, placement: { _ in placement }, action: onEndDrop, groupAction: moveGroup) { hover in
                if let hover {
                    hoveredInsertion = hover
                } else if case .end = hoveredInsertion?.placement {
                    hoveredInsertion = nil
                }
            }
            .accessibilityElement()
            .accessibilityIdentifier(trailingDropID)
            .accessibilityLabel("Tab strip trailing drop zone")
    }

    private func tabTarget(_ tab: TabDragPayload, members: [TabDragPayload]? = nil) -> some View {
        content(tab).modifier(TabGroupDropTarget(
            rightSide: rightSide,
            axis: members == nil ? .horizontal : .vertical,
            placement: { position, length in
                let draggingGroup = WorkbenchTabDrag.active?.context?.group != nil
                let side = members == nil && !draggingGroup ? InsertionSide.tabEdge(position: position, length: length) : InsertionSide(position: position, length: length)
                switch side {
                case .before: return .before(tab, within: members)
                case .after: return .after(tab, within: members)
                case nil: return .group([tab])
                }
            },
            onDrop: onDrop,
            onGroupDrop: moveGroup,
            onInsertionHover: members == nil ? { updateInsertion($0, at: tab) } : nil
        ))
    }

    private func moveGroup(_ members: [TabDragPayload], at placement: WorkbenchTabDropPlacement) -> Bool {
        tabs?.moveGroup(members, at: placement, visible: order, sessionOrder: sessionOrder, shared: workbenchContext?.sharedTabLayout, onGroupMoved: onGroupMoved) ?? false
    }

    private func updateInsertion(_ hover: WorkbenchTabHover?, at tab: TabDragPayload) {
        if let hover {
            if hoveredInsertion != hover {
                hoveredInsertion = hover
            }
        } else {
            switch hoveredInsertion?.placement {
            case .before(tab, _),
                 .after(tab, _): hoveredInsertion = nil
            default: break
            }
        }
    }

    private func groupButton(_ id: RoomTabGroup, first: TabDragPayload, members: [TabDragPayload]) -> some View {
        let fallbackName: String
        let color: Color
        let resourceSymbol: Symbols?
        switch id {
        case let .resource(kind):
            fallbackName = kind.displayName
            color = PaneTabGroupStyle.color(for: kind)
            resourceSymbol = PaneTabGroupStyle.symbol(for: kind)
        case let .manual(uuid):
            fallbackName = title(first)
            color = PaneTabGroupStyle.color(for: uuid.uuidString)
            resourceSymbol = nil
        }
        let lastSelected = tabs?.lastSelectedGroupTabs[rightSide]?[id]
        let member = RoomTabEntry.titleMember(in: members, selected: selection, lastSelected: lastSelected)
        let mergeTargets = RoomTabEntry.mergeTargets(for: .group(id, members), selected: selection, lastSelected: lastSelected)
        let name = member.map(title) ?? fallbackName
        let isSelected = selection.map(members.contains) ?? false
        let countLabel = members.count == 1 ? "1 tab" : "\(members.count.formatted()) tabs"
        let windowIDs = Set(members.compactMap(\.windowId))
        let memberPanes = panes.filter { windowIDs.contains($0.stableWindowId) }
        let attention = AgentAttention(panes: memberPanes)
        let progress = expandedGroup == id ? nil : memberPanes.effectiveProgress
        return HStack(spacing: 0) {
            Button { onSelect(member ?? first) } label: {
                HStack(spacing: 5) {
                    if let resourceSymbol {
                        resourceSymbol.image
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.primary : color)
                            .frame(width: 12)
                            .accessibilityHidden(true)
                    } else {
                        Symbols.checkmarkCircleFill.image
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .frame(width: 12)
                            .opacity(isSelected ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    Text(name).lineLimit(1).frame(maxWidth: 125)
                    if let attention {
                        attention.symbol.image
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    Text(members.count.formatted()).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.leading, 8).padding(.vertical, 4)
                .contentShape(.rect)
            }
            .help("\(name) · \(countLabel)\nClick to open the last selected tab.")
            .accessibilityLabel("\(name), \(countLabel)")
            .accessibilityIdentifier("tab-group-header")
            .accessibilityHint("Open the last selected tab in this group.")
            .accessibilityAction(named: Text("Show Tabs")) { expandedGroup = expandedGroup == id ? nil : id }
            .accessibilityValue(windowTabAccessibilityValue(isSelected: isSelected, attention: attention, progress: progress))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            Button { expandedGroup = expandedGroup == id ? nil : id } label: {
                Symbols.chevronDown.image.font(.caption2)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .contentShape(.rect)
            }
            .help("Show Tabs")
            .accessibilityLabel("Show Tabs in \(name)")
            .accessibilityIdentifier("tab-group-disclosure")
            .accessibilityValue(expandedGroup == id ? "Expanded" : "Collapsed")
        }
        .buttonStyle(.plain)
        .font(.callout.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(color)
        .background(color.opacity(isSelected ? 0.18 : 0.07), in: .rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(color.opacity(isSelected ? 1 : 0.55), lineWidth: isSelected ? 2 : 1)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if let progress {
                TerminalProgressBar(state: progress)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 3).padding(.vertical, 3)
        .contextMenu {
            if !id.isAutomatic {
                Button("Ungroup Tabs") { onUngroup(first) }
            }
        }
        .workbenchGroupDraggable(first, members: members, label: name)
        .modifier(TabGroupDropTarget(rightSide: rightSide, axis: .horizontal, placement: { position, length in
            guard WorkbenchTabDrag.active?.context?.group != nil else {
                if let activeTab = WorkbenchTabDrag.active?.tab, members.contains(activeTab) {
                    return .group(members)
                }
                return .group(mergeTargets)
            }
            return InsertionSide(position: position, length: length) == .before ? .before(first) : .after(members.last ?? first)
        }, onDrop: onDrop, onGroupDrop: moveGroup, onInsertionHover: { hover in
            if let hover {
                hoveredInsertion = hover
            } else if hoveredInsertion?.placement.targets.contains(where: members.contains) == true {
                hoveredInsertion = nil
            }
        }))
        .popover(isPresented: Binding(get: { expandedGroup == id }, set: {
            if !$0, expandedGroup == id {
                expandedGroup = nil
            }
        }), arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(members, id: \.self) { tab in
                        HStack(spacing: 4) {
                            tabTarget(tab, members: members)
                            if let sourceLabel = sourceBadgeLabel(for: tab) {
                                Text(sourceLabel)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: .capsule)
                                    .lineLimit(1)
                            }
                        }
                    }
                }.padding(6)
            }
            .frame(minWidth: 190)
            .frame(height: min(360, CGFloat(members.count) * 39 + 12))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func sourceBadgeLabel(for tab: TabDragPayload) -> String? {
        guard let paneID = tabs?.sourcePaneID(for: tab) else { return nil }
        guard let pane = panes.first(where: { $0.paneId == paneID }) else { return "Source closed" }
        return groupTitle(pane: pane)
    }

    private func groupTitle(pane: PaneState?) -> String {
        guard let pane else { return "Source closed" }
        let name = pane.windowName.isEmpty ? "Window \(pane.windowIndex)" : pane.windowName
        return panes.filter { $0.stableWindowId == pane.stableWindowId }.count > 1
            ? "\(name) · \(pane.paneIndex + 1)" : name
    }
}

struct TabStripInsertion: Equatable {
    let row: RoomTabEntry<TabDragPayload>.ID
    let side: InsertionSide

    @MainActor
    static func resolve(
        _ hover: WorkbenchTabHover, order: [TabDragPayload], tabs: RoomFileTabsState?, paneOrder: [String],
        shared: SharedWorkbenchTabLayout? = nil, sessionOrder: [TabDragPayload]? = nil
    ) -> Self? {
        if case .group = hover.placement {
            return nil
        }
        let entries = tabs?.tabStripEntries(order) ?? order.map(RoomTabEntry<TabDragPayload>.tab)
        if let group = hover.group {
            guard
                let reordered = hover.placement.movingGroup(group, in: entries),
                let index = reordered.firstIndex(where: { Set($0.tabs) == Set(group) }) else { return nil }
            if let next = reordered.dropFirst(index + 1).first {
                return .init(row: next.id, side: .before)
            }
            return reordered.prefix(index).last.map { .init(row: $0.id, side: .after) }
        }
        let proposed = hover.placement.placing(hover.tab, in: order)
        let leavesSharedGroup = shared?.leavesGroupOnDrop(
            hover.tab, at: hover.placement, order: sessionOrder ?? order, incomingID: hover.sharedTabID
        ) == true
        let panes = tabs?.panesAfterDrop(proposed, hover: hover, shared: shared?.snapshot, leavesSharedGroup: leavesSharedGroup) ?? [:]
        if let autoKey = panes[hover.tab], let kind = ResourceTabKind(autoGroupKey: autoKey) {
            if tabs?.ordersTabGroups == true || tabs?.sharedOrdersTabGroups == true || shared?.snapshot.layout.ordersGroups == true {
                let projected = RoomTabEntry.grouped(proposed, preserveGroupPositions: true) { tab in
                    panes[tab].flatMap(ResourceTabKind.init(autoGroupKey:)).map(RoomTabGroup.resource) ?? tabs?.groupID(for: tab)
                }
                if RoomTabEntry.positionChanged(of: .group(.resource(kind)), from: entries, to: projected) {
                    return RoomTabEntry.insertionAnchor(for: hover.tab, from: entries, to: projected).map { .init(row: $0.row, side: $0.side) }
                }
            }
            return resourceInsertion(kind, entries: entries, proposed: proposed, panes: panes)
        }

        switch hover.placement {
        case let .before(tab, _) where panes[tab] == nil: return .init(row: .tab(tab), side: .before)
        case let .after(tab, _) where panes[tab] == nil: return .init(row: .tab(tab), side: .after)
        case let .end(targets):
            guard targets.contains(where: { $0 != hover.tab }) || !order.contains(hover.tab) else { return nil }
        default: break
        }

        let topLevel = proposed.filter { panes[$0] == nil }
        if let index = topLevel.firstIndex(of: hover.tab) {
            if index > 0, let previous = entries.first(where: { $0.tabs.contains(topLevel[index - 1]) }) {
                return .init(row: previous.id, side: .after)
            }
            if index + 1 < topLevel.count, let next = entries.first(where: { $0.tabs.contains(topLevel[index + 1]) }) {
                return .init(row: next.id, side: .before)
            }
        }
        return entries.first.map { .init(row: $0.id, side: .before) }
    }

    private static func resourceInsertion(
        _ kind: ResourceTabKind,
        entries: [RoomTabEntry<TabDragPayload>],
        proposed: [TabDragPayload],
        panes: [TabDragPayload: String]
    ) -> Self? {
        let restored = RoomTabGroup.resource(kind)
        if entries.contains(where: { $0.id == .group(restored) }) {
            return .init(row: .group(restored), side: .after)
        }
        let lastTopLevel = entries.lastIndex { $0.tabs.contains { panes[$0] == nil } }
        let autoRows = lastTopLevel.map { entries.suffix(from: $0 + 1) } ?? entries[...]
        func visibleEntry(for targetKind: ResourceTabKind) -> RoomTabEntry<TabDragPayload>? {
            autoRows.first { entry in entry.tabs.contains { panes[$0] == targetKind.autoGroupKey } }
        }
        let automatic = ResourceTabKind.canonicalGroupOrder
        if let index = automatic.firstIndex(of: kind) {
            let existingKinds = Set(autoRows.compactMap(\.resourceKind))
            if let previous = automatic[..<index].last(where: existingKinds.contains) {
                return .init(row: .group(.resource(previous)), side: .after)
            }
            if let next = automatic.dropFirst(index + 1).first(where: existingKinds.contains) {
                return .init(row: .group(.resource(next)), side: .before)
            }
            if index > 0, let previous = visibleEntry(for: automatic[index - 1]) {
                return .init(row: previous.id, side: .after)
            }
            if index + 1 < automatic.count, let next = visibleEntry(for: automatic[index + 1]) {
                return .init(row: next.id, side: .before)
            }
        }
        if let lastTopLevel {
            return .init(row: entries[lastTopLevel].id, side: .after)
        }
        return entries.first.map { .init(row: $0.id, side: .before) }
    }
}

private struct TabGroupDropTarget: ViewModifier {
    let rightSide: Bool
    let axis: Axis
    let placement: (CGFloat, CGFloat) -> WorkbenchTabDropPlacement
    let onDrop: ([TabDragPayload], WorkbenchTabDropPlacement) -> Bool
    var onGroupDrop: (([TabDragPayload], WorkbenchTabDropPlacement) -> Bool)? = nil
    var onInsertionHover: ((WorkbenchTabHover?) -> Void)? = nil
    @State private var length: CGFloat = 0
    @State private var hoveredPlacement: WorkbenchTabDropPlacement?

    func body(content: Content) -> some View {
        content
            .overlay {
                if case .group = hoveredPlacement {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
                }
            }
            .overlay(alignment: insertionAlignment) {
                if onInsertionHover == nil {
                    switch hoveredPlacement {
                    case .before,
                         .after: DropInsertionIndicator(axis: axis)
                    default: EmptyView()
                    }
                }
            }
            .onGeometryChange(for: CGSize.self, of: \.size) { size in
                length = axis == .horizontal ? size.width : size.height
            }
            .workbenchDropDestination(rightSide: rightSide, placement: { point in
                placement(axis == .horizontal ? point.x : point.y, length)
            }, action: onDrop, groupAction: onGroupDrop) { hover in
                let placement = hover?.placement
                if hoveredPlacement != placement {
                    hoveredPlacement = placement
                }
                if case .group = placement {
                    onInsertionHover?(nil)
                } else {
                    onInsertionHover?(hover)
                }
            }
    }

    private var insertionAlignment: Alignment {
        if case .after = hoveredPlacement {
            return axis == .horizontal ? .trailing : .bottom
        }
        return axis == .horizontal ? .leading : .top
    }
}
