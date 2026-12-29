import CtrlxNetworking
import Foundation
import SQLite3
import Testing
import Vapor
import VaporTesting
@testable import CtrlxExternalServerLib

@Suite("Relay Workspace Projects API & SQLite migrations")
struct RelayProjectsTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-relay-projects-\(UUID().uuidString)")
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

    @Test("SQLite schema migrates cleanly from v0, v1, and v2 to v3 and reopens idempotently")
    func sqliteSchemaMigrations() async throws {
        // 1. Fresh DB (v0 -> v3)
        let freshDir = tempDir()
        defer { try? FileManager.default.removeItem(at: freshDir) }
        let fresh = try await RelayAccessService.open(directory: freshDir)
        let account = try await fresh.createAccount(name: "fresh", monthlyBytes: 1_000)
        let freshPrincipal = try await fresh.authenticate(account.key)
        let created = try await fresh.createProject(.init(name: "Alpha"), for: freshPrincipal)
        #expect(created.snapshot.revision == 1)
        #expect(created.project?.name == "Alpha")
        try await fresh.shutdown()

        // Reopen existing v3 DB idempotently
        let reopened = try await RelayAccessService.open(directory: freshDir)
        let reopenedPrincipal = try await reopened.authenticate(account.key)
        let listed = try await reopened.listProjects(for: reopenedPrincipal)
        #expect(listed.projects.count == 1)
        #expect(listed.projects.first?.name == "Alpha")
        try await reopened.shutdown()

        // 2. Legacy v1 DB (no rate_limit_bps and no project tables) -> v3
        let v1Dir = tempDir()
        defer { try? FileManager.default.removeItem(at: v1Dir) }
        try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        try createLegacySQLiteDatabase(at: v1Dir.appendingPathComponent("relay-access.sqlite"), userVersion: 1, includeRateLimit: false)
        let migratedV1 = try await RelayAccessService.open(directory: v1Dir)
        let v1Account = try await migratedV1.createAccount(name: "legacy-v1", monthlyBytes: 2_000)
        let v1Principal = try await migratedV1.authenticate(v1Account.key)
        let v1Created = try await migratedV1.createProject(.init(name: "Migrated V1"), for: v1Principal)
        #expect(v1Created.snapshot.projects.map(\.name) == ["Migrated V1"])
        try await migratedV1.shutdown()

        // 3. Legacy v2 DB (has rate_limit_bps, no project tables) -> v3
        let v2Dir = tempDir()
        defer { try? FileManager.default.removeItem(at: v2Dir) }
        try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
        try createLegacySQLiteDatabase(at: v2Dir.appendingPathComponent("relay-access.sqlite"), userVersion: 2, includeRateLimit: true)
        let migratedV2 = try await RelayAccessService.open(directory: v2Dir)
        let v2Account = try await migratedV2.createAccount(name: "legacy-v2", monthlyBytes: 2_000)
        let v2Principal = try await migratedV2.authenticate(v2Account.key)
        let v2Created = try await migratedV2.createProject(.init(name: "Migrated V2"), for: v2Principal)
        #expect(v2Created.snapshot.projects.map(\.name) == ["Migrated V2"])
        try await migratedV2.shutdown()
    }

    @Test("Projects enforce account isolation, atomic cross-project move, and non-destructive delete")
    func accountIsolationAndAtomicMoves() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = try await RelayAccessService.open(directory: dir)
        defer { Task { try? await service.shutdown() } }

        let alice = try await service.createAccount(name: "alice", monthlyBytes: 1_000)
        let bob = try await service.createAccount(name: "bob", monthlyBytes: 1_000)
        let alicePrincipal = try await service.authenticate(alice.key)
        let bobPrincipal = try await service.authenticate(bob.key)

        let p1 = try await service.createProject(.init(name: "Backend", emoji: "🛠", color: "blue"), for: alicePrincipal)
        let p2 = try await service.createProject(.init(name: "Frontend"), for: alicePrincipal)
        let project1 = try #require(p1.project)
        let project2 = try #require(p2.project)

        // Bob cannot see or mutate Alice's projects
        let bobList = try await service.listProjects(for: bobPrincipal)
        #expect(bobList.projects.isEmpty)
        await #expect(throws: WorkspaceProjectError.self) {
            try await service.updateProject(
                id: project1.id,
                .init(name: "Hijacked", expectedRevision: project1.revision),
                for: bobPrincipal
            )
        }

        let hostA = UUID()
        let pane1 = UUID()

        // Assign unassigned Agent to project1
        let assigned = try await service.assignProjectMember(
            AssignWorkspaceProjectMemberRequest(
                hostID: hostA,
                paneID: pane1,
                targetProjectID: project1.id,
                expectedSourceProjectID: nil,
                hasExpectedSourceProject: true,
                expectedTargetRevision: project1.revision
            ),
            for: alicePrincipal
        )
        let p1AfterAssign = try #require(assigned.snapshot.project(id: project1.id))
        #expect(p1AfterAssign.contains(agentID: AgentID(hostID: hostA, paneID: pane1)))
        #expect(p1AfterAssign.revision == 2)

        // Stale source revision rejects atomic move
        await #expect(throws: WorkspaceProjectError.self) {
            try await service.assignProjectMember(
                AssignWorkspaceProjectMemberRequest(
                    hostID: hostA,
                    paneID: pane1,
                    targetProjectID: project2.id,
                    expectedSourceProjectID: project1.id,
                    hasExpectedSourceProject: true,
                    expectedSourceRevision: 1,
                    expectedTargetRevision: project2.revision
                ),
                for: alicePrincipal
            )
        }

        // Valid atomic move moves member from project1 -> project2 and bumps both revisions
        let moved = try await service.assignProjectMember(
            AssignWorkspaceProjectMemberRequest(
                hostID: hostA,
                paneID: pane1,
                targetProjectID: project2.id,
                expectedSourceProjectID: project1.id,
                hasExpectedSourceProject: true,
                expectedSourceRevision: p1AfterAssign.revision,
                expectedTargetRevision: project2.revision
            ),
            for: alicePrincipal
        )
        let p1AfterMove = try #require(moved.snapshot.project(id: project1.id))
        let p2AfterMove = try #require(moved.snapshot.project(id: project2.id))
        #expect(p1AfterMove.members.isEmpty)
        #expect(p1AfterMove.revision == 3)
        #expect(p2AfterMove.members.count == 1)
        #expect(p2AfterMove.revision == 2)

        // Delete project2 detaches member cleanly without errors
        let deleted = try await service.deleteProject(
            id: project2.id,
            expectedRevision: p2AfterMove.revision,
            for: alicePrincipal
        )
        #expect(deleted.snapshot.projects.map(\.id) == [project1.id])
    }

    @Test("HTTP /api/projects works in metered mode and returns 501 in open mode")
    func httpRoutesMeteredAndOpen() async throws {
        // Open mode returns 501 unsupported
        let openApp = try await Application.make(.testing)
        do {
            try await configure(openApp, env: ["RELAY_ACCESS_MODE": "open"])
            try await openApp.test(.GET, "api/projects") { res in
                #expect(res.status == .notImplemented)
                let decoded = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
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
            try await meteredApp.test(.GET, "api/projects") { res in
                #expect(res.status == .unauthorized)
            }

            // Create two projects
            var firstID = UUID()
            var secondID = UUID()
            try await meteredApp.test(.POST, "api/projects", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceProjectRequest(name: "Core")))
            }) { res in
                #expect(res.status == .created)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                firstID = try #require(reply.project?.id)
            }
            try await meteredApp.test(.POST, "api/projects", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceProjectRequest(name: "Mobile")))
            }) { res in
                #expect(res.status == .created)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                secondID = try #require(reply.project?.id)
            }

            // Reorder projects
            try await meteredApp.test(.POST, "api/projects/reorder", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(ReorderWorkspaceProjectsRequest(orderedProjectIDs: [secondID, firstID])))
            }) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.projects.map(\.id) == [secondID, firstID])
            }

            // List reflects persisted state
            var currentFirstRevision = 0
            try await meteredApp.test(.GET, "api/projects", headers: headers) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.projects.map(\.name) == ["Mobile", "Core"])
                #expect(reply.snapshot.accountID == key.accountID)
                currentFirstRevision = try #require(reply.snapshot.project(id: firstID)?.revision)
            }

            // PATCH updates name + emoji and rejects stale expectedRevision with 409 (#20)
            var patchedRevision = 0
            try await meteredApp.test(.PATCH, "api/projects/\(firstID.uuidString)", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(
                    UpdateWorkspaceProjectRequest(name: "Core Platform", emoji: "🚀", expectedRevision: currentFirstRevision)
                ))
            }) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.project?.name == "Core Platform")
                #expect(reply.project?.emoji == "🚀")
                patchedRevision = try #require(reply.project?.revision)
            }
            try await meteredApp.test(.PATCH, "api/projects/\(firstID.uuidString)", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(
                    UpdateWorkspaceProjectRequest(name: "Stale Update", expectedRevision: currentFirstRevision)
                ))
            }) { res in
                #expect(res.status == .conflict)
            }

            // POST /api/projects/members/assign atomically assigns & moves members
            let hostID = UUID()
            let paneID = UUID()
            try await meteredApp.test(.POST, "api/projects/members/assign", headers: headers, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(
                    AssignWorkspaceProjectMemberRequest(
                        hostID: hostID,
                        paneID: paneID,
                        targetProjectID: firstID,
                        expectedSourceProjectID: nil,
                        hasExpectedSourceProject: true
                    )
                ))
            }) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.project(containing: AgentID(hostID: hostID, paneID: paneID))?.id == firstID)
                patchedRevision = try #require(reply.snapshot.project(id: firstID)?.revision)
            }

            // DELETE detaches member cleanly and removes the project
            try await meteredApp.test(.DELETE, "api/projects/\(firstID.uuidString)?expectedRevision=\(patchedRevision)", headers: headers) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.projects.map(\.id) == [secondID])
            }

            // Disabled account receives 403 Forbidden
            let adminService = try #require(meteredApp.relayAccess)
            try await adminService.setAccount(account: key.accountID, enabled: false)
            try await meteredApp.test(.GET, "api/projects", headers: headers) { res in
                #expect(res.status == .forbidden)
            }
        } catch {
            try await meteredApp.asyncShutdown()
            throw error
        }
        try await meteredApp.asyncShutdown()
    }

    @Test("X-CtrlX-Expected-Account blocks cross-account writes before touching SQLite while allowing matching or omitted headers (#12-1)")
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

            // Preserved path 1: legacy client omitting X-CtrlX-Expected-Account succeeds.
            try await app.test(.POST, "api/projects", headers: headersY, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceProjectRequest(name: "Y Existing")))
            }) { res in
                #expect(res.status == .created)
            }

            // Cross-account write: Bearer token is Y, expected account header is X -> 403 and ZERO DB write in Y or X!
            var mismatchedHeaders = headersY
            mismatchedHeaders.replaceOrAdd(name: "X-CtrlX-Expected-Account", value: keyX.accountID)
            try await app.test(.POST, "api/projects", headers: mismatchedHeaders, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceProjectRequest(name: "Should Not Write Into Y")))
            }) { res in
                #expect(res.status == .forbidden)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.error?.code == .unauthorized)
            }
            try await app.test(.GET, "api/projects", headers: mismatchedHeaders) { res in
                #expect(res.status == .forbidden)
            }

            // Verify both accounts' snapshots remain completely clean.
            try await app.test(.GET, "api/projects", headers: headersY) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.projects.map(\.name) == ["Y Existing"])
            }
            try await app.test(.GET, "api/projects", headers: headersX) { res in
                #expect(res.status == .ok)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.projects.isEmpty)
            }

            // Preserved path 2: matching X-CtrlX-Expected-Account header succeeds cleanly.
            var matchingHeadersY = headersY
            matchingHeadersY.replaceOrAdd(name: "X-CtrlX-Expected-Account", value: keyY.accountID)
            try await app.test(.POST, "api/projects", headers: matchingHeadersY, beforeRequest: { req in
                req.body = ByteBuffer(data: try makeEncoder().encode(CreateWorkspaceProjectRequest(name: "Y Verified")))
            }) { res in
                #expect(res.status == .created)
                let reply = try makeDecoder().decode(WorkspaceProjectsResponse.self, from: Data(buffer: res.body))
                #expect(reply.snapshot.projects.map(\.name) == ["Y Existing", "Y Verified"])
            }
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private func createLegacySQLiteDatabase(at url: URL, userVersion: Int, includeRateLimit: Bool) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            throw URLError(.cannotCreateFile)
        }
        defer { sqlite3_close(db) }
        let rateLimitColumn = includeRateLimit ? ", rate_limit_bps INTEGER NOT NULL DEFAULT 2500000 CHECK(rate_limit_bps>0)" : ""
        let sql = """
        CREATE TABLE accounts(id TEXT PRIMARY KEY,name TEXT NOT NULL UNIQUE,enabled INTEGER NOT NULL DEFAULT 1,monthly_bytes INTEGER NOT NULL CHECK(monthly_bytes>=0),revision INTEGER NOT NULL DEFAULT 0\(rateLimitColumn));
        CREATE TABLE credentials(hash TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),pair_id TEXT,role TEXT NOT NULL CHECK(role IN ('account','host','viewer')),device_id TEXT);
        CREATE TABLE access_pairs(id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),code_hash TEXT UNIQUE,expires_at INTEGER NOT NULL,registration TEXT NOT NULL,pair_json TEXT);
        CREATE TABLE usage(account_id TEXT NOT NULL REFERENCES accounts(id),period TEXT NOT NULL,base_bytes INTEGER NOT NULL CHECK(base_bytes>=0),extra_bytes INTEGER NOT NULL DEFAULT 0 CHECK(extra_bytes>=0),used_bytes INTEGER NOT NULL DEFAULT 0 CHECK(used_bytes>=0 AND used_bytes<=base_bytes+extra_bytes),PRIMARY KEY(account_id,period));
        CREATE TABLE adjustments(request_id TEXT PRIMARY KEY,account_id TEXT NOT NULL REFERENCES accounts(id),period TEXT NOT NULL,bytes INTEGER NOT NULL CHECK(bytes>0),reason TEXT NOT NULL,created_at INTEGER NOT NULL);
        PRAGMA user_version=\(userVersion);
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw URLError(.cannotWriteToFile)
        }
    }
}
