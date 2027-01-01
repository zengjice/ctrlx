import CtrlxCommon
import CtrlxNetworking
import Foundation
import SwiftUI

/// Persistent window UUIDs keep private resource placement through tmux restarts.
enum IOSTopLevelTabID: Codable, Hashable, Sendable {
    case window(UUID)
    case legacyWindow(String)
    case resource(PaneLinkedTabID)

    init(window: TmuxWindow) {
        if let id = window.panes.first?.workspaceIdentity?.windowID {
            self = .window(id)
        } else {
            self = .legacyWindow(window.stableId)
        }
    }

    var roomTabID: RoomTabID? {
        switch self {
        case let .window(id): .window(id)
        case let .resource(tab): tab.roomTabID
        case .legacyWindow: nil
        }
    }
}

@MainActor
extension IOSPaneLinkedTabs {
    func topLevel(stored: [IOSTopLevelTabID]) -> [IOSTopLevelTabID] {
        PaneLinkedTabs.ordered(windows.map(IOSTopLevelTabID.init(window:)), stored: stored)
    }

    /// Picks the first visible resource tab for a resource-only Folder (0 terminal windows),
    /// respecting shared layout order when available and falling back to canonical
    /// `Files → Browser → Simulator` order otherwise.
    func firstResourceSelection(layout: RoomTabLayout?, topLevelOrder: [IOSTopLevelTabID]) -> PaneLinkedTabID? {
        if let layout {
            for tab in sharedEntries(layout, topLevelOrder: topLevelOrder).flatMap(\.tabs) {
                if let resource = items.first(where: { $0.roomTabID == tab }) {
                    return resource
                }
            }
        }
        return resourceGroups.first?.items.first
    }

    /// Keeps `current` if it is still open in a 0-terminal resource-only Folder;
    /// otherwise selects the first visible resource tab (e.g. after the active resource
    /// is closed by another device). Returns `nil` when terminals exist or a new
    /// terminal/Agent creation flow is in flight.
    func reconciledResourceOnlySelection(
        current: PaneLinkedTabID?,
        layout: RoomTabLayout?,
        topLevelOrder: [IOSTopLevelTabID],
        isCreatingTerminal: Bool = false
    ) -> PaneLinkedTabID? {
        guard windows.isEmpty, !isCreatingTerminal else { return nil }
        if let current, items.contains(current) {
            return current
        }
        return firstResourceSelection(layout: layout, topLevelOrder: topLevelOrder)
    }

    func initialSharedOrder(topLevelOrder: [IOSTopLevelTabID]) -> [RoomTabID] {
        let order = topLevel(stored: topLevelOrder).compactMap(\.roomTabID)
            + resourceGroups.flatMap(\.items).map(\.roomTabID)
        return order.filter { !isPrivateFile($0) }
    }

    func movingPrivateTab(
        _ source: RoomTabID, before targets: [RoomTabID], side: InsertionSide = .before,
        layout: RoomTabLayout, stored: [IOSTopLevelTabID]
    ) -> [IOSTopLevelTabID]? {
        guard isPrivateFile(source) || (targets.count == 1 && targets.contains(where: isPrivateFile)) else { return nil }
        let entries = sharedEntries(layout, topLevelOrder: stored)
        guard let entry = entries.first(where: { $0.id == .tab(source) }), !targets.contains(source) else { return nil }
        var moved = entries.filter { $0.id != entry.id }
        if let target = targets.first {
            guard let index = moved.firstIndex(where: { $0.tabs.contains(target) }) else { return nil }
            moved.insert(entry, at: index + (side == .after ? 1 : 0))
        } else {
            moved.append(entry)
        }
        // A local move can only change the positions of private rows.
        let privateRows = Set(entries.compactMap { entry -> RoomTabEntry<RoomTabID>.ID? in
            guard case let .tab(tab) = entry, isPrivateFile(tab) else { return nil }
            return entry.id
        })
        guard moved.map(\.id).filter({ !privateRows.contains($0) }) == entries.map(\.id).filter({ !privateRows.contains($0) }) else { return nil }

        // Save visible group members as anchors using the existing tab IDs.
        let current = windows.map(IOSTopLevelTabID.init(window:)) + items.map(IOSTopLevelTabID.resource)
        let byID = Dictionary(current.compactMap { tab in tab.roomTabID.map { ($0, tab) } }, uniquingKeysWith: { first, _ in first })
        let order = moved.flatMap(\.tabs).compactMap { byID[$0] }
        return mergingTopLevelOrder(order, into: current, stored: stored)
    }

    func movingTopLevel(_ offsets: IndexSet, to destination: Int, stored: [IOSTopLevelTabID]) -> [IOSTopLevelTabID] {
        let current = topLevel(stored: stored)
        var reordered = current
        reordered.move(fromOffsets: offsets, toOffset: destination)
        return mergingTopLevelOrder(reordered, into: current, stored: stored)
    }

    func movingTopLevelResources(_ offsets: IndexSet, to destination: Int, stored: [IOSTopLevelTabID]) -> [IOSTopLevelTabID] {
        let current = PaneLinkedTabs.ordered(
            windows.map(IOSTopLevelTabID.init(window:)) + items.map(IOSTopLevelTabID.resource),
            stored: stored
        )
        var resources = current.filter {
            if case .resource = $0 {
                return true
            }
            return false
        }
        resources.move(fromOffsets: offsets, toOffset: destination)
        return mergingTopLevelOrder(resources, into: current, stored: stored)
    }

    func topLevelOrder(for order: [RoomTabID], stored: [IOSTopLevelTabID]) -> [IOSTopLevelTabID] {
        let current = windows.map(IOSTopLevelTabID.init(window:)) + items.map(IOSTopLevelTabID.resource)
        let byID = Dictionary(current.compactMap { tab in tab.roomTabID.map { ($0, tab) } }, uniquingKeysWith: { first, _ in first })
        return mergingTopLevelOrder(order.compactMap { byID[$0] }, into: current, stored: stored)
    }

    private func mergingTopLevelOrder(_ order: [IOSTopLevelTabID], into current: [IOSTopLevelTabID], stored: [IOSTopLevelTabID]) -> [IOSTopLevelTabID] {
        var replacement = order.makeIterator()
        let members = Set(order)
        return PaneLinkedTabs.ordered(stored + current, stored: stored).map { members.contains($0) ? (replacement.next() ?? $0) : $0 }
    }
}
