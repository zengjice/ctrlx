import CtrlxNetworking
import Foundation

/// One deduplicated cross-Host resource tab owned by a unified `WorkspaceRoom`.
public struct WorkspaceRoomResourceEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: WorkspaceRoomResourceTabID
    /// `nil` for local Mac Host, `pairID` for a paired Remote Host.
    public let pairID: String?
    public let hostDisplayName: String
    public let sessionName: String
    public let title: String
    /// Raw tmux pane ID on the resource's owning Host (preserved for return-to-source,
    /// annotations, and source badges; never compared across Hosts).
    public let sourcePaneID: String?
    /// Resolved live owner Agent in this Room, if this resource was created by an Agent.
    public let sourceAgentID: AgentID?
    public let sourceAgentTitle: String?
    public let sourceRoomID: UUID?
    public let isPrivate: Bool

    public var kind: ResourceTabKind {
        id.kind
    }

    public var tabID: UUID {
        id.tabID
    }

    public var tabRef: WorkspaceRoomTabID {
        .resource(id)
    }

    public init(
        id: WorkspaceRoomResourceTabID,
        pairID: String?,
        hostDisplayName: String,
        sessionName: String,
        title: String,
        sourcePaneID: String? = nil,
        sourceAgentID: AgentID? = nil,
        sourceAgentTitle: String? = nil,
        sourceRoomID: UUID? = nil,
        isPrivate: Bool = false
    ) {
        self.id = id
        self.pairID = pairID
        self.hostDisplayName = hostDisplayName
        self.sessionName = sessionName
        self.title = title
        self.sourcePaneID = sourcePaneID
        self.sourceAgentID = sourceAgentID
        self.sourceAgentTitle = sourceAgentTitle
        self.sourceRoomID = sourceRoomID
        self.isPrivate = isPrivate
    }
}

/// Pure cross-Host filtering, attribution, and deduplication for unified `WorkspaceRoom` resources.
public enum WorkspaceRoomTabAggregator {
    /// Candidate resource supplied by a Host (local or remote) before Room attribution filtering.
    public struct Candidate: Equatable, Sendable {
        public let id: WorkspaceRoomResourceTabID
        public let pairID: String?
        public let hostDisplayName: String
        public let sessionName: String
        public let title: String
        public let sourcePaneID: String?
        /// Durable pane UUID on `id.hostID` resolved from live tmux state for `sourcePaneID`.
        public let sourcePaneUUID: UUID?
        public let sourceRoomID: UUID?
        public let isPrivate: Bool

        public init(
            id: WorkspaceRoomResourceTabID,
            pairID: String?,
            hostDisplayName: String,
            sessionName: String,
            title: String,
            sourcePaneID: String? = nil,
            sourcePaneUUID: UUID? = nil,
            sourceRoomID: UUID? = nil,
            isPrivate: Bool = false
        ) {
            self.id = id
            self.pairID = pairID
            self.hostDisplayName = hostDisplayName
            self.sessionName = sessionName
            self.title = title
            self.sourcePaneID = sourcePaneID
            self.sourcePaneUUID = sourcePaneUUID
            self.sourceRoomID = sourceRoomID
            self.isPrivate = isPrivate
        }
    }

    /// Aggregates all valid resources for `room` across every Host and deduplicates by
    /// `(hostID, sessionID, kind, tabID)` (keeping the first entry when both a directory
    /// tab and an open-file tab share the same ID).
    ///
    /// Attribution contract:
    /// - Agent-owned resource (`sourcePaneID != nil`): included iff `(hostID, sourcePaneUUID)`
    ///   is an active member of `room`.
    /// - Manual resource (`sourcePaneID == nil`): included iff `sourceRoomID == room.id`.
    ///   Folder-created manual resources (`sourceRoomID == nil`) and other-Room manual resources
    ///   (`sourceRoomID != room.id`) are strictly excluded.
    public static func aggregate(
        room: WorkspaceRoom,
        routes: [WorkspaceRoomPaneRoute],
        candidates: [Candidate]
    ) -> [WorkspaceRoomResourceEntry] {
        let memberIDs = Set(room.members.map(\.agentID))
        let routesByAgentID = Dictionary(uniqueKeysWithValues: routes.map { ($0.agentID, $0) })
        let routesByHostAndPane: [String: WorkspaceRoomPaneRoute] = Dictionary(
            routes.compactMap { route in
                guard let pane = route.tmuxPaneID, !pane.isEmpty else { return nil }
                return ("\(route.hostID.uuidString):\(route.directorySessionID?.uuidString ?? route.sessionName ?? ""):\(pane)", route)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var seen: Set<WorkspaceRoomResourceTabID> = []
        var result: [WorkspaceRoomResourceEntry] = []
        for candidate in candidates {
            guard seen.insert(candidate.id).inserted else { continue }
            if let explicitRoomID = candidate.sourceRoomID {
                // Explicit manual Room attribution strictly pins the resource to that Room
                // and never migrates if an origin Agent moves to a different Room.
                guard explicitRoomID == room.id else { continue }
                var ownerAgentID: AgentID?
                if let sourcePaneID = candidate.sourcePaneID, !sourcePaneID.isEmpty {
                    if let paneUUID = candidate.sourcePaneUUID {
                        let id = AgentID(hostID: candidate.id.hostID, paneID: paneUUID)
                        ownerAgentID = memberIDs.contains(id) ? id : nil
                    } else {
                        let keyBySession = "\(candidate.id.hostID.uuidString):\(candidate.id.sessionID.uuidString):\(sourcePaneID)"
                        let keyByName = "\(candidate.id.hostID.uuidString):\(candidate.sessionName):\(sourcePaneID)"
                        let route = routesByHostAndPane[keyBySession] ?? routesByHostAndPane[keyByName]
                        ownerAgentID = route.flatMap { memberIDs.contains($0.agentID) ? $0.agentID : nil }
                    }
                }
                let ownerRoute = ownerAgentID.flatMap { routesByAgentID[$0] }
                result.append(WorkspaceRoomResourceEntry(
                    id: candidate.id,
                    pairID: candidate.pairID,
                    hostDisplayName: candidate.hostDisplayName,
                    sessionName: candidate.sessionName,
                    title: candidate.title,
                    sourcePaneID: ownerAgentID != nil ? candidate.sourcePaneID : nil,
                    sourceAgentID: ownerAgentID,
                    sourceAgentTitle: ownerRoute?.title,
                    sourceRoomID: explicitRoomID,
                    isPrivate: candidate.isPrivate
                ))
            } else if let sourcePaneID = candidate.sourcePaneID, !sourcePaneID.isEmpty {
                let ownerAgentID: AgentID?
                if let paneUUID = candidate.sourcePaneUUID {
                    let id = AgentID(hostID: candidate.id.hostID, paneID: paneUUID)
                    ownerAgentID = memberIDs.contains(id) ? id : nil
                } else {
                    let keyBySession = "\(candidate.id.hostID.uuidString):\(candidate.id.sessionID.uuidString):\(sourcePaneID)"
                    let keyByName = "\(candidate.id.hostID.uuidString):\(candidate.sessionName):\(sourcePaneID)"
                    let route = routesByHostAndPane[keyBySession] ?? routesByHostAndPane[keyByName]
                    ownerAgentID = route.flatMap { memberIDs.contains($0.agentID) ? $0.agentID : nil }
                }
                guard let ownerAgentID else { continue }
                let ownerRoute = routesByAgentID[ownerAgentID]
                result.append(WorkspaceRoomResourceEntry(
                    id: candidate.id,
                    pairID: candidate.pairID,
                    hostDisplayName: candidate.hostDisplayName,
                    sessionName: candidate.sessionName,
                    title: candidate.title,
                    sourcePaneID: sourcePaneID,
                    sourceAgentID: ownerAgentID,
                    sourceAgentTitle: ownerRoute?.title,
                    sourceRoomID: nil,
                    isPrivate: candidate.isPrivate
                ))
            }
        }
        return result
    }
}

/// Shared tab-strip projection and layout editing model for unified `WorkspaceRoom` on Mac & iOS.
public struct WorkspaceRoomTabStrip: Equatable, Sendable {
    public let catalog: [WorkspaceRoomTabID]
    /// Shareable tabs eligible to be persisted in `WorkspaceRoom.tabLayout` (Agents + Host-backed resources).
    /// Device-local private tabs (`isPrivate == true`) stay local and are never written to shared Room layouts.
    public let sharedCatalog: [WorkspaceRoomTabID]
    public let privateTabs: Set<WorkspaceRoomTabID>
    public let entries: [RoomTabEntry<WorkspaceRoomTabID>]

    public init(
        routes: [WorkspaceRoomPaneRoute],
        resources: [WorkspaceRoomResourceEntry],
        layout: WorkspaceRoomTabLayout?
    ) {
        let agentTabs = routes.map { WorkspaceRoomTabID.agent($0.agentID) }
        let sharedResources = resources.filter { !$0.isPrivate }.map(\.tabRef)
        let privateResourceList = resources.filter(\.isPrivate).map(\.tabRef)
        let sharedCatalog = agentTabs + sharedResources
        let privateSet = Set(privateResourceList)
        self.sharedCatalog = sharedCatalog
        self.privateTabs = privateSet
        self.catalog = agentTabs + resources.map(\.tabRef)

        let sharedOrdered = layout?.ordered(sharedCatalog) ?? sharedCatalog
        let ordered = sharedOrdered + privateResourceList
        let manualGroups = layout?.reconciled(with: sharedCatalog).groups ?? [:]
        self.entries = RoomTabEntry.grouped(
            ordered,
            preserveGroupPositions: layout?.ordersGroups == true
        ) { tab in
            if let group = manualGroups[tab] {
                return .manual(group)
            }
            return tab.resourceKind.map(RoomTabGroup.resource)
        }
    }

    public enum NavigationDestination: Equatable, Sendable {
        case tab(WorkspaceRoomTabID)
        case sourceAgent(AgentID)
    }

    public func isPrivate(_ tab: WorkspaceRoomTabID) -> Bool {
        privateTabs.contains(tab)
    }

    /// Resolves the next or previous tab when swiping or stepping from a unified Room tab.
    /// Cycles within an automatic resource group first, returns `.sourceAgent` at the group
    /// boundary when the origin Agent is online, and otherwise falls back to the adjacent
    /// displayed entry along the strip.
    public func adjacentNavigation(
        from current: WorkspaceRoomTabID,
        direction: Int,
        liveAgentIDs: Set<AgentID>,
        resourcesByID: [WorkspaceRoomResourceTabID: WorkspaceRoomResourceEntry],
        wraps: Bool = false
    ) -> NavigationDestination? {
        guard direction == -1 || direction == 1 else { return nil }
        if
            case let .group(.resource, members)? = entries.first(where: { $0.tabs.contains(current) }),
            let index = members.firstIndex(of: current) {
            let next = index + direction
            if members.indices.contains(next) {
                return .tab(members[next])
            }
            if
                case let .resource(ref) = current,
                let sourceAgentID = resourcesByID[ref]?.sourceAgentID,
                liveAgentIDs.contains(sourceAgentID) {
                return .sourceAgent(sourceAgentID)
            }
        }
        let flat = entries.flatMap(\.tabs)
        guard flat.count > 1, let flatIndex = flat.firstIndex(of: current) else { return nil }
        let targetIndex = flatIndex + direction
        if flat.indices.contains(targetIndex) {
            return .tab(flat[targetIndex])
        }
        guard wraps else { return nil }
        return .tab(flat[(targetIndex + flat.count) % flat.count])
    }

    public func mergeTargets(
        for entry: RoomTabEntry<WorkspaceRoomTabID>,
        selected: WorkspaceRoomTabID?,
        lastSelected: WorkspaceRoomTabID?
    ) -> [WorkspaceRoomTabID] {
        RoomTabEntry.mergeTargets(for: entry, selected: selected, lastSelected: lastSelected)
    }

    /// Resolves a target tab (which may belong to a private-only entry or mixed resource group)
    /// to the nearest shareable target in `entries` so private IDs never enter `WorkspaceRoomTabLayout`.
    private func sharedTarget(from target: WorkspaceRoomTabID?, excluding moving: Set<WorkspaceRoomTabID>) -> WorkspaceRoomTabID? {
        guard let target else { return nil }
        if !privateTabs.contains(target) {
            return target
        }
        guard let entryIndex = entries.firstIndex(where: { $0.tabs.contains(target) }) else {
            return nil
        }
        for entry in entries[entryIndex...] {
            if let candidate = entry.tabs.first(where: { !privateTabs.contains($0) && !moving.contains($0) }) {
                return candidate
            }
        }
        return nil
    }

    private func sharedAnchor(from anchor: WorkspaceRoomTabID?, excluding moving: Set<WorkspaceRoomTabID>) -> WorkspaceRoomTabID? {
        guard let anchor else { return nil }
        if !privateTabs.contains(anchor) {
            return anchor
        }
        guard let entryIndex = entries.firstIndex(where: { $0.tabs.contains(anchor) }) else {
            return nil
        }
        for entry in entries[...entryIndex].reversed() {
            if let candidate = entry.tabs.last(where: { !privateTabs.contains($0) && !moving.contains($0) }) {
                return candidate
            }
        }
        return nil
    }

    public func applying(
        _ edit: WorkspaceRoomTabLayout.Edit,
        to current: WorkspaceRoomTabLayout?
    ) -> WorkspaceRoomTabLayout? {
        try? applyingOrThrowing(edit, to: current)
    }

    /// Applies a layout edit strictly against `sharedCatalog`, rejecting edits that attempt to
    /// persist device-local private tab IDs into cross-device Room layouts or reference stale tabs.
    public func applyingOrThrowing(
        _ edit: WorkspaceRoomTabLayout.Edit,
        to current: WorkspaceRoomTabLayout?
    ) throws -> WorkspaceRoomTabLayout {
        let sanitized: WorkspaceRoomTabLayout.Edit
        switch edit {
        case let .moveGroup(sources, target, groupID, resourceKind):
            let sharedSources = sources.filter { !privateTabs.contains($0) }
            guard !sharedSources.isEmpty else {
                throw WorkspaceRoomError(
                    code: .invalidInput,
                    message: "Device-local tabs cannot be synced across devices.",
                    isBeforeSend: true
                )
            }
            let movingSet = Set(sharedSources)
            sanitized = .moveGroup(
                sharedSources,
                before: sharedTarget(from: target, excluding: movingSet),
                groupID: groupID,
                resourceKind: resourceKind
            )
        case let .group(source, targets):
            guard !privateTabs.contains(source), !targets.contains(where: privateTabs.contains) else {
                throw WorkspaceRoomError(
                    code: .invalidInput,
                    message: "Device-local tabs cannot be added to synced Room groups.",
                    isBeforeSend: true
                )
            }
            sanitized = edit
        case let .move(source, target, groupMembership):
            guard !privateTabs.contains(source) else {
                throw WorkspaceRoomError(
                    code: .invalidInput,
                    message: "Device-local tabs cannot be synced across devices.",
                    isBeforeSend: true
                )
            }
            sanitized = .move(
                source,
                before: sharedTarget(from: target, excluding: [source]),
                groupMembership: groupMembership
            )
        case let .moveToEnd(source, after: anchor, groupMembership):
            guard !privateTabs.contains(source) else {
                throw WorkspaceRoomError(
                    code: .invalidInput,
                    message: "Device-local tabs cannot be synced across devices.",
                    isBeforeSend: true
                )
            }
            sanitized = .moveToEnd(
                source,
                after: sharedAnchor(from: anchor, excluding: [source]),
                groupMembership: groupMembership
            )
        case let .ungroup(source):
            guard !privateTabs.contains(source) else {
                throw WorkspaceRoomError(
                    code: .invalidInput,
                    message: "Device-local tabs are not part of a synced Room group.",
                    isBeforeSend: true
                )
            }
            sanitized = edit
        }

        var next = current ?? WorkspaceRoomTabLayout()
        guard next.apply(sanitized, catalog: sharedCatalog) else {
            throw WorkspaceRoomError(
                code: .conflict,
                message: "The Room tabs changed before this edit could be saved. Refresh and try again.",
                isBeforeSend: true
            )
        }
        return next
    }
}
