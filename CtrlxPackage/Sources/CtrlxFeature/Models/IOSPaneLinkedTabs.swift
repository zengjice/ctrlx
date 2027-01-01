import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Foundation
import SwiftUI

@MainActor
struct IOSPaneLinkedTabs {
    typealias RowID = RoomTabEntry<RoomTabID>.ID

    struct ResourceGroup: Identifiable, Equatable {
        let kind: ResourceTabKind
        let items: [PaneLinkedTabID]

        var id: ResourceTabKind {
            kind
        }
    }

    enum InsertionLine: Equatable {
        case before(RowID)
        case after(RowID)
    }

    let files: [FileBrowserTab]
    let browsers: [RemoteBrowserTab]
    let simulators: [RemoteSimulatorTab]
    let windows: [TmuxWindow]
    var storedOrder: [PaneLinkedTabID]
    var ordersGroups = false

    var items: [PaneLinkedTabID] {
        PaneLinkedTabs.ordered(files.map { .file($0.id) } + browsers.map { .browser($0.id) } + simulators.map { .simulator($0.id) }, stored: storedOrder)
    }

    /// Automatic resource-kind groups in canonical order (`Files → Browser → Simulator`).
    /// Even a single resource folds into its kind group.
    var resourceGroups: [ResourceGroup] {
        let byKind = Dictionary(grouping: items, by: \.resourceKind)
        return ResourceTabKind.canonicalGroupOrder.compactMap { kind in
            guard let members = byKind[kind], !members.isEmpty else { return nil }
            return ResourceGroup(kind: kind, items: members)
        }
    }

    /// Legacy pane-based grouping retained solely for `sourcePaneID` navigation queries.
    var groups: [PaneLinkedTabs.Group<PaneLinkedTabID>] {
        PaneLinkedTabs.groups(items: items, paneOrder: windows.flatMap(\.panes).map(\.paneId), sourcePane: sourcePaneID)
    }

    func resourceKind(for tab: RoomTabID) -> ResourceTabKind? {
        items.first(where: { $0.roomTabID == tab })?.resourceKind
    }

    func groupSelection(_ selection: RoomTabID?, layout: RoomTabLayout?, topLevelOrder: [IOSTopLevelTabID]) -> RoomTabGroupSelection<RoomTabID>? {
        guard let selection else { return nil }
        if case .window = selection, layout?.groups[selection] == nil {
            return nil
        }
        if let layout {
            return RoomTabEntry.groupSelection(selection, in: sharedEntries(layout, topLevelOrder: topLevelOrder))
        }
        guard let resource = items.first(where: { $0.roomTabID == selection }) else { return nil }
        return .init(group: .resource(resource.resourceKind), tab: selection)
    }

    func adjacentLinkedTab(
        _ tab: PaneLinkedTabID,
        direction: Int,
        layout: RoomTabLayout?,
        topLevelOrder: [IOSTopLevelTabID] = []
    ) -> PaneLinkedTabs.Destination<PaneLinkedTabID>? {
        guard abs(direction) == 1 else { return nil }
        if let layout {
            let id = tab.roomTabID
            let entries = sharedEntries(layout, topLevelOrder: topLevelOrder)
            guard
                case let .group(.resource, members)? = entries.first(where: { $0.tabs.contains(id) }),
                let index = members.firstIndex(of: id) else { return nil }
            let next = index + direction
            if members.indices.contains(next) {
                return items.first { $0.roomTabID == members[next] }.map(PaneLinkedTabs.Destination.tab)
            }
            if
                let paneID = sourcePaneID(tab),
                windows.contains(where: { $0.panes.contains { $0.paneId == paneID } }) {
                return .sourcePane(paneID)
            }
            let flat = entries.flatMap(\.tabs)
            guard let flatIndex = flat.firstIndex(of: id), flat.indices.contains(flatIndex + direction) else {
                return nil
            }
            return destination(for: flat[flatIndex + direction])
        }
        guard
            let group = resourceGroups.first(where: { $0.items.contains(tab) }),
            let index = group.items.firstIndex(of: tab) else { return nil }
        let next = index + direction
        if group.items.indices.contains(next) {
            return .tab(group.items[next])
        }
        if
            let paneID = sourcePaneID(tab),
            windows.contains(where: { $0.panes.contains { $0.paneId == paneID } }) {
            return .sourcePane(paneID)
        }
        let orderedWindows = topLevel(stored: topLevelOrder).compactMap { item -> TmuxWindow? in
            windows.first(where: { IOSTopLevelTabID(window: $0) == item })
        }
        let sequence: [PaneLinkedTabs.Destination<PaneLinkedTabID>] = orderedWindows.compactMap { window in
            (window.activePane?.paneId ?? window.panes.first?.paneId).map(PaneLinkedTabs.Destination.sourcePane)
        } + resourceGroups.flatMap(\.items).map(PaneLinkedTabs.Destination.tab)
        guard let flatIndex = sequence.firstIndex(of: .tab(tab)), sequence.indices.contains(flatIndex + direction) else {
            return nil
        }
        return sequence[flatIndex + direction]
    }

    private func destination(for tab: RoomTabID) -> PaneLinkedTabs.Destination<PaneLinkedTabID>? {
        if let resource = items.first(where: { $0.roomTabID == tab }) {
            return .tab(resource)
        }
        if
            let window = windows.first(where: { $0.roomTabID == tab }),
            let paneID = window.activePane?.paneId ?? window.panes.first?.paneId {
            return .sourcePane(paneID)
        }
        return nil
    }

    func isPrivateFile(_ tab: RoomTabID) -> Bool {
        guard case let .file(id) = tab else { return false }
        return files.contains { $0.id == id && $0.hostTab == nil }
    }

    func sharedMove(
        _ source: RoomTabID, before target: RoomTabID?, side: InsertionSide = .before, layout: RoomTabLayout,
        topLevelOrder: [IOSTopLevelTabID] = []
    ) -> RoomTabLayout.Edit? {
        let entries = sharedEntries(layout, topLevelOrder: topLevelOrder)
        guard let entry = entries.first(where: { $0.tabs.contains(source) }) else { return nil }
        let siblings: [RoomTabID]
        if case let .group(.resource, members) = entry {
            siblings = members
        } else {
            siblings = entries.flatMap { entry -> [RoomTabID] in
                if case .group(.resource, _) = entry {
                    return []
                }
                return entry.tabs
            }
        }
        if let target {
            guard target != source, siblings.contains(target) else { return nil }
            if side == .after {
                let keepsGroup = layout.groups[source].map { $0 == layout.groups[target] } ?? false
                return .moveToEnd(source, after: target, groupMembership: keepsGroup ? .keep : nil)
            }
            return .move(source, before: target)
        }
        guard let anchor = siblings.last(where: { $0 != source && !isPrivateFile($0) }) else { return nil }
        return .moveToEnd(source, after: anchor)
    }

    static func insertionLine(
        for source: RoomTabID, from current: [RoomTabEntry<RoomTabID>],
        to reordered: [RoomTabEntry<RoomTabID>], expandedGroup: RoomTabGroup?, preserveGroupPositions: Bool = false
    ) -> InsertionLine? {
        guard let slot = reordered.firstIndex(where: { $0.tabs.contains(source) }) else { return nil }
        let destination = reordered[slot]
        let currentRows = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        if
            destination.isAutomaticGroup, preserveGroupPositions,
            RoomTabEntry.positionChanged(of: destination.id, from: current, to: reordered),
            let anchor = RoomTabEntry.insertionAnchor(for: source, from: current, to: reordered) {
            if anchor.side == .before {
                return .before(anchor.row)
            }
            let entry = currentRows[anchor.row]
            return .after(entry.map { lastVisibleRow(in: $0, excluding: destination.tabs, expandedGroup: expandedGroup) } ?? anchor.row)
        }
        if case let .group(group, members) = destination, let origin = currentRows[destination.id] {
            if group != expandedGroup {
                return .after(origin.id)
            }
            let originalMembers = origin.tabs.filter { $0 != source }
            let originalIDs = Set(originalMembers)
            let memberSlot = members.prefix { $0 != source }.filter(originalIDs.contains).count
            let previous = originalMembers.prefix(memberSlot).last
            return .after(previous.map(RowID.tab) ?? origin.id)
        }

        if case .tab = destination, currentRows[destination.id] != nil {
            let siblings = current.filter { $0.id != destination.id }
            if let previous = siblings.prefix(slot).last {
                return .after(lastVisibleRow(in: previous, excluding: destination.tabs, expandedGroup: expandedGroup))
            }
            return siblings.first.map { .before($0.id) }
        }

        if destination.isAutomaticGroup {
            let previous = reordered[..<slot].reversed().lazy.filter(\.isAutomaticGroup).compactMap { currentRows[$0.id] }.first
            if let previous {
                return .after(lastVisibleRow(in: previous, excluding: destination.tabs, expandedGroup: expandedGroup))
            }
            if let next = reordered.dropFirst(slot + 1).first(where: { $0.isAutomaticGroup && currentRows[$0.id] != nil }) {
                return .before(next.id)
            }
        }

        let projectedSiblings = reordered.filter {
            $0.id != destination.id && (!$0.isAutomaticGroup || (!destination.isAutomaticGroup && currentRows[$0.id] != nil))
        }
        let owners = Dictionary(uniqueKeysWithValues: current.flatMap { row in row.tabs.map { ($0, row.id) } })
        let remaining = Set(projectedSiblings.compactMap { row in
            if currentRows[row.id] != nil {
                return row.id
            }
            return row.tabs.lazy.compactMap { owners[$0] }.first
        })
        let siblings = current.filter { remaining.contains($0.id) }
        if let previous = siblings.prefix(slot).last {
            return .after(lastVisibleRow(in: previous, excluding: destination.tabs, expandedGroup: expandedGroup))
        }
        return (siblings.first?.id ?? owners[source]).map(InsertionLine.before)
    }

    private static func lastVisibleRow(
        in entry: RoomTabEntry<RoomTabID>, excluding tabs: [RoomTabID], expandedGroup: RoomTabGroup?
    ) -> RowID {
        if
            case let .group(group, members) = entry, group == expandedGroup,
            let lastMember = members.last(where: { !tabs.contains($0) }) {
            return .tab(lastMember)
        }
        return entry.id
    }

    func sharedEntries(_ layout: RoomTabLayout, topLevelOrder: [IOSTopLevelTabID] = []) -> [RoomTabEntry<RoomTabID>] {
        let resources = Dictionary(items.map { ($0.roomTabID, $0) }, uniquingKeysWith: { first, _ in first })
        let windowTabs = topLevel(stored: topLevelOrder).compactMap(\.roomTabID)
        let privateFiles = Set(files.filter { $0.hostTab == nil }.map { RoomTabID.file($0.id) })
        let allResourceTabs = resourceGroups.flatMap(\.items).map(\.roomTabID)
        let sharedResourceTabs = allResourceTabs.filter { !privateFiles.contains($0) }
        let catalog = windowTabs + sharedResourceTabs
        let sharedOrder = layout.ordered(catalog)
        let combinedOrder = sharedOrder + allResourceTabs.filter(privateFiles.contains)
        let preserveGroupPositions = layout.ordersGroups == true || ordersGroups
        let entries = RoomTabEntry.grouped(combinedOrder, preserveGroupPositions: preserveGroupPositions) { tab in
            if !privateFiles.contains(tab), let group = layout.groups[tab] {
                return .manual(group)
            }
            return resources[tab].map { RoomTabGroup.resource($0.resourceKind) }
        }.map { entry in
            guard case let .group(.resource(.files), members) = entry, members.contains(where: privateFiles.contains) else { return entry }
            let visible = Set(members)
            var shared = members.filter { !privateFiles.contains($0) }.makeIterator()
            let order = allResourceTabs.filter(visible.contains).map { privateFiles.contains($0) ? $0 : shared.next() ?? $0 }
            return .group(.resource(.files), order)
        }
        if preserveGroupPositions, entries.contains(where: { $0.tabs.allSatisfy(isPrivateFile) }) {
            return placingPrivateEntries(entries, stored: topLevelOrder)
        }
        return entries
    }

    var sharedSourcePanes: [RoomTabID: String] {
        Dictionary(items.compactMap { item in
            guard isShareable(item.roomTabID) else { return nil }
            return (item.roomTabID, item.resourceKind.autoGroupKey)
        }, uniquingKeysWith: { first, _ in first })
    }

    func projecting(_ edit: RoomTabLayout.Edit, in layout: RoomTabLayout, topLevelOrder: [IOSTopLevelTabID]) -> RoomTabLayout? {
        let catalog = initialSharedOrder(topLevelOrder: topLevelOrder)
        var projected = layout.reconciled(with: catalog)
        if case let .moveGroup(moving, _, _, _) = edit {
            projected = projected.initializingGroupOrder(
                from: sharedEntries(layout, topLevelOrder: topLevelOrder).flatMap(\.tabs).filter(isShareable),
                windowOrder: windows.compactMap(\.roomTabID),
                moving: moving,
                sourcePanes: sharedSourcePanes,
                paneOrder: ResourceTabKind.canonicalGroupKeys
            )
        }
        return projected.apply(edit, catalog: catalog, sourcePanes: sharedSourcePanes) ? projected : nil
    }

    private func placingPrivateEntries(_ entries: [RoomTabEntry<RoomTabID>], stored: [IOSTopLevelTabID]) -> [RoomTabEntry<RoomTabID>] {
        let owners = Dictionary(uniqueKeysWithValues: entries.flatMap { row in row.tabs.map { ($0, row.id) } })
        let privateIDs = Set(entries.filter { $0.tabs.allSatisfy(isPrivateFile) }.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var seen: Set<RowID> = []
        var slot = 0
        var privateAfter: [Int: [RoomTabEntry<RoomTabID>]] = [:]
        for tab in stored.compactMap(\.roomTabID) + entries.flatMap(\.tabs) {
            guard let id = owners[tab], seen.insert(id).inserted else { continue }
            if privateIDs.contains(id), let entry = byID[id] {
                privateAfter[slot, default: []].append(entry)
            } else {
                slot += 1
            }
        }
        var result: [RoomTabEntry<RoomTabID>] = []
        slot = 0
        for entry in entries where !privateIDs.contains(entry.id) {
            result.append(contentsOf: privateAfter[slot, default: []])
            result.append(entry)
            slot += 1
        }
        result.append(contentsOf: privateAfter[slot, default: []])
        return result
    }

    func sourcePaneID(_ item: PaneLinkedTabID) -> String? {
        switch item {
        case let .file(id): files.first { $0.id == id }?.sourcePaneID
        case let .browser(id): browsers.first { $0.id == id }?.sourcePaneID
        case let .simulator(id): simulators.first { $0.id == id }?.sourcePaneID
        }
    }

    func sourceWindow(for item: PaneLinkedTabID) -> TmuxWindow? {
        guard let sourcePaneID = sourcePaneID(item) else { return nil }
        return windows.first { $0.panes.contains { $0.paneId == sourcePaneID } }
    }

    func returnTarget(for item: PaneLinkedTabID, openedFrom origin: WorkspacePaneIdentity?) -> (paneID: String, window: TmuxWindow)? {
        if let paneID = sourcePaneID(item) {
            return sourceWindow(for: item).map { (paneID, $0) }
        }
        guard let origin else { return nil }
        for window in windows {
            if let pane = window.panes.first(where: { origin.isSamePane(as: $0.workspaceIdentity) }) {
                return (pane.paneId, window)
            }
        }
        return nil
    }

    func title(for source: String?) -> String {
        guard let source else { return "Other" }
        guard
            let window = windows.first(where: { $0.panes.contains { $0.paneId == source } }),
            let pane = window.panes.first(where: { $0.paneId == source }) else { return "Source closed" }
        let name = window.windowName.isEmpty ? "Window \(window.windowIndex)" : window.windowName
        return window.panes.count > 1 ? "\(name) · \(pane.paneIndex + 1)" : name
    }

    func colorKey(for source: String?) -> String? {
        windows.flatMap(\.panes).first { $0.paneId == source }?.workspaceIdentity?.paneID.uuidString ?? source
    }

    func moving(_ source: IndexSet, to destination: Int, in group: ResourceGroup) -> [PaneLinkedTabID] {
        var moved = group.items
        moved.move(fromOffsets: source, toOffset: destination)
        return mergingLinkedOrder(moved)
    }

    func moving(_ source: IndexSet, to destination: Int, in group: PaneLinkedTabs.Group<PaneLinkedTabID>) -> [PaneLinkedTabID] {
        var moved = group.items
        moved.move(fromOffsets: source, toOffset: destination)
        return mergingLinkedOrder(moved)
    }

    func movingPrivateMember(_ source: RoomTabID, before target: RoomTabID, side: InsertionSide = .before, layout: RoomTabLayout) -> [PaneLinkedTabID]? {
        guard
            source != target, isPrivateFile(source) || isPrivateFile(target),
            case let .group(.resource, members)? = sharedEntries(layout).first(where: { $0.tabs.contains(source) }) else { return nil }
        var moved = members.filter { $0 != source }
        guard let index = moved.firstIndex(of: target) else { return nil }
        moved.insert(source, at: index + (side == .after ? 1 : 0))
        guard moved.filter({ !isPrivateFile($0) }) == members.filter({ !isPrivateFile($0) }) else { return nil }
        let resources = Dictionary(items.map { ($0.roomTabID, $0) }, uniquingKeysWith: { first, _ in first })
        return mergingLinkedOrder(moved.compactMap { resources[$0] })
    }

    private func mergingLinkedOrder(_ order: [PaneLinkedTabID]) -> [PaneLinkedTabID] {
        var replacement = order.makeIterator()
        let members = Set(order)
        // Keep saved slots for descriptors that have not arrived yet.
        let fullOrder = PaneLinkedTabs.ordered(storedOrder + items, stored: storedOrder)
        return fullOrder.map { members.contains($0) ? (replacement.next() ?? $0) : $0 }
    }
}

extension PaneLinkedTabID {
    var roomTabID: RoomTabID {
        switch self {
        case let .file(id): .file(id)
        case let .browser(id),
             let .simulator(id): .browser(id)
        }
    }

    var resourceKind: ResourceTabKind {
        switch self {
        case .file: .files
        case .browser: .browser
        case .simulator: .simulator
        }
    }
}

extension TmuxWindow {
    var roomTabID: RoomTabID? {
        panes.first?.workspaceIdentity.map { .window($0.windowID) }
    }
}
