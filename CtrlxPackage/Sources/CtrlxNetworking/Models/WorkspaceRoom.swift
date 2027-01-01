import Foundation

/// Wire constants and validation limits shared by Relay HTTP `/api/rooms`,
/// self-hosted Primary Host E2EE `ManageWorkspaceRooms`, and Apple clients.
public enum WorkspaceRoomWire {
    public static let version = 1
    public static let maxRoomsPerAccount = 100
    public static let maxMembersPerRoom = 128
    public static let maxTotalMembersPerAccount = 512
    public static let maxNameUTF8Bytes = 128
    public static let maxDescriptionUTF8Bytes = 256
    public static let maxEmojiUTF8Bytes = 32
    public static let maxColorUTF8Bytes = 32
    public static let maxEncodedBytes = 256 * 1_024

    public static func validateName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room name cannot be empty.")
        }
        guard
            trimmed.utf8.count <= maxNameUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room name is too long or contains invalid control characters.")
        }
        return trimmed
    }

    public static func validateOptionalDescription(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard
            trimmed.utf8.count <= maxDescriptionUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room description is too long or contains invalid control characters.")
        }
        return trimmed
    }

    public static func validateOptionalEmoji(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard
            trimmed.utf8.count <= maxEmojiUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room emoji is too long or invalid.")
        }
        return trimmed
    }

    public static func validateOptionalColor(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard
            trimmed.utf8.count <= maxColorUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room color is too long or invalid.")
        }
        return trimmed
    }
}

public enum WorkspaceRoomErrorCode: String, Codable, Equatable, Sendable {
    case conflict
    case notFound
    case invalidInput
    case limitExceeded
    case unsupported
    case unauthorized
    case offline
    case unavailable
}

public struct WorkspaceRoomError: Error, LocalizedError, Codable, Equatable, Sendable {
    public let code: WorkspaceRoomErrorCode
    public let message: String
    /// Local-only marker set when a client pre-flight check rejected a mutation before
    /// transmitting any RPC to Relay or a Primary Host. Excluded from wire coding.
    public let isBeforeSend: Bool

    private enum CodingKeys: String, CodingKey {
        case code
        case message
    }

    public init(code: WorkspaceRoomErrorCode, message: String, isBeforeSend: Bool = false) {
        self.code = code
        self.message = message
        self.isBeforeSend = isBeforeSend
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try container.decode(WorkspaceRoomErrorCode.self, forKey: .code)
        self.message = try container.decode(String.self, forKey: .message)
        self.isBeforeSend = false
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.code == rhs.code && lhs.message == rhs.message
    }

    public var errorDescription: String? {
        message
    }
}

/// Logical membership binding one durable Agent pane `(hostID, paneID)` into a unified Room.
/// Each `(hostID, paneID)` belongs to at most one Room within an account/store.
public struct WorkspaceRoomMember: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let hostID: UUID
    public let paneID: UUID
    public var sortOrder: Int
    public let addedAt: Date

    public var agentID: AgentID {
        AgentID(hostID: hostID, paneID: paneID)
    }

    public var id: AgentID {
        agentID
    }

    public init(
        hostID: UUID,
        paneID: UUID,
        sortOrder: Int = 0,
        addedAt: Date = Date()
    ) {
        self.hostID = hostID
        self.paneID = paneID
        self.sortOrder = sortOrder
        self.addedAt = addedAt
    }
}

/// Initial member seed passed to `CreateWorkspaceRoomRequest` for atomic Room
/// creation or unassigned-session promotion.
public struct WorkspaceRoomInitialMember: Codable, Equatable, Hashable, Sendable {
    public let hostID: UUID
    public let paneID: UUID
    public let sortOrder: Int?
    /// Per-member override for reassigning an Agent that already belongs to another Room.
    /// When `nil`, falls back to `CreateWorkspaceRoomRequest.allowReassignExistingMembers`.
    /// Promotion passes `false` for existing unassigned session panes and `true` only for
    /// an explicitly dragged member so concurrently claimed panes are never stolen.
    public let allowReassign: Bool?

    public var agentID: AgentID {
        AgentID(hostID: hostID, paneID: paneID)
    }

    public init(hostID: UUID, paneID: UUID, sortOrder: Int? = nil, allowReassign: Bool? = nil) {
        self.hostID = hostID
        self.paneID = paneID
        self.sortOrder = sortOrder
        self.allowReassign = allowReassign
    }
}

/// Stable cross-Host identity for a resource tab inside a unified Room layout.
/// Contains only structural identifiers (never URLs, file paths, or titles).
public struct WorkspaceRoomResourceTabID: Codable, Equatable, Hashable, Sendable {
    public let hostID: UUID
    public let sessionID: UUID
    public let kind: ResourceTabKind
    public let tabID: UUID

    public init(hostID: UUID, sessionID: UUID, kind: ResourceTabKind, tabID: UUID) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.kind = kind
        self.tabID = tabID
    }
}

/// Stable cross-Host tab identity for a unified `WorkspaceRoom` layout.
public enum WorkspaceRoomTabID: Codable, Equatable, Hashable, Sendable {
    case agent(AgentID)
    case resource(WorkspaceRoomResourceTabID)

    public var agentID: AgentID? {
        if case let .agent(id) = self {
            return id
        }
        return nil
    }

    public var resourceID: WorkspaceRoomResourceTabID? {
        if case let .resource(ref) = self {
            return ref
        }
        return nil
    }

    public var resourceKind: ResourceTabKind? {
        resourceID?.kind
    }
}

/// Synced cross-Host tab order and manual group membership for a unified `WorkspaceRoom`.
/// Only structural IDs and group relationships are stored — never URLs, file paths, or titles.
public struct WorkspaceRoomTabLayout: Codable, Equatable, Hashable, Sendable {
    public static let maxOrderItems = 512
    public static let maxEncodedBytes = 64 * 1_024

    public enum GroupMembership: String, Codable, Sendable {
        case keep
        case leave
    }

    public enum Edit: Equatable, Sendable {
        case moveGroup([WorkspaceRoomTabID], before: WorkspaceRoomTabID?, groupID: UUID? = nil, resourceKind: ResourceTabKind? = nil)
        case move(WorkspaceRoomTabID, before: WorkspaceRoomTabID?, groupMembership: GroupMembership? = nil)
        case moveToEnd(WorkspaceRoomTabID, after: WorkspaceRoomTabID?, groupMembership: GroupMembership? = nil)
        case group(WorkspaceRoomTabID, with: [WorkspaceRoomTabID])
        case ungroup(WorkspaceRoomTabID)
    }

    public private(set) var order: [WorkspaceRoomTabID]
    public private(set) var groups: [WorkspaceRoomTabID: UUID]
    public private(set) var ordersGroups: Bool?

    public init(
        order: [WorkspaceRoomTabID] = [],
        groups: [WorkspaceRoomTabID: UUID] = [:],
        ordersGroups: Bool? = nil
    ) {
        self.order = order
        self.groups = Self.validGroups(groups)
        self.ordersGroups = ordersGroups
    }

    public var isEmpty: Bool {
        order.isEmpty && groups.isEmpty && ordersGroups != true
    }

    public func validated() throws -> Self {
        var seen: Set<WorkspaceRoomTabID> = []
        let dedupedOrder = order.filter { seen.insert($0).inserted }
        guard dedupedOrder.count <= Self.maxOrderItems else {
            throw WorkspaceRoomError(
                code: .limitExceeded,
                message: "Room tab layout exceeds the maximum of \(Self.maxOrderItems) tabs."
            )
        }
        guard groups.count <= Self.maxOrderItems else {
            throw WorkspaceRoomError(
                code: .limitExceeded,
                message: "Room tab layout exceeds the maximum group membership size."
            )
        }
        let cleanedGroups = Self.validGroups(groups)
        let normalized = Self(order: dedupedOrder, groups: cleanedGroups, ordersGroups: ordersGroups == true ? true : nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(normalized)
        guard encoded.count <= Self.maxEncodedBytes else {
            throw WorkspaceRoomError(
                code: .limitExceeded,
                message: "Room tab layout exceeds the maximum encoded size."
            )
        }
        return normalized
    }

    public func ordered(_ catalog: [WorkspaceRoomTabID]) -> [WorkspaceRoomTabID] {
        let live = Set(catalog)
        var seen: Set<WorkspaceRoomTabID> = []
        return (order + catalog).filter { live.contains($0) && seen.insert($0).inserted }
    }

    public func reconciled(with catalog: [WorkspaceRoomTabID]) -> Self {
        let live = Set(catalog)
        return Self(
            order: ordered(catalog),
            groups: Self.validGroups(groups.filter { live.contains($0.key) }),
            ordersGroups: ordersGroups
        )
    }

    /// Freezes current top-level + automatic resource group visual order into `order`
    /// before the first `moveGroup` edit so untouched groups retain their positions.
    public func initializingGroupOrder(from catalog: [WorkspaceRoomTabID]) -> Self {
        guard ordersGroups != true else { return self }
        let merged = ordered(catalog)
        let validManual = Self.validGroups(groups.filter { Set(merged).contains($0.key) })
        let manualBuckets = Dictionary(grouping: merged.filter { validManual[$0] != nil }, by: { validManual[$0]! })
        let autoBuckets = Dictionary(grouping: merged.filter { validManual[$0] == nil && $0.resourceKind != nil }, by: { $0.resourceKind! })
        var seenManual: Set<UUID> = []
        var topLevel: [WorkspaceRoomTabID] = []
        for tab in merged {
            if let group = validManual[tab] {
                if seenManual.insert(group).inserted {
                    topLevel.append(contentsOf: manualBuckets[group] ?? [tab])
                }
            } else if tab.resourceKind == nil {
                topLevel.append(tab)
            }
        }
        let autoOrdered = ResourceTabKind.canonicalGroupOrder.flatMap { autoBuckets[$0] ?? [] }
        return Self(order: topLevel + autoOrdered, groups: validManual, ordersGroups: ordersGroups)
    }

    /// Applies one structural edit against the current live `catalog` while preserving
    /// unseen/offline Host entries in their original slots and preserving cross-Host manual
    /// groups that are not currently visible as multi-member groups in `catalog`.
    @discardableResult
    public mutating func apply(_ edit: Edit, catalog: [WorkspaceRoomTabID]) -> Bool {
        let live = Set(catalog)
        var next = ordered(catalog)
        var membership = Self.validGroups(groups)
        // Match display semantics: a manual group is active in the live strip only when at
        // least 2 of its members are present in `catalog`. A lone online member whose peer
        // is offline is shown in its automatic resource group and must validate consistently.
        let liveGroups = Self.validGroups(membership.filter { live.contains($0.key) })

        switch edit {
        case let .moveGroup(sources, target, groupID, resourceKind):
            let moving = Set(sources)
            guard
                !moving.isEmpty, moving.count == sources.count, moving.isSubset(of: live),
                target.map({ live.contains($0) && !moving.contains($0) }) ?? true else { return false }
            if ordersGroups != true {
                let seeded = Self(order: next, groups: liveGroups, ordersGroups: ordersGroups)
                    .initializingGroupOrder(from: catalog)
                next = seeded.order
            }
            let inferredKind = groupID == nil && liveGroups[sources[0]] == nil ? sources[0].resourceKind : nil
            if let kind = resourceKind ?? inferredKind {
                guard
                    groupID == nil,
                    Set(catalog.filter { $0.resourceKind == kind && liveGroups[$0] == nil }) == moving else {
                    return false
                }
            } else if let group = groupID ?? sources.lazy.compactMap({ liveGroups[$0] }).first {
                guard Set(catalog.filter { liveGroups[$0] == group }) == moving else { return false }
            }
            let members = next.filter(moving.contains)
            next.removeAll(where: moving.contains)
            let anchor = target.flatMap { target -> WorkspaceRoomTabID? in
                if let group = liveGroups[target] {
                    return next.first { liveGroups[$0] == group }
                }
                if let kind = target.resourceKind {
                    return next.first { liveGroups[$0] == nil && $0.resourceKind == kind }
                }
                return target
            }
            next.insert(contentsOf: members, at: anchor.flatMap { next.firstIndex(of: $0) } ?? next.endIndex)
            ordersGroups = true
        case let .move(source, target, groupMembership):
            guard
                live.contains(source), target != source,
                target.map(live.contains) ?? true else { return false }
            let sameAutomaticGroup = liveGroups[source] == nil
                && source.resourceKind != nil
                && target.map { liveGroups[$0] == nil && $0.resourceKind == source.resourceKind } == true
            let sameManualGroup = groupMembership != .leave
                && liveGroups[source] != nil
                && target.flatMap { liveGroups[$0] } == liveGroups[source]
            if sameAutomaticGroup, let kind = source.resourceKind, let pivot = target {
                let members = Set(next.filter { liveGroups[$0] == nil && $0.resourceKind == kind })
                next = Self.reorderingWithinGroup(next, members: members, moving: source, relativeTo: pivot, after: false)
            } else if sameManualGroup, let group = liveGroups[source], let pivot = target {
                let members = Set(next.filter { liveGroups[$0] == group })
                next = Self.reorderingWithinGroup(next, members: members, moving: source, relativeTo: pivot, after: false)
            } else {
                let crossesAutomaticGroup: Bool = {
                    if let target {
                        guard let targetKind = target.resourceKind, liveGroups[target] == nil else {
                            return false
                        }
                        if ordersGroups == true { return true }
                        let presentAutoKinds = Set(next.compactMap {
                            $0 != source && liveGroups[$0] == nil ? $0.resourceKind : nil
                        })
                        let firstAutoKind = ResourceTabKind.canonicalGroupOrder.first(where: presentAutoKinds.contains)
                        return targetKind != firstAutoKind
                    }
                    return next.contains { $0 != source && $0.resourceKind != nil && liveGroups[$0] == nil }
                }()
                if ordersGroups != true {
                    next = Self(order: next, groups: liveGroups, ordersGroups: ordersGroups)
                        .initializingGroupOrder(from: catalog)
                        .order
                }
                guard let index = next.firstIndex(of: source) else { return false }
                next.remove(at: index)
                next.insert(source, at: target.flatMap { next.firstIndex(of: $0) } ?? next.endIndex)
                if crossesAutomaticGroup {
                    ordersGroups = true
                }
                if groupMembership == .leave {
                    if liveGroups[source] != nil {
                        membership.removeValue(forKey: source)
                    }
                } else if groupMembership == nil, liveGroups[source] != nil, liveGroups[source] != target.flatMap({ liveGroups[$0] }) {
                    membership.removeValue(forKey: source)
                }
            }
        case let .moveToEnd(source, after: anchor, groupMembership):
            guard live.contains(source), anchor != source, anchor.map(live.contains) ?? true else { return false }
            let sameAutomaticGroup = liveGroups[source] == nil
                && source.resourceKind != nil
                && anchor.map { liveGroups[$0] == nil && $0.resourceKind == source.resourceKind } == true
            let sameManualGroup = groupMembership == .keep
                && liveGroups[source] != nil
                && anchor.flatMap { liveGroups[$0] } == liveGroups[source]
            if sameAutomaticGroup, let kind = source.resourceKind, let pivot = anchor {
                let members = Set(next.filter { liveGroups[$0] == nil && $0.resourceKind == kind })
                next = Self.reorderingWithinGroup(next, members: members, moving: source, relativeTo: pivot, after: true)
            } else if sameManualGroup, let group = liveGroups[source], let pivot = anchor {
                let members = Set(next.filter { liveGroups[$0] == group })
                next = Self.reorderingWithinGroup(next, members: members, moving: source, relativeTo: pivot, after: true)
            } else {
                let crossesAutomaticGroup = anchor.map { $0.resourceKind != nil && liveGroups[$0] == nil }
                    ?? next.contains { $0 != source && $0.resourceKind != nil && liveGroups[$0] == nil }
                if ordersGroups != true {
                    next = Self(order: next, groups: liveGroups, ordersGroups: ordersGroups)
                        .initializingGroupOrder(from: catalog)
                        .order
                }
                next.removeAll { $0 == source }
                let index = anchor.flatMap { next.firstIndex(of: $0) }.map { $0 + 1 } ?? next.endIndex
                next.insert(source, at: index)
                if crossesAutomaticGroup {
                    ordersGroups = true
                }
                if groupMembership != .keep, liveGroups[source] != nil {
                    membership.removeValue(forKey: source)
                }
            }
        case let .group(source, targets):
            guard
                live.contains(source), let target = targets.first, !targets.contains(source),
                targets.allSatisfy(live.contains) else { return false }
            let group = liveGroups[target] ?? UUID()
            for tab in targets + [source] {
                membership[tab] = group
            }
            next.removeAll { $0 == source }
            if let destination = next.lastIndex(where: { membership[$0] == group }) {
                next.insert(source, at: destination + 1)
            }
        case let .ungroup(source):
            guard live.contains(source), let group = liveGroups[source] else { return false }
            membership = membership.filter { $0.value != group }
        }

        order = Self.mergingLiveOrder(next, into: order, live: live)
        groups = Self.validGroups(membership)
        return true
    }

    /// Reorders `source` relative to `pivot` strictly among the slots already occupied
    /// by `members`, preserving every non-member tab's position and the group's capsule anchor.
    private static func reorderingWithinGroup(
        _ next: [WorkspaceRoomTabID],
        members: Set<WorkspaceRoomTabID>,
        moving source: WorkspaceRoomTabID,
        relativeTo pivot: WorkspaceRoomTabID,
        after: Bool
    ) -> [WorkspaceRoomTabID] {
        var groupOrder = next.filter(members.contains)
        groupOrder.removeAll { $0 == source }
        guard let pivotIndex = groupOrder.firstIndex(of: pivot) else { return next }
        groupOrder.insert(source, at: after ? pivotIndex + 1 : pivotIndex)
        var replacement = groupOrder.makeIterator()
        return next.map { members.contains($0) ? (replacement.next() ?? $0) : $0 }
    }

    /// Replaces only the slots occupied by `live` tabs in `previous`, preserving unseen/offline
    /// tabs in their original slots and appending newly discovered live tabs in order.
    private static func mergingLiveOrder(
        _ next: [WorkspaceRoomTabID],
        into previous: [WorkspaceRoomTabID],
        live: Set<WorkspaceRoomTabID>
    ) -> [WorkspaceRoomTabID] {
        var liveIterator = next.makeIterator()
        var seen: Set<WorkspaceRoomTabID> = []
        var merged: [WorkspaceRoomTabID] = []
        for item in previous {
            if live.contains(item) {
                while let replacement = liveIterator.next() {
                    if seen.insert(replacement).inserted {
                        merged.append(replacement)
                        break
                    }
                }
            } else if seen.insert(item).inserted {
                merged.append(item)
            }
        }
        while let remaining = liveIterator.next() {
            if seen.insert(remaining).inserted {
                merged.append(remaining)
            }
        }
        return merged
    }

    private static func validGroups(_ membership: [WorkspaceRoomTabID: UUID]) -> [WorkspaceRoomTabID: UUID] {
        let counts = Dictionary(grouping: membership.values, by: { $0 })
        return membership.filter { (counts[$0.value]?.count ?? 0) > 1 }
    }
}

/// Account-scoped (or self-hosted Primary Host-scoped) unified top-level Room workspace
/// aggregating Agents across one or multiple Hosts. Distinct from physical tmux `sessionID`
/// (except when an unassigned session is promoted in place so its existing `RoomNotes` remain attached).
public struct WorkspaceRoom: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var description: String?
    public var emoji: String?
    public var color: String?
    public var isPinned: Bool
    /// Host that durably stores `RoomNotes` for this Room (`AgentNotesStore`).
    /// Starts `nil` for newly created empty Rooms, is fixed on first Notes write under
    /// `expectedRevision`, and never switches silently once set.
    public var notesHostID: UUID?
    public var sortOrder: Int
    public var revision: Int
    public let createdAt: Date
    public var updatedAt: Date
    public var members: [WorkspaceRoomMember]
    /// Synced cross-Host tab ordering and manual group membership for this Room.
    public var tabLayout: WorkspaceRoomTabLayout?

    public init(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool = false,
        notesHostID: UUID? = nil,
        sortOrder: Int = 0,
        revision: Int = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        members: [WorkspaceRoomMember] = [],
        tabLayout: WorkspaceRoomTabLayout? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.emoji = emoji
        self.color = color
        self.isPinned = isPinned
        self.notesHostID = notesHostID
        self.sortOrder = sortOrder
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.members = members
        self.tabLayout = tabLayout
    }

    public func contains(agentID: AgentID) -> Bool {
        members.contains { $0.agentID == agentID }
    }

    public func contains(hostID: UUID, paneID: UUID) -> Bool {
        members.contains { $0.hostID == hostID && $0.paneID == paneID }
    }
}

/// Complete authoritative Room list + members for an account (or Primary Host store).
public struct WorkspaceRoomsSnapshot: Codable, Equatable, Sendable {
    public let accountID: String?
    public let revision: Int
    public let rooms: [WorkspaceRoom]
    /// Additive capability advertised by Relay / Primary Host services that persist `WorkspaceRoom.tabLayout`.
    /// Older services omit this field (`nil`), allowing clients to distinguish unsupported sync cleanly.
    public let supportsTabLayout: Bool?

    public init(
        accountID: String? = nil,
        revision: Int = 0,
        rooms: [WorkspaceRoom] = [],
        supportsTabLayout: Bool? = nil
    ) {
        self.accountID = accountID
        self.revision = revision
        self.rooms = rooms
        self.supportsTabLayout = supportsTabLayout
    }

    public func room(containing agentID: AgentID) -> WorkspaceRoom? {
        rooms.first { $0.contains(agentID: agentID) }
    }

    public func room(id: UUID) -> WorkspaceRoom? {
        rooms.first { $0.id == id }
    }

    public var claimedAgentIDs: Set<AgentID> {
        Set(rooms.flatMap { $0.members.map(\.agentID) })
    }
}

/// Lightweight free control-plane hint pushed over Relay WebSocket to connected
/// devices under the same account when Room metadata changes. Contains zero
/// workspace/terminal/business payload.
public struct WorkspaceRoomsChangeNotification: Codable, Equatable, Sendable {
    public let revision: Int

    public init(revision: Int) {
        self.revision = revision
    }
}

// MARK: - API / RPC Payloads

public struct CreateWorkspaceRoomRequest: Codable, Equatable, Sendable {
    public let id: UUID?
    public let name: String
    public let description: String?
    public let emoji: String?
    public let color: String?
    public let isPinned: Bool?
    public let notesHostID: UUID?
    public let sortOrder: Int?
    /// Optional members bound atomically during creation/promotion in one transaction.
    public let initialMembers: [WorkspaceRoomInitialMember]?
    /// When false (default), any initial member already owned by another Room fails with `.conflict`.
    /// When true, already-owned initial members are atomically moved into the newly created Room.
    public let allowReassignExistingMembers: Bool?
    public let tabLayout: WorkspaceRoomTabLayout?

    public init(
        id: UUID? = nil,
        name: String,
        description: String? = nil,
        emoji: String? = nil,
        color: String? = nil,
        isPinned: Bool? = nil,
        notesHostID: UUID? = nil,
        sortOrder: Int? = nil,
        initialMembers: [WorkspaceRoomInitialMember]? = nil,
        allowReassignExistingMembers: Bool? = nil,
        tabLayout: WorkspaceRoomTabLayout? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.emoji = emoji
        self.color = color
        self.isPinned = isPinned
        self.notesHostID = notesHostID
        self.sortOrder = sortOrder
        self.initialMembers = initialMembers
        self.allowReassignExistingMembers = allowReassignExistingMembers
        self.tabLayout = tabLayout
    }
}

public struct UpdateWorkspaceRoomRequest: Codable, Equatable, Sendable {
    public let name: String?
    public let description: String?
    public let clearDescription: Bool?
    public let emoji: String?
    public let clearEmoji: Bool?
    public let color: String?
    public let clearColor: Bool?
    public let isPinned: Bool?
    /// First-write-only Notes storage Host selection. Succeeds only when the Room's
    /// current `notesHostID` is `nil` (or already equals this value) and `expectedRevision` matches.
    public let notesHostID: UUID?
    public let sortOrder: Int?
    /// Optional cross-Host tab layout replacement. Omitting (`nil` with `clearTabLayout != true`)
    /// preserves any existing saved layout so older clients updating metadata never wipe it.
    public let tabLayout: WorkspaceRoomTabLayout?
    public let clearTabLayout: Bool?
    public let expectedRevision: Int

    public init(
        name: String? = nil,
        description: String? = nil,
        clearDescription: Bool? = nil,
        emoji: String? = nil,
        clearEmoji: Bool? = nil,
        color: String? = nil,
        clearColor: Bool? = nil,
        isPinned: Bool? = nil,
        notesHostID: UUID? = nil,
        sortOrder: Int? = nil,
        tabLayout: WorkspaceRoomTabLayout? = nil,
        clearTabLayout: Bool? = nil,
        expectedRevision: Int
    ) {
        self.name = name
        self.description = description
        self.clearDescription = clearDescription
        self.emoji = emoji
        self.clearEmoji = clearEmoji
        self.color = color
        self.clearColor = clearColor
        self.isPinned = isPinned
        self.notesHostID = notesHostID
        self.sortOrder = sortOrder
        self.tabLayout = tabLayout
        self.clearTabLayout = clearTabLayout
        self.expectedRevision = expectedRevision
    }
}

/// Atomically assigns, moves, or unassigns `(hostID, paneID)` in one transaction.
/// When `hasExpectedSourceRoom` is true, the transaction verifies that the member's
/// current Room matches `expectedSourceRoomID` (and optional revisions) before mutating.
public struct AssignWorkspaceRoomMemberRequest: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let paneID: UUID
    /// `nil` removes the member from any Room (returns to Unassigned; never kills the Agent).
    public let targetRoomID: UUID?
    public let expectedSourceRoomID: UUID?
    public let hasExpectedSourceRoom: Bool
    public let expectedSourceRevision: Int?
    public let expectedTargetRevision: Int?
    public let sortOrder: Int?

    public init(
        hostID: UUID,
        paneID: UUID,
        targetRoomID: UUID?,
        expectedSourceRoomID: UUID? = nil,
        hasExpectedSourceRoom: Bool = false,
        expectedSourceRevision: Int? = nil,
        expectedTargetRevision: Int? = nil,
        sortOrder: Int? = nil
    ) {
        self.hostID = hostID
        self.paneID = paneID
        self.targetRoomID = targetRoomID
        self.expectedSourceRoomID = expectedSourceRoomID
        self.hasExpectedSourceRoom = hasExpectedSourceRoom
        self.expectedSourceRevision = expectedSourceRevision
        self.expectedTargetRevision = expectedTargetRevision
        self.sortOrder = sortOrder
    }
}

public struct ReorderWorkspaceRoomsRequest: Codable, Equatable, Sendable {
    public let orderedRoomIDs: [UUID]
    public let expectedSnapshotRevision: Int?

    public init(
        orderedRoomIDs: [UUID],
        expectedSnapshotRevision: Int? = nil
    ) {
        self.orderedRoomIDs = orderedRoomIDs
        self.expectedSnapshotRevision = expectedSnapshotRevision
    }
}

public struct WorkspaceRoomsResponse: Codable, Equatable, Sendable {
    public let hostID: UUID?
    public let snapshot: WorkspaceRoomsSnapshot
    public let room: WorkspaceRoom?
    public let error: WorkspaceRoomError?

    public init(
        hostID: UUID? = nil,
        snapshot: WorkspaceRoomsSnapshot = .init(),
        room: WorkspaceRoom? = nil,
        error: WorkspaceRoomError? = nil
    ) {
        self.hostID = hostID
        self.snapshot = snapshot
        self.room = room
        self.error = error
    }
}

/// E2EE command used in self-hosted `open` Relay mode (or local Host storage)
/// so paired devices manage unified Rooms through a designated Primary Mac Host.
public struct ManageWorkspaceRooms: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case list
        case create(CreateWorkspaceRoomRequest)
        case update(roomID: UUID, UpdateWorkspaceRoomRequest)
        case delete(roomID: UUID, expectedRevision: Int?)
        case assignMember(AssignWorkspaceRoomMemberRequest)
        case reorder(ReorderWorkspaceRoomsRequest)

        public var isMutation: Bool {
            switch self {
            case .list:
                false
            case .create,
                 .update,
                 .delete,
                 .assignMember,
                 .reorder:
                true
            }
        }
    }

    public let version: Int
    public let expectedHostID: UUID?
    public let operation: Operation

    public init(
        _ operation: Operation,
        expectedHostID: UUID? = nil,
        version: Int = WorkspaceRoomWire.version
    ) {
        self.version = version
        self.expectedHostID = expectedHostID
        self.operation = operation
    }

    public var commandType: CommandType {
        .manageWorkspaceRooms(self)
    }
}
