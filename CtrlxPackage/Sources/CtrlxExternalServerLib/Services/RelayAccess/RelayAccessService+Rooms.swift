import CtrlxNetworking
import Foundation

extension RelayAccessService {
    func listRooms(for principal: RelayPrincipal) async throws -> WorkspaceRoomsSnapshot {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            return try db.roomsSnapshot(accountID: principal.accountID)
        }
    }

    func createRoom(
        _ request: CreateWorkspaceRoomRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceRoomsResponse {
        let name = try WorkspaceRoomWire.validateName(request.name)
        let description = try WorkspaceRoomWire.validateOptionalDescription(request.description)
        let emoji = try WorkspaceRoomWire.validateOptionalEmoji(request.emoji)
        let color = try WorkspaceRoomWire.validateOptionalColor(request.color)
        let validatedTabLayoutJSON = try request.tabLayout.map(Self.encodeTabLayout)
        let isPinned = request.isPinned == true
        return try await perform { db in
            try db.requireEnabled(principal.accountID)
            let accountID = principal.accountID
            let existingCount = Int(
                try db.query(
                    "SELECT COUNT(*) AS c FROM rooms WHERE account_id=?",
                    [.text(accountID)]
                ).first?["c"] ?? "0"
            ) ?? 0
            guard existingCount < WorkspaceRoomWire.maxRoomsPerAccount else {
                throw WorkspaceRoomError(
                    code: .limitExceeded,
                    message: "This account has reached the maximum of \(WorkspaceRoomWire.maxRoomsPerAccount) rooms."
                )
            }
            let id = request.id ?? UUID()
            let idText = id.uuidString
            if try !db.query("SELECT id FROM rooms WHERE id=?", [.text(idText)]).isEmpty {
                throw WorkspaceRoomError(code: .conflict, message: "A room with this identifier already exists.")
            }

            // Deduplicate and validate optional atomic initialMembers (used when promoting an unassigned session).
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

            let defaultAllowReassign = request.allowReassignExistingMembers == true
            var newlyAddedCount = 0
            var touchedSourceRooms: Set<UUID> = []
            for member in dedupedMembers {
                let existing = try db.query(
                    "SELECT room_id FROM room_members WHERE account_id=? AND host_id=? AND pane_id=?",
                    [.text(accountID), .text(member.hostID.uuidString), .text(member.paneID.uuidString)]
                ).first
                if let existingRoomID = existing?["room_id"].flatMap(UUID.init(uuidString:)) {
                    let memberAllowsReassign = member.allowReassign ?? defaultAllowReassign
                    guard memberAllowsReassign else {
                        throw WorkspaceRoomError(
                            code: .conflict,
                            message: "One or more Agents already belong to another Room. Reload and try again."
                        )
                    }
                    touchedSourceRooms.insert(existingRoomID)
                } else {
                    newlyAddedCount += 1
                }
            }

            if newlyAddedCount > 0 {
                let totalMemberCount = Int(
                    try db.query(
                        "SELECT COUNT(*) AS c FROM room_members WHERE account_id=?",
                        [.text(accountID)]
                    ).first?["c"] ?? "0"
                ) ?? 0
                guard totalMemberCount + newlyAddedCount <= WorkspaceRoomWire.maxTotalMembersPerAccount else {
                    throw WorkspaceRoomError(
                        code: .limitExceeded,
                        message: "This account has reached the maximum of \(WorkspaceRoomWire.maxTotalMembersPerAccount) assigned room Agents."
                    )
                }
            }

            let sortOrder: Int
            if let requestedOrder = request.sortOrder {
                sortOrder = requestedOrder
            } else {
                let maxOrder = Int(
                    try db.query(
                        "SELECT COALESCE(MAX(sort_order),-1) AS m FROM rooms WHERE account_id=?",
                        [.text(accountID)]
                    ).first?["m"] ?? "-1"
                ) ?? -1
                sortOrder = maxOrder + 1
            }
            let ts = Int64(now.timeIntervalSince1970)
            try db.query(
                """
                INSERT INTO rooms(id,account_id,name,description,emoji,color,pinned,notes_host_id,sort_order,revision,created_at,updated_at,tab_layout_json)
                VALUES(?,?,?,?,?,?,?,?,?,1,?,?,?)
                """,
                [
                    .text(idText),
                    .text(accountID),
                    .text(name),
                    description.map(RelaySQLite.Value.text) ?? .null,
                    emoji.map(RelaySQLite.Value.text) ?? .null,
                    color.map(RelaySQLite.Value.text) ?? .null,
                    .integer(isPinned ? 1 : 0),
                    request.notesHostID.map { RelaySQLite.Value.text($0.uuidString) } ?? .null,
                    .integer(Int64(sortOrder)),
                    .integer(ts),
                    .integer(ts),
                    validatedTabLayoutJSON.map(RelaySQLite.Value.text) ?? .null,
                ]
            )
            for (index, member) in dedupedMembers.enumerated() {
                try db.query(
                    """
                    INSERT INTO room_members(account_id,room_id,host_id,pane_id,sort_order,added_at)
                    VALUES(?,?,?,?,?,?)
                    ON CONFLICT(account_id,host_id,pane_id) DO UPDATE SET
                        room_id=excluded.room_id,
                        sort_order=excluded.sort_order,
                        added_at=excluded.added_at
                    """,
                    [
                        .text(accountID),
                        .text(idText),
                        .text(member.hostID.uuidString),
                        .text(member.paneID.uuidString),
                        .integer(Int64(member.sortOrder ?? index)),
                        .integer(ts),
                    ]
                )
            }
            for sourceRoomID in touchedSourceRooms where sourceRoomID != id {
                try db.bumpRoomRevision(id: sourceRoomID, accountID: accountID, updatedAt: ts)
            }
            try db.bumpAccountRoomsRevision(accountID: accountID)
            let snapshot = try db.roomsSnapshot(accountID: accountID)
            return WorkspaceRoomsResponse(
                snapshot: snapshot,
                room: snapshot.room(id: id)
            )
        }
    }

    func updateRoom(
        id: UUID,
        _ request: UpdateWorkspaceRoomRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceRoomsResponse {
        let validatedName = try request.name.map(WorkspaceRoomWire.validateName)
        let validatedDescription = try request.description.map { try WorkspaceRoomWire.validateOptionalDescription($0) }
        let validatedEmoji = try request.emoji.map { try WorkspaceRoomWire.validateOptionalEmoji($0) }
        let validatedColor = try request.color.map { try WorkspaceRoomWire.validateOptionalColor($0) }
        let validatedTabLayoutJSON = try request.tabLayout.map(Self.encodeTabLayout)
        return try await perform { db in
            try db.requireEnabled(principal.accountID)
            guard let row = try db.query(
                "SELECT * FROM rooms WHERE id=? AND account_id=?",
                [.text(id.uuidString), .text(principal.accountID)]
            ).first else {
                throw WorkspaceRoomError(code: .notFound, message: "This room no longer exists.")
            }
            let currentRevision = Int(row["revision"] ?? "0") ?? 0
            guard currentRevision == request.expectedRevision else {
                throw WorkspaceRoomError(code: .conflict, message: "This room changed on another device. Reload and try again.")
            }
            let existingNotesHostID = row["notes_host_id"].flatMap(UUID.init(uuidString:))
            let nextNotesHostID: UUID?
            if let requestedNotesHostID = request.notesHostID {
                if let existingNotesHostID, existingNotesHostID != requestedNotesHostID {
                    throw WorkspaceRoomError(
                        code: .conflict,
                        message: "This room's Notes storage Host is already fixed."
                    )
                }
                nextNotesHostID = requestedNotesHostID
            } else {
                nextNotesHostID = existingNotesHostID
            }

            let nextName = validatedName ?? row["name"] ?? ""
            let nextDescription: String? = if request.clearDescription == true {
                nil
            } else if let validatedDescription {
                validatedDescription
            } else {
                row["description"]
            }
            let nextEmoji: String? = if request.clearEmoji == true {
                nil
            } else if let validatedEmoji {
                validatedEmoji
            } else {
                row["emoji"]
            }
            let nextColor: String? = if request.clearColor == true {
                nil
            } else if let validatedColor {
                validatedColor
            } else {
                row["color"]
            }
            let nextPinned = request.isPinned ?? ((Int(row["pinned"] ?? "0") ?? 0) != 0)
            let nextOrder = request.sortOrder ?? (Int(row["sort_order"] ?? "0") ?? 0)
            let nextTabLayoutJSON: String? = if request.clearTabLayout == true {
                nil
            } else if let validatedTabLayoutJSON {
                validatedTabLayoutJSON
            } else {
                row["tab_layout_json"]
            }
            let ts = Int64(now.timeIntervalSince1970)
            try db.query(
                """
                UPDATE rooms
                SET name=?,description=?,emoji=?,color=?,pinned=?,notes_host_id=?,sort_order=?,tab_layout_json=?,revision=revision+1,updated_at=?
                WHERE id=? AND account_id=? AND revision=?
                """,
                [
                    .text(nextName),
                    nextDescription.map(RelaySQLite.Value.text) ?? .null,
                    nextEmoji.map(RelaySQLite.Value.text) ?? .null,
                    nextColor.map(RelaySQLite.Value.text) ?? .null,
                    .integer(nextPinned ? 1 : 0),
                    nextNotesHostID.map { RelaySQLite.Value.text($0.uuidString) } ?? .null,
                    .integer(Int64(nextOrder)),
                    nextTabLayoutJSON.map(RelaySQLite.Value.text) ?? .null,
                    .integer(ts),
                    .text(id.uuidString),
                    .text(principal.accountID),
                    .integer(Int64(request.expectedRevision)),
                ]
            )
            try db.bumpAccountRoomsRevision(accountID: principal.accountID)
            let snapshot = try db.roomsSnapshot(accountID: principal.accountID)
            return WorkspaceRoomsResponse(
                snapshot: snapshot,
                room: snapshot.room(id: id)
            )
        }
    }

    func deleteRoom(
        id: UUID,
        expectedRevision: Int?,
        for principal: RelayPrincipal
    ) async throws -> WorkspaceRoomsResponse {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            guard let row = try db.query(
                "SELECT revision FROM rooms WHERE id=? AND account_id=?",
                [.text(id.uuidString), .text(principal.accountID)]
            ).first else {
                throw WorkspaceRoomError(code: .notFound, message: "This room no longer exists.")
            }
            if let expectedRevision {
                let currentRevision = Int(row["revision"] ?? "0") ?? 0
                guard currentRevision == expectedRevision else {
                    throw WorkspaceRoomError(code: .conflict, message: "This room changed on another device. Reload and try again.")
                }
            }
            // ON DELETE CASCADE detaches rows in `room_members` without affecting any Agent process.
            try db.query(
                "DELETE FROM rooms WHERE id=? AND account_id=?",
                [.text(id.uuidString), .text(principal.accountID)]
            )
            try db.bumpAccountRoomsRevision(accountID: principal.accountID)
            let snapshot = try db.roomsSnapshot(accountID: principal.accountID)
            return WorkspaceRoomsResponse(snapshot: snapshot)
        }
    }

    /// Single-transaction member assignment / move / unassignment with source, target, and revision verification.
    func assignRoomMember(
        _ request: AssignWorkspaceRoomMemberRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceRoomsResponse {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            let accountID = principal.accountID
            let hostText = request.hostID.uuidString
            let paneText = request.paneID.uuidString

            let existingRow = try db.query(
                "SELECT room_id,sort_order FROM room_members WHERE account_id=? AND host_id=? AND pane_id=?",
                [.text(accountID), .text(hostText), .text(paneText)]
            ).first
            let currentSourceID = existingRow?["room_id"].flatMap(UUID.init(uuidString:))

            if request.hasExpectedSourceRoom {
                guard currentSourceID == request.expectedSourceRoomID else {
                    throw WorkspaceRoomError(
                        code: .conflict,
                        message: "This Agent's room assignment changed on another device. Reload and try again."
                    )
                }
            }
            if let currentSourceID, let expectedSourceRevision = request.expectedSourceRevision {
                let currentRevision = try db.roomRevision(id: currentSourceID, accountID: accountID)
                guard currentRevision == expectedSourceRevision else {
                    throw WorkspaceRoomError(
                        code: .conflict,
                        message: "The source room changed on another device. Reload and try again."
                    )
                }
            }

            let ts = Int64(now.timeIntervalSince1970)
            if let targetID = request.targetRoomID {
                guard let targetRevision = try db.roomRevision(id: targetID, accountID: accountID) else {
                    throw WorkspaceRoomError(code: .notFound, message: "The destination room no longer exists.")
                }
                if let expectedTargetRevision = request.expectedTargetRevision {
                    guard targetRevision == expectedTargetRevision else {
                        throw WorkspaceRoomError(
                            code: .conflict,
                            message: "The destination room changed on another device. Reload and try again."
                        )
                    }
                }
                if currentSourceID != targetID {
                    let targetMemberCount = Int(
                        try db.query(
                            "SELECT COUNT(*) AS c FROM room_members WHERE account_id=? AND room_id=?",
                            [.text(accountID), .text(targetID.uuidString)]
                        ).first?["c"] ?? "0"
                    ) ?? 0
                    guard targetMemberCount < WorkspaceRoomWire.maxMembersPerRoom else {
                        throw WorkspaceRoomError(
                            code: .limitExceeded,
                            message: "This room has reached the maximum of \(WorkspaceRoomWire.maxMembersPerRoom) Agents."
                        )
                    }
                    if currentSourceID == nil {
                        let totalMemberCount = Int(
                            try db.query(
                                "SELECT COUNT(*) AS c FROM room_members WHERE account_id=?",
                                [.text(accountID)]
                            ).first?["c"] ?? "0"
                        ) ?? 0
                        guard totalMemberCount < WorkspaceRoomWire.maxTotalMembersPerAccount else {
                            throw WorkspaceRoomError(
                                code: .limitExceeded,
                                message: "This account has reached the maximum of \(WorkspaceRoomWire.maxTotalMembersPerAccount) assigned room Agents."
                            )
                        }
                    }
                }

                let nextSortOrder: Int
                if let requestedOrder = request.sortOrder {
                    nextSortOrder = requestedOrder
                } else if currentSourceID == targetID, let existingOrder = existingRow?["sort_order"].flatMap(Int.init) {
                    nextSortOrder = existingOrder
                } else {
                    let maxOrder = Int(
                        try db.query(
                            "SELECT COALESCE(MAX(sort_order),-1) AS m FROM room_members WHERE account_id=? AND room_id=?",
                            [.text(accountID), .text(targetID.uuidString)]
                        ).first?["m"] ?? "-1"
                    ) ?? -1
                    nextSortOrder = maxOrder + 1
                }

                try db.query(
                    """
                    INSERT INTO room_members(account_id,room_id,host_id,pane_id,sort_order,added_at)
                    VALUES(?,?,?,?,?,?)
                    ON CONFLICT(account_id,host_id,pane_id) DO UPDATE SET
                        room_id=excluded.room_id,
                        sort_order=excluded.sort_order,
                        added_at=excluded.added_at
                    """,
                    [
                        .text(accountID),
                        .text(targetID.uuidString),
                        .text(hostText),
                        .text(paneText),
                        .integer(Int64(nextSortOrder)),
                        .integer(ts),
                    ]
                )
                if let currentSourceID, currentSourceID != targetID {
                    try db.bumpRoomRevision(id: currentSourceID, accountID: accountID, updatedAt: ts)
                }
                try db.bumpRoomRevision(id: targetID, accountID: accountID, updatedAt: ts)
            } else {
                guard let currentSourceID else {
                    let snapshot = try db.roomsSnapshot(accountID: accountID)
                    return WorkspaceRoomsResponse(snapshot: snapshot)
                }
                try db.query(
                    "DELETE FROM room_members WHERE account_id=? AND host_id=? AND pane_id=?",
                    [.text(accountID), .text(hostText), .text(paneText)]
                )
                try db.bumpRoomRevision(id: currentSourceID, accountID: accountID, updatedAt: ts)
            }

            try db.bumpAccountRoomsRevision(accountID: accountID)
            let snapshot = try db.roomsSnapshot(accountID: accountID)
            return WorkspaceRoomsResponse(
                snapshot: snapshot,
                room: request.targetRoomID.flatMap { snapshot.room(id: $0) }
            )
        }
    }

    func reorderRooms(
        _ request: ReorderWorkspaceRoomsRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceRoomsResponse {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            let accountID = principal.accountID
            if let expectedRevision = request.expectedSnapshotRevision {
                let currentRevision = try db.accountRoomsRevision(accountID: accountID)
                guard currentRevision == expectedRevision else {
                    throw WorkspaceRoomError(code: .conflict, message: "Rooms changed on another device. Reload and try again.")
                }
            }
            let existingRows = try db.query(
                "SELECT id FROM rooms WHERE account_id=? ORDER BY sort_order ASC, created_at ASC",
                [.text(accountID)]
            )
            let existingIDs = existingRows.compactMap { $0["id"].flatMap(UUID.init(uuidString:)) }
            let existingSet = Set(existingIDs)
            var seen: Set<UUID> = []
            var ordered: [UUID] = []
            for id in request.orderedRoomIDs where existingSet.contains(id) && seen.insert(id).inserted {
                ordered.append(id)
            }
            for id in existingIDs where seen.insert(id).inserted {
                ordered.append(id)
            }
            let ts = Int64(now.timeIntervalSince1970)
            for (index, id) in ordered.enumerated() {
                try db.query(
                    "UPDATE rooms SET sort_order=?,revision=revision+1,updated_at=? WHERE id=? AND account_id=?",
                    [.integer(Int64(index)), .integer(ts), .text(id.uuidString), .text(accountID)]
                )
            }
            try db.bumpAccountRoomsRevision(accountID: accountID)
            let snapshot = try db.roomsSnapshot(accountID: accountID)
            return WorkspaceRoomsResponse(snapshot: snapshot)
        }
    }

    private static func encodeTabLayout(_ layout: WorkspaceRoomTabLayout) throws -> String {
        let validated = try layout.validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(validated)
        guard let text = String(data: data, encoding: .utf8) else {
            throw WorkspaceRoomError(code: .invalidInput, message: "Room tab layout could not be encoded.")
        }
        return text
    }
}

private extension RelaySQLite {
    func accountRoomsRevision(accountID: String) throws -> Int {
        Int(
            try query(
                "SELECT revision FROM account_room_meta WHERE account_id=?",
                [.text(accountID)]
            ).first?["revision"] ?? "0"
        ) ?? 0
    }

    func bumpAccountRoomsRevision(accountID: String) throws {
        try query(
            """
            INSERT INTO account_room_meta(account_id,revision) VALUES(?,1)
            ON CONFLICT(account_id) DO UPDATE SET revision=revision+1
            """,
            [.text(accountID)]
        )
    }

    func roomRevision(id: UUID, accountID: String) throws -> Int? {
        guard let row = try query(
            "SELECT revision FROM rooms WHERE id=? AND account_id=?",
            [.text(id.uuidString), .text(accountID)]
        ).first else {
            return nil
        }
        return Int(row["revision"] ?? "0") ?? 0
    }

    func bumpRoomRevision(id: UUID, accountID: String, updatedAt: Int64) throws {
        try query(
            "UPDATE rooms SET revision=revision+1,updated_at=? WHERE id=? AND account_id=?",
            [.integer(updatedAt), .text(id.uuidString), .text(accountID)]
        )
    }

    func roomsSnapshot(accountID: String) throws -> WorkspaceRoomsSnapshot {
        let revision = try accountRoomsRevision(accountID: accountID)
        let roomRows = try query(
            """
            SELECT id,name,description,emoji,color,pinned,notes_host_id,sort_order,revision,created_at,updated_at,tab_layout_json
            FROM rooms
            WHERE account_id=?
            ORDER BY sort_order ASC, created_at ASC, id ASC
            """,
            [.text(accountID)]
        )
        let memberRows = try query(
            """
            SELECT room_id,host_id,pane_id,sort_order,added_at
            FROM room_members
            WHERE account_id=?
            ORDER BY sort_order ASC, added_at ASC, host_id ASC, pane_id ASC
            """,
            [.text(accountID)]
        )
        var membersByRoom: [UUID: [WorkspaceRoomMember]] = [:]
        for row in memberRows {
            guard
                let roomID = row["room_id"].flatMap(UUID.init(uuidString:)),
                let hostID = row["host_id"].flatMap(UUID.init(uuidString:)),
                let paneID = row["pane_id"].flatMap(UUID.init(uuidString:)) else {
                continue
            }
            let member = WorkspaceRoomMember(
                hostID: hostID,
                paneID: paneID,
                sortOrder: Int(row["sort_order"] ?? "0") ?? 0,
                addedAt: Date(timeIntervalSince1970: TimeInterval(Int64(row["added_at"] ?? "0") ?? 0))
            )
            membersByRoom[roomID, default: []].append(member)
        }
        let rooms = roomRows.compactMap { row -> WorkspaceRoom? in
            guard let id = row["id"].flatMap(UUID.init(uuidString:)), let name = row["name"] else {
                return nil
            }
            let tabLayout: WorkspaceRoomTabLayout? = row["tab_layout_json"]
                .flatMap { try? JSONDecoder().decode(WorkspaceRoomTabLayout.self, from: Data($0.utf8)) }
            return WorkspaceRoom(
                id: id,
                name: name,
                description: row["description"],
                emoji: row["emoji"],
                color: row["color"],
                isPinned: (Int(row["pinned"] ?? "0") ?? 0) != 0,
                notesHostID: row["notes_host_id"].flatMap(UUID.init(uuidString:)),
                sortOrder: Int(row["sort_order"] ?? "0") ?? 0,
                revision: Int(row["revision"] ?? "1") ?? 1,
                createdAt: Date(timeIntervalSince1970: TimeInterval(Int64(row["created_at"] ?? "0") ?? 0)),
                updatedAt: Date(timeIntervalSince1970: TimeInterval(Int64(row["updated_at"] ?? "0") ?? 0)),
                members: membersByRoom[id] ?? [],
                tabLayout: tabLayout
            )
        }
        return WorkspaceRoomsSnapshot(
            accountID: accountID,
            revision: revision,
            rooms: rooms,
            supportsTabLayout: true
        )
    }
}
