import CtrlxNetworking
import Foundation
import SQLite3
import Testing
import Vapor
import VaporTesting
@testable import CtrlxExternalServerLib

@Suite("Relay Workspace Rooms API & SQLite migrations")
struct RelayRoomsTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-relay-rooms-\(UUID().uuidString)")
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    @Test("SQLite schema migrates cleanly from v0, v1, v2, and retired trial v3 to v4 while preserving account data")
    func sqliteSchemaMigrations() async throws {
        // 1. Fresh DB (v0 -> v4)
        let freshDir = tempDir()
        defer { try? FileManager.default.removeItem(at: freshDir) }
        let fresh = try await RelayAccessService.open(directory: freshDir)
        let account = try await fresh.createAccount(name: "fresh", monthlyBytes: 1_000)
        let freshPrincipal = try await fresh.authenticate(account.key)
        let created = try await fresh.createRoom(.init(name: "Alpha"), for: freshPrincipal)
        #expect(created.snapshot.revision == 1)
        #expect(created.room?.name == "Alpha")
        try await fresh.shutdown()

        // Reopen existing v4 DB idempotently
        let reopened = try await RelayAccessService.open(directory: freshDir)
        let reopenedPrincipal = try await reopened.authenticate(account.key)
        let listed = try await reopened.listRooms(for: reopenedPrincipal)
        #expect(listed.rooms.count == 1)
        #expect(listed.rooms.first?.name == "Alpha")
        try await reopened.shutdown()

        // 2. Legacy v1 DB (no rate_limit_bps and no room tables) -> v4
        let v1Dir = tempDir()
        defer { try? FileManager.default.removeItem(at: v1Dir) }
        try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        try createLegacySQLiteDatabase(at: v1Dir.appendingPathComponent("relay-access.sqlite"), userVersion: 1, includeRateLimit: false, includeTrialProjectTables: false)
        let migratedV1 = try await RelayAccessService.open(directory: v1Dir)
        let v1Account = try await migratedV1.createAccount(name: "legacy-v1", monthlyBytes: 2_000)
        let v1Principal = try await migratedV1.authenticate(v1Account.key)
        let v1Created = try await migratedV1.createRoom(.init(name: "Migrated V1"), for: v1Principal)
        #expect(v1Created.snapshot.rooms.map(\.name) == ["Migrated V1"])
        try await migratedV1.shutdown()

        // 3. Legacy v2 DB (has rate_limit_bps, no room tables) -> v4
        let v2Dir = tempDir()
        defer { try? FileManager.default.removeItem(at: v2Dir) }
        try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
        try createLegacySQLiteDatabase(at: v2Dir.appendingPathComponent("relay-access.sqlite"), userVersion: 2, includeRateLimit: true, includeTrialProjectTables: false)
        let migratedV2 = try await RelayAccessService.open(directory: v2Dir)
        let v2Account = try await migratedV2.createAccount(name: "legacy-v2", monthlyBytes: 2_000)
        let v2Principal = try await migratedV2.authenticate(v2Account.key)
        let v2Created = try await migratedV2.createRoom(.init(name: "Migrated V2"), for: v2Principal)
        #expect(v2Created.snapshot.rooms.map(\.name) == ["Migrated V2"])
        try await migratedV2.shutdown()

        // 4. Retired trial v3 DB (has old project* tables + seeded account/usage/adjustment rows) -> v4 drops project* tables and preserves account data
        let v3Dir = tempDir()
        defer { try? FileManager.default.removeItem(at: v3Dir) }
        try FileManager.default.createDirectory(at: v3Dir, withIntermediateDirectories: true)
        let v3DB = v3Dir.appendingPathComponent("relay-access.sqlite")
        try createLegacySQLiteDatabase(at: v3DB, userVersion: 3, includeRateLimit: true, includeTrialProjectTables: true)
        let migratedV3 = try await RelayAccessService.open(directory: v3Dir)
        let v3Account = try await migratedV3.createAccount(name: "legacy-v3-new", monthlyBytes: 4_000)
        let v3Principal = try await migratedV3.authenticate(v3Account.key)
        let v3Created = try await migratedV3.createRoom(.init(name: "Unified Room"), for: v3Principal)
        #expect(v3Created.snapshot.rooms.map(\.name) == ["Unified Room"])
        try await migratedV3.shutdown()

        // Verify SQLite v4 schema dropped trial project* tables and kept pre-existing account + usage rows intact.
        let remainingTables = try sqliteTableNames(at: v3DB)
        #expect(!remainingTables.contains("projects"))
        #expect(!remainingTables.contains("project_members"))
        #expect(!remainingTables.contains("account_project_meta"))
        #expect(remainingTables.contains("rooms"))
        #expect(remainingTables.contains("room_members"))
        #expect(remainingTables.contains("account_room_meta"))
        #expect(try sqliteScalarInt(at: v3DB, sql: "PRAGMA user_version;") == 5)
        #expect(try sqliteScalarInt(at: v3DB, sql: "SELECT COUNT(*) FROM accounts WHERE id='acct-preserved';") == 1)
        #expect(try sqliteScalarInt(at: v3DB, sql: "SELECT COUNT(*) FROM usage WHERE account_id='acct-preserved';") == 1)
        #expect(try sqliteScalarInt(at: v3DB, sql: "SELECT COUNT(*) FROM adjustments WHERE account_id='acct-preserved';") == 1)
    }

    @Test("SQLite v4 -> v5 migration persists room tabLayout, advertises supportsTabLayout, and preserves tabLayout on metadata-only updates")
    func sqliteV4ToV5TabLayoutMigrationAndPreservation() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("relay-access.sqlite")
        try createLegacySQLiteDatabase(at: dbURL, userVersion: 4, includeRateLimit: true, includeTrialProjectTables: false)

        // Seed v4 rooms table without tab_layout_json column
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let roomID = UUID()
        let v4SQL = """
        CREATE TABLE IF NOT EXISTS account_room_meta(account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,revision INTEGER NOT NULL DEFAULT 0 CHECK(revision>=0));
        CREATE TABLE IF NOT EXISTS rooms(id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,name TEXT NOT NULL,description TEXT,emoji TEXT,color TEXT,pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0,1)),notes_host_id TEXT,sort_order INTEGER NOT NULL DEFAULT 0,revision INTEGER NOT NULL DEFAULT 1 CHECK(revision>=1),created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS room_members(account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,host_id TEXT NOT NULL,pane_id TEXT NOT NULL,sort_order INTEGER NOT NULL DEFAULT 0,added_at INTEGER NOT NULL,PRIMARY KEY(account_id,host_id,pane_id));
        INSERT INTO rooms(id,account_id,name,pinned,sort_order,revision,created_at,updated_at) VALUES('\(roomID.uuidString)','acct-preserved','Pre-v5',0,0,1,1700000000,1700000000);
        PRAGMA user_version=4;
        """
        #expect(sqlite3_exec(db, v4SQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        db = nil

        let service = try await RelayAccessService.open(directory: dir)
        let account = try await service.createAccount(name: "layout-owner", monthlyBytes: 1_000)
        let principal = try await service.authenticate(account.key)
        let hostA = UUID(), hostB = UUID()
        let agent = WorkspaceRoomTabID.agent(AgentID(hostID: hostA, paneID: UUID()))
        let res = WorkspaceRoomTabID.resource(.init(hostID: hostB, sessionID: UUID(), kind: .browser, tabID: UUID()))
        let groupID = UUID()
        let layout = WorkspaceRoomTabLayout(order: [res, agent], groups: [res: groupID, agent: groupID], ordersGroups: true)

        let created = try await service.createRoom(.init(name: "Unified", tabLayout: layout), for: principal)
        #expect(created.snapshot.supportsTabLayout == true)
        let createdRoom = try #require(created.room)
        #expect(createdRoom.tabLayout == layout)

        // Metadata-only update (older client omitting tabLayout) MUST preserve tab_layout_json
        let renamed = try await service.updateRoom(
            id: createdRoom.id,
            .init(name: "Unified Renamed", expectedRevision: createdRoom.revision),
            for: principal
        )
        #expect(renamed.room?.name == "Unified Renamed")
        #expect(renamed.room?.tabLayout == layout)

        // Explicit clearTabLayout removes it
        let cleared = try await service.updateRoom(
            id: createdRoom.id,
            .init(clearTabLayout: true, expectedRevision: try #require(renamed.room?.revision)),
            for: principal
        )
        #expect(cleared.room?.tabLayout == nil)

        // Re-set layout and reopen SQLite from disk
        let restoredLayoutResp = try await service.updateRoom(
            id: createdRoom.id,
            .init(tabLayout: layout, expectedRevision: try #require(cleared.room?.revision)),
            for: principal
        )
        #expect(restoredLayoutResp.room?.tabLayout == layout)
        try await service.shutdown()

        #expect(try sqliteScalarInt(at: dbURL, sql: "PRAGMA user_version;") == 5)
        #expect(try sqliteScalarInt(at: dbURL, sql: "SELECT COUNT(*) FROM rooms WHERE id='\(roomID.uuidString)';") == 1)

        let reopened = try await RelayAccessService.open(directory: dir)
        let reopenedPrincipal = try await reopened.authenticate(account.key)
        let listed = try await reopened.listRooms(for: reopenedPrincipal)
        #expect(listed.supportsTabLayout == true)
        #expect(listed.room(id: createdRoom.id)?.tabLayout == layout)
        try await reopened.shutdown()
    }

    @Test("Rooms enforce account isolation, atomic promotion, immutable first-write notesHostID, atomic move, and non-destructive delete")
    func accountIsolationAtomicPromotionNotesHostAndMoves() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = try await RelayAccessService.open(directory: dir)
        defer { Task { try? await service.shutdown() } }

        let alice = try await service.createAccount(name: "alice", monthlyBytes: 1_000)
        let bob = try await service.createAccount(name: "bob", monthlyBytes: 1_000)
        let alicePrincipal = try await service.authenticate(alice.key)
        let bobPrincipal = try await service.authenticate(bob.key)

        let hostA = UUID()
        let hostB = UUID()
        let pane1 = UUID()
        let pane2 = UUID()
        let promotedSessionID = UUID()

        // Atomic unassigned-session promotion creates Room with exact sessionID, notesHostID, and initialMembers in one transaction.
        let promoted = try await service.createRoom(
            .init(
                id: promotedSessionID,
                name: "Backend",
                description: "Core API",
                emoji: "🛠",
                color: "blue",
                isPinned: true,
                notesHostID: hostA,
                initialMembers: [WorkspaceRoomInitialMember(hostID: hostA, paneID: pane1)]
            ),
            for: alicePrincipal
        )
        let room1 = try #require(promoted.room)
        #expect(room1.id == promotedSessionID)
        #expect(room1.notesHostID == hostA)
        #expect(room1.description == "Core API")
        #expect(room1.isPinned)
        #expect(room1.contains(agentID: AgentID(hostID: hostA, paneID: pane1)))

        // Concurrent duplicate promotion with the same sessionID fails with `.conflict`.
        await #expect(throws: WorkspaceRoomError.self) {
            try await service.createRoom(
                .init(
                    id: promotedSessionID,
                    name: "Duplicate",
                    notesHostID: hostA,
                    initialMembers: [WorkspaceRoomInitialMember(hostID: hostA, paneID: pane1)]
                ),
                for: alicePrincipal
            )
        }

        // New Room starts with notesHostID == nil, fixes on first write, and refuses changing to another Host thereafter.
        let r2 = try await service.createRoom(.init(name: "Frontend"), for: alicePrincipal)
        let room2 = try #require(r2.room)
        #expect(room2.notesHostID == nil)

        let claimedNotes = try await service.updateRoom(
            id: room2.id,
            .init(notesHostID: hostB, expectedRevision: room2.revision),
            for: alicePrincipal
        )
        let room2Fixed = try #require(claimedNotes.room)
        #expect(room2Fixed.notesHostID == hostB)

        // Attempting to change fixed notesHostID to hostA fails with conflict.
        await #expect(throws: WorkspaceRoomError.self) {
            try await service.updateRoom(
                id: room2.id,
                .init(notesHostID: hostA, expectedRevision: room2Fixed.revision),
                for: alicePrincipal
            )
        }

        // Bob cannot see or mutate Alice's rooms.
        let bobList = try await service.listRooms(for: bobPrincipal)
        #expect(bobList.rooms.isEmpty)
        await #expect(throws: WorkspaceRoomError.self) {
            try await service.updateRoom(
                id: room1.id,
                .init(name: "Hijacked", expectedRevision: room1.revision),
                for: bobPrincipal
            )
        }

        // Stale source revision rejects atomic move.
        await #expect(throws: WorkspaceRoomError.self) {
            try await service.assignRoomMember(
                AssignWorkspaceRoomMemberRequest(
                    hostID: hostA,
                    paneID: pane1,
                    targetRoomID: room2.id,
                    expectedSourceRoomID: room1.id,
                    hasExpectedSourceRoom: true,
                    expectedSourceRevision: room1.revision + 99,
                    expectedTargetRevision: room2Fixed.revision
                ),
                for: alicePrincipal
            )
        }

        // Valid atomic move moves member from room1 -> room2 and bumps both revisions.
        let moved = try await service.assignRoomMember(
            AssignWorkspaceRoomMemberRequest(
                hostID: hostA,
                paneID: pane1,
                targetRoomID: room2.id,
                expectedSourceRoomID: room1.id,
                hasExpectedSourceRoom: true,
                expectedSourceRevision: room1.revision,
                expectedTargetRevision: room2Fixed.revision
            ),
            for: alicePrincipal
        )
        let r1AfterMove = try #require(moved.snapshot.room(id: room1.id))
        let r2AfterMove = try #require(moved.snapshot.room(id: room2.id))
        #expect(r1AfterMove.members.isEmpty)
        #expect(r2AfterMove.members.count == 1)

        // Assign pane2 on hostB into room2 so room2 spans two Hosts.
        let addedB = try await service.assignRoomMember(
            AssignWorkspaceRoomMemberRequest(
                hostID: hostB,
                paneID: pane2,
                targetRoomID: room2.id,
                expectedSourceRoomID: nil,
                hasExpectedSourceRoom: true,
                expectedTargetRevision: r2AfterMove.revision
            ),
            for: alicePrincipal
        )
        let r2Multi = try #require(addedB.snapshot.room(id: room2.id))
        #expect(r2Multi.members.count == 2)

        // Delete room2 detaches members cleanly without errors.
        let deleted = try await service.deleteRoom(
            id: room2.id,
            expectedRevision: r2Multi.revision,
            for: alicePrincipal
        )
        #expect(deleted.snapshot.rooms.map(\.id) == [room1.id])

        // Per-member allowReassign (#9): reject stealing an unassigned-marked pane already owned by another Room,
        // while allowing explicit dragged member reassignment in the same create transaction.
        let paneU1 = UUID()
        let paneU2 = UUID()
        let paneD = UUID()
        let roomP = try #require(try await service.createRoom(
            .init(name: "P", initialMembers: [.init(hostID: hostB, paneID: paneD)]),
            for: alicePrincipal
        ).room)
        let roomQ = try #require(try await service.createRoom(
            .init(name: "Q", initialMembers: [.init(hostID: hostA, paneID: paneU1)]),
            for: alicePrincipal
        ).room)
        await #expect(throws: WorkspaceRoomError.self) {
            try await service.createRoom(
                .init(
                    name: "Promoted Conflict",
                    initialMembers: [
                        .init(hostID: hostA, paneID: paneU1, allowReassign: false),
                        .init(hostID: hostB, paneID: paneD, allowReassign: true),
                    ],
                    allowReassignExistingMembers: false
                ),
                for: alicePrincipal
            )
        }
        let afterConflict = try await service.listRooms(for: alicePrincipal)
        #expect(afterConflict.room(id: roomQ.id)?.contains(hostID: hostA, paneID: paneU1) == true)
        #expect(afterConflict.room(id: roomP.id)?.contains(hostID: hostB, paneID: paneD) == true)

        let promotedOK = try #require(try await service.createRoom(
            .init(
                name: "Promoted OK",
                initialMembers: [
                    .init(hostID: hostA, paneID: paneU2, allowReassign: false),
                    .init(hostID: hostB, paneID: paneD, allowReassign: true),
                ],
                allowReassignExistingMembers: false
            ),
            for: alicePrincipal
        ).room)
        #expect(promotedOK.contains(hostID: hostA, paneID: paneU2))
        #expect(promotedOK.contains(hostID: hostB, paneID: paneD))
        let afterPromoted = try await service.listRooms(for: alicePrincipal)
        #expect(afterPromoted.room(id: roomQ.id)?.contains(hostID: hostA, paneID: paneU1) == true)
        #expect(afterPromoted.room(id: roomP.id)?.contains(hostID: hostB, paneID: paneD) == false)
    }

    @Test("HTTP /api/rooms works in metered mode and returns 501 in open mode")
    func httpRoutesMeteredAndOpen() async throws {
        // Open mode returns 501 unsupported
        let openApp = try await Application.make(.testing)
        do {
            try await configure(openApp, env: ["RELAY_ACCESS_MODE": "open"])
            try await openApp.test(.GET, "api/rooms") { res in
                #expect(res.status == .notImplemented)
                let decoded = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(decoded.error?.code == .unsupported)
            }
        } catch {
            try await openApp.asyncShutdown()
            throw error
        }
        try await openApp.asyncShutdown()

        // Metered mode authenticates Bearer token and supports full CRUD + assign + reorder
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meteredApp = try await Application.make(.testing)
        do {
            let service = try await RelayAccessService.open(directory: dir)
            let key = try await service.createAccount(name: "http-user", monthlyBytes: 10_000)
            try await service.shutdown()

            try await configure(meteredApp, env: [
                "RELAY_ACCESS_MODE": "metered",
                "DATA_DIRECTORY": dir.path,
            ])

            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: key.key)
            headers.contentType = .json

            // Unauthenticated returns 401
            try await meteredApp.test(.GET, "api/rooms") { res in
                #expect(res.status == .unauthorized)
            }

            // Create two rooms
            var firstID = UUID()
            var secondID = UUID()
            try await meteredApp.test(.POST, "api/rooms", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceRoomRequest(name: "Core")))
            }) { res in
                #expect(res.status == .created)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                firstID = try #require(reply.room?.id)
            }
            try await meteredApp.test(.POST, "api/rooms", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceRoomRequest(name: "Mobile")))
            }) { res in
                #expect(res.status == .created)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                secondID = try #require(reply.room?.id)
            }

            // Reorder rooms
            try await meteredApp.test(.POST, "api/rooms/reorder", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(ReorderWorkspaceRoomsRequest(orderedRoomIDs: [secondID, firstID])))
            }) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.rooms.map(\.id) == [secondID, firstID])
            }

            // List reflects persisted state
            var currentFirstRevision = 0
            try await meteredApp.test(.GET, "api/rooms", headers: headers) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.rooms.map(\.name) == ["Mobile", "Core"])
                #expect(reply.snapshot.accountID == key.accountID)
                currentFirstRevision = try #require(reply.snapshot.room(id: firstID)?.revision)
            }

            // PATCH updates name, description, emoji, pin, and notesHostID, and rejects stale expectedRevision with 409
            var patchedRevision = 0
            let notesHostID = UUID()
            try await meteredApp.test(.PATCH, "api/rooms/\(firstID.uuidString)", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(
                    UpdateWorkspaceRoomRequest(
                        name: "Core Platform",
                        description: "Shared services",
                        emoji: "🚀",
                        isPinned: true,
                        notesHostID: notesHostID,
                        expectedRevision: currentFirstRevision
                    )
                ))
            }) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.room?.name == "Core Platform")
                #expect(reply.room?.description == "Shared services")
                #expect(reply.room?.emoji == "🚀")
                #expect(reply.room?.isPinned == true)
                #expect(reply.room?.notesHostID == notesHostID)
                patchedRevision = try #require(reply.room?.revision)
            }
            try await meteredApp.test(.PATCH, "api/rooms/\(firstID.uuidString)", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(
                    UpdateWorkspaceRoomRequest(name: "Stale Update", expectedRevision: currentFirstRevision)
                ))
            }) { res in
                #expect(res.status == .conflict)
            }

            // POST /api/rooms/members/assign atomically assigns & moves members
            let hostID = UUID()
            let paneID = UUID()
            try await meteredApp.test(.POST, "api/rooms/members/assign", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(
                    AssignWorkspaceRoomMemberRequest(
                        hostID: hostID,
                        paneID: paneID,
                        targetRoomID: firstID,
                        expectedSourceRoomID: nil,
                        hasExpectedSourceRoom: true
                    )
                ))
            }) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.room(containing: AgentID(hostID: hostID, paneID: paneID))?.id == firstID)
                patchedRevision = try #require(reply.snapshot.room(id: firstID)?.revision)
            }

            // DELETE detaches member cleanly and removes the room
            try await meteredApp.test(.DELETE, "api/rooms/\(firstID.uuidString)?expectedRevision=\(patchedRevision)", headers: headers) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.rooms.map(\.id) == [secondID])
            }

            // Disabled account receives 403 Forbidden
            let adminService = try #require(meteredApp.relayAccess)
            try await adminService.setAccount(account: key.accountID, enabled: false)
            try await meteredApp.test(.GET, "api/rooms", headers: headers) { res in
                #expect(res.status == .forbidden)
            }
        } catch {
            try await meteredApp.asyncShutdown()
            throw error
        }
        try await meteredApp.asyncShutdown()
    }

    @Test("X-CtrlX-Expected-Account blocks cross-account writes before touching SQLite while allowing matching or omitted headers")
    func expectedAccountHeaderBlocksCrossAccountWrites() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try await Application.make(.testing)
        do {
            let service = try await RelayAccessService.open(directory: dir)
            let keyX = try await service.createAccount(name: "acct-x-user", monthlyBytes: 10_000)
            let keyY = try await service.createAccount(name: "acct-y-user", monthlyBytes: 10_000)
            try await service.shutdown()

            try await configure(app, env: [
                "RELAY_ACCESS_MODE": "metered",
                "DATA_DIRECTORY": dir.path,
            ])

            var headersY = HTTPHeaders()
            headersY.bearerAuthorization = .init(token: keyY.key)
            headersY.contentType = .json

            var headersX = HTTPHeaders()
            headersX.bearerAuthorization = .init(token: keyX.key)
            headersX.contentType = .json

            try await app.test(.POST, "api/rooms", headers: headersY, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceRoomRequest(name: "Y Existing")))
            }) { res in
                #expect(res.status == .created)
            }

            var mismatchedHeaders = headersY
            mismatchedHeaders.replaceOrAdd(name: "X-CtrlX-Expected-Account", value: keyX.accountID)
            try await app.test(.POST, "api/rooms", headers: mismatchedHeaders, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceRoomRequest(name: "Should Not Write Into Y")))
            }) { res in
                #expect(res.status == .forbidden)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.error?.code == .unauthorized)
            }
            try await app.test(.GET, "api/rooms", headers: mismatchedHeaders) { res in
                #expect(res.status == .forbidden)
            }

            try await app.test(.GET, "api/rooms", headers: headersY) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.rooms.map(\.name) == ["Y Existing"])
            }
            try await app.test(.GET, "api/rooms", headers: headersX) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.rooms.isEmpty)
            }

            var matchingHeadersY = headersY
            matchingHeadersY.replaceOrAdd(name: "X-CtrlX-Expected-Account", value: keyY.accountID)
            try await app.test(.POST, "api/rooms", headers: matchingHeadersY, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceRoomRequest(name: "Y Verified")))
            }) { res in
                #expect(res.status == .created)
                let reply = try makeDecoder().decode(WorkspaceRoomsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.rooms.map(\.name) == ["Y Existing", "Y Verified"])
            }
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private func createLegacySQLiteDatabase(
        at url: URL,
        userVersion: Int,
        includeRateLimit: Bool,
        includeTrialProjectTables: Bool
    ) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            throw URLError(.cannotCreateFile)
        }
        defer { sqlite3_close(db) }
        let rateLimitColumn = includeRateLimit ? ", rate_limit_bps INTEGER NOT NULL DEFAULT 2500000 CHECK(rate_limit_bps>0)" : ""
        let trialProjectSQL = includeTrialProjectTables ? """
        CREATE TABLE account_project_meta(account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,revision INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE projects(id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,name TEXT NOT NULL,emoji TEXT,color TEXT,sort_order INTEGER NOT NULL DEFAULT 0,revision INTEGER NOT NULL DEFAULT 1,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL);
        CREATE TABLE project_members(account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,host_id TEXT NOT NULL,pane_id TEXT NOT NULL,sort_order INTEGER NOT NULL DEFAULT 0,added_at INTEGER NOT NULL,PRIMARY KEY(account_id,host_id,pane_id));
        INSERT INTO accounts(id,name,enabled,monthly_bytes,revision,rate_limit_bps) VALUES('acct-preserved','preserved',1,5000,1,2500000);
        INSERT INTO usage(account_id,period,base_bytes,extra_bytes,used_bytes) VALUES('acct-preserved','2026-12',5000,0,100);
        INSERT INTO adjustments(request_id,account_id,period,bytes,reason,created_at) VALUES('adj-1','acct-preserved','2026-12',1000,'bonus',1700000000);
        INSERT INTO account_project_meta(account_id,revision) VALUES('acct-preserved',2);
        INSERT INTO projects(id,account_id,name,sort_order,revision,created_at,updated_at) VALUES('11111111-1111-1111-1111-111111111111','acct-preserved','Retired Trial Project',0,1,1700000000,1700000000);
        """ : ""
        let sql = """
        CREATE TABLE accounts(id TEXT PRIMARY KEY,name TEXT NOT NULL UNIQUE,enabled INTEGER NOT NULL DEFAULT 1,monthly_bytes INTEGER NOT NULL CHECK(monthly_bytes>=0),revision INTEGER NOT NULL DEFAULT 0\(rateLimitColumn));
        CREATE TABLE credentials(hash TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),pair_id TEXT,role TEXT NOT NULL CHECK(role IN ('account','host','viewer')),device_id TEXT);
        CREATE TABLE access_pairs(id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),code_hash TEXT UNIQUE,expires_at INTEGER NOT NULL,registration TEXT NOT NULL,pair_json TEXT);
        CREATE TABLE usage(account_id TEXT NOT NULL REFERENCES accounts(id),period TEXT NOT NULL,base_bytes INTEGER NOT NULL CHECK(base_bytes>=0),extra_bytes INTEGER NOT NULL DEFAULT 0 CHECK(extra_bytes>=0),used_bytes INTEGER NOT NULL DEFAULT 0 CHECK(used_bytes>=0 AND used_bytes<=base_bytes+extra_bytes),PRIMARY KEY(account_id,period));
        CREATE TABLE adjustments(request_id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),period TEXT NOT NULL,bytes INTEGER NOT NULL CHECK(bytes>0),reason TEXT NOT NULL,created_at INTEGER NOT NULL);
        \(trialProjectSQL)
        PRAGMA user_version=\(userVersion);
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw URLError(.cannotWriteToFile)
        }
    }

    private func sqliteTableNames(at url: URL) throws -> Set<String> {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw URLError(.cannotOpenFile)
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table';", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw URLError(.cannotOpenFile)
        }
        defer { sqlite3_finalize(stmt) }
        var names: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 0) {
                names.insert(String(cString: text))
            }
        }
        return names
    }

    private func sqliteScalarInt(at url: URL, sql: String) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw URLError(.cannotOpenFile)
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw URLError(.cannotOpenFile)
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }
}
