import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation
import Observation

@MainActor
@Observable
final package class HostRoomTabLayouts {
    @ObservationIgnored @Dependency(PreferencesService.self) private var preferences
    private var layouts: [UUID: RoomTabLayout]
    @ObservationIgnored private var editsInFlight: Set<UUID> = []
    private static let preferenceKey = "sessionTabLayouts"

    package init() {
        @Dependency(PreferencesService.self) var preferences
        self.layouts = preferences.data(Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode([UUID: RoomTabLayout].self, from: $0) } ?? [:]
    }

    package func snapshot(sessionID: UUID, catalog: [RoomTabID]) -> RoomTabLayout {
        guard let layout = layouts[sessionID] else { return RoomTabLayout().reconciled(with: catalog) }
        return Self.withLiveWindows(layout, catalog: catalog)
    }

    /// Establish a human Files tab's position inside the Files automatic group
    /// (never jumping ahead of terminal windows) before publishing its open response.
    package func placeNewHumanFile(_ id: UUID, sessionID: UUID, catalog: [RoomTabID], humanFiles: Set<RoomTabID>) throws {
        guard !editsInFlight.contains(sessionID) else {
            throw FileBrowserError.message("The session's tab layout is already being updated. Try again shortly.")
        }
        let tab = RoomTabID.file(id)
        var layout = snapshot(sessionID: sessionID, catalog: catalog)
        let lastUngroupedFile = layout.order.last { candidate in
            guard candidate != tab, layout.groups[candidate] == nil else { return false }
            if case .file = candidate {
                return true
            }
            return false
        }
        guard layout.apply(.moveToEnd(tab, after: lastUngroupedFile, groupMembership: .leave), catalog: catalog) else {
            throw FileBrowserError.message("The Files tab is no longer part of the session.")
        }
        var updated = layouts
        updated[sessionID] = layout
        try save(updated)
    }

    package func apply(
        _ request: EditRoomTabLayout, catalog: [RoomTabID], sourcePanes: [RoomTabID: String] = [:], paneOrder: [String] = [],
        confirm: (RoomTabLayout) async throws -> [RoomTabID]?
    ) async throws {
        guard editsInFlight.insert(request.sessionID).inserted else {
            throw FileBrowserError.message("The room's tab layout is already being updated. Try again shortly.")
        }
        defer { editsInFlight.remove(request.sessionID) }
        let stored: RoomTabLayout
        if let existing = layouts[request.sessionID] {
            stored = existing
        } else if case .moveGroup = request.edit {
            // Group initialization merges rows, not individual visible member slots.
            stored = RoomTabLayout(order: catalog)
        } else {
            stored = RoomTabLayout(order: Self.fillSlots(in: catalog, with: request.initialOrder ?? []))
        }
        var layout = Self.withLiveWindows(stored, catalog: catalog)
        if case let .moveGroup(moving, _, _, _) = request.edit, layout.ordersGroups != true, let initialOrder = request.initialOrder {
            guard request.initialOrderRevision == layout.revision else {
                throw FileBrowserError.message("The tab order changed while this group was being dragged. Refresh the tabs and try again.")
            }
            layout = layout.initializingGroupOrder(from: initialOrder, windowOrder: catalog.filter {
                if case .window = $0 {
                    true
                } else {
                    false
                }
            }, moving: moving, sourcePanes: sourcePanes, paneOrder: paneOrder)
        }
        guard layout.apply(request.edit, catalog: catalog, sourcePanes: sourcePanes) else {
            throw FileBrowserError.message("One of these tabs is no longer part of the room.")
        }
        let confirmedWindows = try await confirm(layout)
        guard editsInFlight.contains(request.sessionID) else {
            throw FileBrowserError.message("This room is no longer available. Refresh the room list.")
        }
        if let visibleWindows = request.visibleWindows, let confirmedWindows {
            layout = Self.reinsertingOutsideWindows(in: layout, visible: Set(visibleWindows), confirmed: confirmedWindows)
        }
        var updated = layouts
        updated[request.sessionID] = layout
        try save(updated)
    }

    package func beginMove(between rooms: Set<UUID>) throws {
        guard editsInFlight.isDisjoint(with: rooms) else {
            throw FileBrowserError.message("A folder's tab layout is already being updated. Try again shortly.")
        }
        editsInFlight.formUnion(rooms)
    }

    package func endMove(between rooms: Set<UUID>) {
        editsInFlight.subtract(rooms)
    }

    package func recordMove(from source: UUID, to target: UUID, window: UUID, catalogs: [UUID: [RoomTabID]]) throws {
        guard let destination = catalogs[target], destination.contains(.window(window)) else {
            throw FileBrowserError.message("Could not confirm the moved tab in the destination folder.")
        }
        var updated = layouts
        for id in [source, target] {
            guard let catalog = catalogs[id] else {
                updated.removeValue(forKey: id)
                continue
            }
            // Discard stale membership from an earlier visit to this room.
            let remaining = snapshot(sessionID: id, catalog: catalog.filter { $0 != .window(window) })
            let layout = remaining.reconciled(with: catalog)
            updated[id] = RoomTabLayout(order: layout.order, groups: layout.groups, revision: layout.revision + 1, ordersGroups: layout.ordersGroups)
        }
        try save(updated)
    }

    package func remove(_ sessionID: UUID) throws {
        editsInFlight.remove(sessionID)
        var updated = layouts
        guard updated.removeValue(forKey: sessionID) != nil else { return }
        try save(updated)
    }

    private func save(_ updated: [UUID: RoomTabLayout]) throws {
        try preferences.setData(JSONEncoder().encode(updated), Self.preferenceKey)
        layouts = updated
    }

    private static func reinsertingOutsideWindows(
        in layout: RoomTabLayout, visible: Set<RoomTabID>, confirmed: [RoomTabID]
    ) -> RoomTabLayout {
        let windows = Set(confirmed)
        guard layout.order.filter(windows.contains) != confirmed else { return layout }
        let outside = windows.subtracting(visible)
        var remaining = confirmed[...]
        var order: [RoomTabID] = []
        // Preserve the edited order of resources and visible windows. Insert the
        // other windows before their next visible neighbor in confirmed tmux order.
        for tab in layout.order where !outside.contains(tab) {
            if visible.contains(tab) {
                let preceding = remaining.prefix(while: outside.contains)
                order.append(contentsOf: preceding)
                remaining = remaining.dropFirst(preceding.count + 1)
            }
            order.append(tab)
        }
        order.append(contentsOf: remaining)
        return RoomTabLayout(order: order, groups: layout.groups, revision: layout.revision, ordersGroups: layout.ordersGroups)
    }

    private static func withLiveWindows(_ layout: RoomTabLayout, catalog: [RoomTabID]) -> RoomTabLayout {
        let current = layout.reconciled(with: catalog)
        let windows = catalog.filter {
            if case .window = $0 {
                true
            } else {
                false
            }
        }
        return RoomTabLayout(
            order: fillSlots(in: current.order, with: windows),
            groups: current.groups, revision: current.revision, ordersGroups: current.ordersGroups
        )
    }

    private static func fillSlots(in order: [RoomTabID], with preferred: [RoomTabID]) -> [RoomTabID] {
        let members = Set(order)
        var seen = Set<RoomTabID>()
        var replacements = preferred.filter { members.contains($0) && seen.insert($0).inserted }.makeIterator()
        return order.map { seen.contains($0) ? replacements.next() ?? $0 : $0 }
    }
}
