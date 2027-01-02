import CtrlxNetworking
import Foundation

/// Host-local durable Room store used in self-hosted `open` Relay mode (where a
/// designated Primary Mac Host owns unified Rooms and paired devices read/mutate them via
/// E2EE `ManageWorkspaceRooms`) and for standalone local Mac usage.
package actor HostWorkspaceRoomStore {
    private let fileURL: URL
    package nonisolated let hostID: UUID
    private var snapshot: WorkspaceRoomsSnapshot
    private var hasLoaded = false

    package init(fileURL: URL, hostID: UUID) {
        self.fileURL = fileURL
        self.hostID = hostID
        self.snapshot = WorkspaceRoomsSnapshot(accountID: nil, revision: 0, rooms: [], supportsTabLayout: true)
    }

    package func currentRevision() throws -> Int {
        try ensureLoaded()
        return snapshot.revision
    }

    package func currentSnapshot() throws -> WorkspaceRoomsSnapshot {
        try ensureLoaded()
        return snapshot
    }

    package func handle(_ request: ManageWorkspaceRooms, now: Date = Date()) throws -> WorkspaceRoomsResponse {
        guard request.version == WorkspaceRoomWire.version else {
            return WorkspaceRoomsResponse(
                hostID: hostID,
                snapshot: (try? currentSnapshot()) ?? WorkspaceRoomsSnapshot(supportsTabLayout: true),
                error: WorkspaceRoomError(code: .unsupported, message: "Update CtrlX to manage Workspace Rooms.")
            )
        }
        if let expectedHostID = request.expectedHostID, expectedHostID != hostID {
            return WorkspaceRoomsResponse(
                hostID: hostID,
                snapshot: (try? currentSnapshot()) ?? WorkspaceRoomsSnapshot(supportsTabLayout: true),
                error: WorkspaceRoomError(code: .conflict, message: "The Primary Room Host identity changed. Reload before retrying.")
            )
        }
        try ensureLoaded()
        do {
            switch request.operation {
            case .list:
                return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot)
            case let .create(payload):
                return try create(payload, now: now)
            case let .update(roomID, payload):
                return try update(id: roomID, payload, now: now)
            case let .delete(roomID, expectedRevision):
                return try delete(id: roomID, expectedRevision: expectedRevision)
            case let .assignMember(payload):
                return try assignMember(payload, now: now)
            case let .reorder(payload):
                return try reorder(payload, now: now)
            }
        } catch let error as WorkspaceRoomError {
            return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot, error: error)
        }
    }

    private func create(_ request: CreateWorkspaceRoomRequest, now: Date) throws -> WorkspaceRoomsResponse {
        let name = try WorkspaceRoomWire.validateName(request.name)
        let description = try WorkspaceRoomWire.validateOptionalDescription(request.description)
        let emoji = try WorkspaceRoomWire.validateOptionalEmoji(request.emoji)
        let color = try WorkspaceRoomWire.validateOptionalColor(request.color)
        let validatedTabLayout = try request.tabLayout?.validated()
        guard snapshot.rooms.count < WorkspaceRoomWire.maxRoomsPerAccount else {
            throw WorkspaceRoomError(
                code: .limitExceeded,
                message: "Reached the maximum of \(WorkspaceRoomWire.maxRoomsPerAccount) rooms."
            )
        }
        let id = request.id ?? UUID()
        guard !snapshot.rooms.contains(where: { $0.id == id }) else {
            throw WorkspaceRoomError(code: .conflict, message: "A room with this identifier already exists.")
        }

        var seenAgents: Set<AgentID> = []
        var dedupedMembers: [WorkspaceRoomInitialMember] = []
        for member in request.initialMembers ?? [] where seenAgents.insert(member.agentID).inserted {
            dedupedMembers.append(member)
        }
        guard dedupedMembers.count <= WorkspaceRoomWire.maxMembersPerRoom else {
            throw WorkspaceRoomError(
                code: .limitExceeded,
                message: "This room exceeds the maximum of \(WorkspaceRoomWire.maxMembersPerRoom) Agents."
            )
        }

        var rooms = snapshot.rooms
        let defaultAllowReassign = request.allowReassignExistingMembers == true
        var newlyAddedCount = 0
        var sourceIndicesToBump: Set<Int> = []
        for member in dedupedMembers {
            if let existingIndex = rooms.firstIndex(where: { $0.contains(agentID: member.agentID) }) {
                let memberAllowsReassign = member.allowReassign ?? defaultAllowReassign
                guard memberAllowsReassign else {
                    throw WorkspaceRoomError(
                        code: .conflict,
                        message: "One or more Agents already belong to another Room. Reload and try again."
                    )
                }
                sourceIndicesToBump.insert(existingIndex)
            } else {
                newlyAddedCount += 1
            }
        }
        if newlyAddedCount > 0 {
            let totalMembers = rooms.reduce(0) { $0 + $1.members.count }
            guard totalMembers + newlyAddedCount <= WorkspaceRoomWire.maxTotalMembersPerAccount else {
                throw WorkspaceRoomError(
                    code: .limitExceeded,
                    message: "Reached the maximum of \(WorkspaceRoomWire.maxTotalMembersPerAccount) assigned room Agents."
                )
            }
        }

        for sourceIndex in sourceIndicesToBump {
            rooms[sourceIndex].members.removeAll { seenAgents.contains($0.agentID) }
            rooms[sourceIndex].revision += 1
            rooms[sourceIndex].updatedAt = now
        }

        let members = dedupedMembers.enumerated().map { index, item in
            WorkspaceRoomMember(
                hostID: item.hostID,
                paneID: item.paneID,
                sortOrder: item.sortOrder ?? index,
                addedAt: now
            )
        }.sorted(by: Self.memberOrder)

        let sortOrder = request.sortOrder ?? ((rooms.map(\.sortOrder).max() ?? -1) + 1)
        let created = WorkspaceRoom(
            id: id,
            name: name,
            description: description,
            emoji: emoji,
            color: color,
            isPinned: request.isPinned == true,
            notesHostID: request.notesHostID,
            sortOrder: sortOrder,
            revision: 1,
            createdAt: now,
            updatedAt: now,
            members: members,
            tabLayout: validatedTabLayout
        )
        rooms.append(created)
        rooms.sort(by: Self.roomOrder)
        try persist(rooms: rooms)
        return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot, room: snapshot.room(id: id))
    }

    private func update(id: UUID, _ request: UpdateWorkspaceRoomRequest, now: Date) throws -> WorkspaceRoomsResponse {
        let validatedName = try request.name.map(WorkspaceRoomWire.validateName)
        let validatedDescription = try request.description.map { try WorkspaceRoomWire.validateOptionalDescription($0) }
        let validatedEmoji = try request.emoji.map { try WorkspaceRoomWire.validateOptionalEmoji($0) }
        let validatedColor = try request.color.map { try WorkspaceRoomWire.validateOptionalColor($0) }
        let validatedTabLayout = try request.tabLayout?.validated()
        var rooms = snapshot.rooms
        guard let index = rooms.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceRoomError(code: .notFound, message: "This room no longer exists.")
        }
        guard rooms[index].revision == request.expectedRevision else {
            throw WorkspaceRoomError(code: .conflict, message: "This room changed on another device. Reload and try again.")
        }
        if let requestedNotesHostID = request.notesHostID {
            if let existing = rooms[index].notesHostID, existing != requestedNotesHostID {
                throw WorkspaceRoomError(
                    code: .conflict,
                    message: "This room's Notes storage Host is already fixed."
                )
            }
            rooms[index].notesHostID = requestedNotesHostID
        }
        if let validatedName {
            rooms[index].name = validatedName
        }
        if request.clearDescription == true {
            rooms[index].description = nil
        } else if let validatedDescription {
            rooms[index].description = validatedDescription
        }
        if request.clearEmoji == true {
            rooms[index].emoji = nil
        } else if let validatedEmoji {
            rooms[index].emoji = validatedEmoji
        }
        if request.clearColor == true {
            rooms[index].color = nil
        } else if let validatedColor {
            rooms[index].color = validatedColor
        }
        if let isPinned = request.isPinned {
            rooms[index].isPinned = isPinned
        }
        if let sortOrder = request.sortOrder {
            rooms[index].sortOrder = sortOrder
        }
        if request.clearTabLayout == true {
            rooms[index].tabLayout = nil
        } else if let validatedTabLayout {
            rooms[index].tabLayout = validatedTabLayout
        }
        rooms[index].revision += 1
        rooms[index].updatedAt = now
        rooms.sort(by: Self.roomOrder)
        try persist(rooms: rooms)
        return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot, room: snapshot.room(id: id))
    }

    private func delete(id: UUID, expectedRevision: Int?) throws -> WorkspaceRoomsResponse {
        var rooms = snapshot.rooms
        guard let index = rooms.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceRoomError(code: .notFound, message: "This room no longer exists.")
        }
        if let expectedRevision, rooms[index].revision != expectedRevision {
            throw WorkspaceRoomError(code: .conflict, message: "This room changed on another device. Reload and try again.")
        }
        // Detaches members without affecting any underlying Agent process.
        rooms.remove(at: index)
        try persist(rooms: rooms)
        return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot)
    }

    private func assignMember(_ request: AssignWorkspaceRoomMemberRequest, now: Date) throws -> WorkspaceRoomsResponse {
        var rooms = snapshot.rooms
        let agentID = AgentID(hostID: request.hostID, paneID: request.paneID)
        let sourceIndex = rooms.firstIndex { $0.contains(agentID: agentID) }
        let currentSourceID = sourceIndex.map { rooms[$0].id }

        if request.hasExpectedSourceRoom {
            guard currentSourceID == request.expectedSourceRoomID else {
                throw WorkspaceRoomError(
                    code: .conflict,
                    message: "This Agent's room assignment changed on another device. Reload and try again."
                )
            }
        }
        if let sourceIndex, let expectedSourceRevision = request.expectedSourceRevision {
            guard rooms[sourceIndex].revision == expectedSourceRevision else {
                throw WorkspaceRoomError(
                    code: .conflict,
                    message: "The source room changed on another device. Reload and try again."
                )
            }
        }

        if let targetID = request.targetRoomID {
            guard let targetIndex = rooms.firstIndex(where: { $0.id == targetID }) else {
                throw WorkspaceRoomError(code: .notFound, message: "The destination room no longer exists.")
            }
            if let expectedTargetRevision = request.expectedTargetRevision {
                guard rooms[targetIndex].revision == expectedTargetRevision else {
                    throw WorkspaceRoomError(
                        code: .conflict,
                        message: "The destination room changed on another device. Reload and try again."
                    )
                }
            }
            if sourceIndex != targetIndex {
                guard rooms[targetIndex].members.count < WorkspaceRoomWire.maxMembersPerRoom else {
                    throw WorkspaceRoomError(
                        code: .limitExceeded,
                        message: "This room has reached the maximum of \(WorkspaceRoomWire.maxMembersPerRoom) Agents."
                    )
                }
                if sourceIndex == nil {
                    let totalMembers = rooms.reduce(0) { $0 + $1.members.count }
                    guard totalMembers < WorkspaceRoomWire.maxTotalMembersPerAccount else {
                        throw WorkspaceRoomError(
                            code: .limitExceeded,
                            message: "Reached the maximum of \(WorkspaceRoomWire.maxTotalMembersPerAccount) assigned room Agents."
                        )
                    }
                }
            }

            let existingOrder = sourceIndex.flatMap { idx in
                rooms[idx].members.first(where: { $0.agentID == agentID })?.sortOrder
            }
            if let sourceIndex, sourceIndex != targetIndex {
                rooms[sourceIndex].members.removeAll { $0.agentID == agentID }
                rooms[sourceIndex].revision += 1
                rooms[sourceIndex].updatedAt = now
            }
            let nextOrder = request.sortOrder
                ?? (sourceIndex == targetIndex ? existingOrder : nil)
                ?? ((rooms[targetIndex].members.map(\.sortOrder).max() ?? -1) + 1)
            rooms[targetIndex].members.removeAll { $0.agentID == agentID }
            rooms[targetIndex].members.append(
                WorkspaceRoomMember(
                    hostID: request.hostID,
                    paneID: request.paneID,
                    sortOrder: nextOrder,
                    addedAt: now
                )
            )
            rooms[targetIndex].members.sort(by: Self.memberOrder)
            rooms[targetIndex].revision += 1
            rooms[targetIndex].updatedAt = now
        } else {
            guard let sourceIndex else {
                return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot)
            }
            rooms[sourceIndex].members.removeAll { $0.agentID == agentID }
            rooms[sourceIndex].revision += 1
            rooms[sourceIndex].updatedAt = now
        }

        try persist(rooms: rooms)
        return WorkspaceRoomsResponse(
            hostID: hostID,
            snapshot: snapshot,
            room: request.targetRoomID.flatMap { snapshot.room(id: $0) }
        )
    }

    private func reorder(_ request: ReorderWorkspaceRoomsRequest, now: Date) throws -> WorkspaceRoomsResponse {
        if let expectedRevision = request.expectedSnapshotRevision, snapshot.revision != expectedRevision {
            throw WorkspaceRoomError(code: .conflict, message: "Rooms changed on another device. Reload and try again.")
        }
        var rooms = snapshot.rooms
        let byID = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0) })
        var seen: Set<UUID> = []
        var ordered: [WorkspaceRoom] = []
        for id in request.orderedRoomIDs where seen.insert(id).inserted {
            if let room = byID[id] {
                ordered.append(room)
            }
        }
        for room in rooms where seen.insert(room.id).inserted {
            ordered.append(room)
        }
        for index in ordered.indices {
            ordered[index].sortOrder = index
            ordered[index].revision += 1
            ordered[index].updatedAt = now
        }
        rooms = ordered
        try persist(rooms: rooms)
        return WorkspaceRoomsResponse(hostID: hostID, snapshot: snapshot)
    }

    private func ensureLoaded() throws {
        guard !hasLoaded else { return }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(WorkspaceRoomsSnapshot.self, from: data)
            snapshot = WorkspaceRoomsSnapshot(
                accountID: decoded.accountID,
                revision: decoded.revision,
                rooms: decoded.rooms,
                supportsTabLayout: true
            )
        }
        hasLoaded = true
    }

    private func persist(rooms: [WorkspaceRoom]) throws {
        let next = WorkspaceRoomsSnapshot(
            accountID: nil,
            revision: snapshot.revision + 1,
            rooms: rooms,
            supportsTabLayout: true
        )
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(next)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        snapshot = next
        hasLoaded = true
    }

    private static func roomOrder(_ lhs: WorkspaceRoom, _ rhs: WorkspaceRoom) -> Bool {
        if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func memberOrder(_ lhs: WorkspaceRoomMember, _ rhs: WorkspaceRoomMember) -> Bool {
        if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
        if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
        if lhs.hostID != rhs.hostID { return lhs.hostID.uuidString < rhs.hostID.uuidString }
        return lhs.paneID.uuidString < rhs.paneID.uuidString
    }
}
