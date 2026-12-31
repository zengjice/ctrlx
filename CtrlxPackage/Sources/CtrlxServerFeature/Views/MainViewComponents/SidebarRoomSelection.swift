import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxCommon
import Foundation

/// Unified top-level Rooms are keyed by their durable `WorkspaceRoom.id`;
/// unassigned single-Host directory fallback sessions are keyed by `(host, sessionName)`.
enum SidebarRoomSelection: Hashable {
    case workspaceRoom(id: UUID)
    case local(sessionName: String)
    case remote(hostID: String, sessionName: String)
}

/// Pure visible-order calculation for macOS sidebar keyboard room cycling and
/// local-room selection highlighting.
enum SidebarRoomCycling {
    struct Item: Equatable {
        let selection: SidebarRoomSelection
        let scrollID: String
    }

    struct RemoteHostSlice {
        let hostID: String
        let isExpanded: Bool
        let isHiddenByAlert: Bool
        let rooms: [String]
    }

    /// Computes the deduplicated visible sidebar order:
    /// - In `.activityFirst`, visible `Pinned`, `Active`, and non-collapsed `Recent` rows come first.
    /// - Expanded host sections (`Local`, then paired remote hosts) follow in display order.
    /// - Collapsed or alert-replaced host sections are skipped so keyboard cycling never
    ///   selects a hidden row.
    static func visibleOrder(
        groupingMode: RoomGroupingMode,
        workspaceRooms: [UUID] = [],
        pinnedRooms: [SidebarRoomSelection] = [],
        activeRooms: [SidebarRoomSelection],
        recentRooms: [SidebarRoomSelection],
        isRecentCollapsed: Bool,
        localRooms: [String],
        isLocalExpanded: Bool,
        remoteHosts: [RemoteHostSlice]
    ) -> [Item] {
        var seen: Set<SidebarRoomSelection> = []
        var result: [Item] = []

        func append(_ selection: SidebarRoomSelection, scrollID: String) {
            guard seen.insert(selection).inserted else { return }
            result.append(Item(selection: selection, scrollID: scrollID))
        }

        if groupingMode == .activityFirst {
            for selection in pinnedRooms {
                append(selection, scrollID: aggregateScrollID(for: selection))
            }
            for selection in activeRooms {
                append(selection, scrollID: aggregateScrollID(for: selection))
            }
            if !isRecentCollapsed {
                for selection in recentRooms {
                    append(selection, scrollID: aggregateScrollID(for: selection))
                }
            }
        }

        for id in workspaceRooms {
            append(.workspaceRoom(id: id), scrollID: workspaceRoomScrollID(id: id))
        }

        if isLocalExpanded {
            for name in localRooms {
                append(.local(sessionName: name), scrollID: name)
            }
        }

        for host in remoteHosts where host.isExpanded && !host.isHiddenByAlert {
            for name in host.rooms {
                append(
                    .remote(hostID: host.hostID, sessionName: name),
                    scrollID: remoteScrollID(hostID: host.hostID, sessionName: name)
                )
            }
        }

        return result
    }

    struct OrderContext: Equatable {
        let localSessionOrder: [String]
        let remoteSessionOrderByHost: [String: [String]]
        let pairedHostIDs: [String]
        let sortMode: SidebarSortMode
        let pinnedRooms: [SidebarRoomSelection]

        init(
            localSessionOrder: [String],
            remoteSessionOrderByHost: [String: [String]],
            pairedHostIDs: [String],
            sortMode: SidebarSortMode,
            pinnedRooms: [SidebarRoomSelection] = []
        ) {
            self.localSessionOrder = localSessionOrder
            self.remoteSessionOrderByHost = remoteSessionOrderByHost
            self.pairedHostIDs = pairedHostIDs
            self.sortMode = sortMode
            self.pinnedRooms = pinnedRooms
        }

        static let `default` = OrderContext(
            localSessionOrder: [],
            remoteSessionOrderByHost: [:],
            pairedHostIDs: [],
            sortMode: .statusPriority
        )
    }

    struct CycleSession: Equatable {
        var orderedSelections: [SidebarRoomSelection]
        var lastSelected: SidebarRoomSelection
        var lastStepAt: Date
        var orderContext: OrderContext

        static let inactivityTimeout: TimeInterval = 5
    }

    /// Steps one item in `direction` while preserving a stable traversal order
    /// across continuous keyboard cycling in `.activityFirst` mode so
    /// `recordRoomVisit` promotions do not oscillate between two rooms.
    /// In `.byHost` mode (or whenever manual/sort order changes), follows
    /// `liveItems` immediately.
    static func nextInCycle(
        session: inout CycleSession?,
        liveItems: [Item],
        current: SidebarRoomSelection?,
        direction: Int,
        groupingMode: RoomGroupingMode = .activityFirst,
        orderContext: OrderContext = .default,
        now: Date = Date()
    ) -> Item? {
        guard !liveItems.isEmpty else {
            session = nil
            return nil
        }

        guard groupingMode == .activityFirst else {
            session = nil
            return adjacentItem(in: liveItems, current: current, direction: direction)
        }

        let scrollIDsBySelection = Dictionary(
            uniqueKeysWithValues: liveItems.map { ($0.selection, $0.scrollID) }
        )

        let activeItems: [Item]
        if
            let existing = session,
            existing.lastSelected == current,
            existing.orderContext == orderContext,
            now.timeIntervalSince(existing.lastStepAt) <= CycleSession.inactivityTimeout,
            Set(existing.orderedSelections) == Set(scrollIDsBySelection.keys) {
            activeItems = existing.orderedSelections.compactMap { selection in
                scrollIDsBySelection[selection].map { Item(selection: selection, scrollID: $0) }
            }
        } else {
            activeItems = liveItems
        }

        guard let next = adjacentItem(in: activeItems, current: current, direction: direction) else {
            session = nil
            return nil
        }
        session = CycleSession(
            orderedSelections: activeItems.map(\.selection),
            lastSelected: next.selection,
            lastStepAt: now,
            orderContext: orderContext
        )
        return next
    }

    static func adjacentItem(
        in items: [Item],
        current: SidebarRoomSelection?,
        direction: Int
    ) -> Item? {
        guard !items.isEmpty else { return nil }
        let nextIndex: Int
        if let current, let currentIndex = items.firstIndex(where: { $0.selection == current }) {
            nextIndex = (currentIndex + direction + items.count) % items.count
        } else {
            nextIndex = direction >= 0 ? 0 : items.count - 1
        }
        return items[nextIndex]
    }

    static func workspaceRoomScrollID(id: UUID) -> String {
        "workspace-room:\(id.uuidString)"
    }

    static func aggregateScrollID(for selection: SidebarRoomSelection) -> String {
        switch selection {
        case let .workspaceRoom(id): workspaceRoomScrollID(id: id)
        case let .local(name): "aggregate:\(name)"
        case let .remote(hostID, name): "aggregate:\(hostID):\(name)"
        }
    }

    static func remoteScrollID(hostID: String, sessionName: String) -> String {
        "remote:\(hostID):\(sessionName)"
    }

    static func isLocalRoomHighlighted(
        sessionName: String,
        currentLocalRoomName: String?,
        highlightEnabled: Bool
    ) -> Bool {
        highlightEnabled && currentLocalRoomName == sessionName
    }
}
