import CtrlxCommon
import Foundation
import Testing
@testable import CtrlxServerFeature

struct WorkspaceRecoveryStoreTests {
    static func snapshot() -> WorkspaceRecoverySnapshot {
        let pane = WorkspaceRecoveryPane(id: UUID(), runtimeID: "%1", directory: "/tmp")
        let window = WorkspaceRecoveryWindow(
            id: UUID(), runtimeID: "@1", index: 0, name: "terminal", selectedPaneID: pane.id,
            layout: .pane(pane.id, width: 120, height: 40), panes: [pane]
        )
        let session = WorkspaceRecoverySession(id: UUID(), runtimeID: "$1", name: "project", selectedWindowID: window.id, windows: [window])
        return WorkspaceRecoverySnapshot(hostID: UUID(), bootID: "boot-a", serverID: "server-a", sessions: [session])
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-recovery-store-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Version one snapshots migrate explicitly without losing their terminals")
    func migrateVersionOne() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var old = Self.snapshot()
        old.schemaVersion = 1
        try JSONEncoder().encode(old).write(to: dir.appendingPathComponent("workspace.json"))
        let loaded = try #require(await WorkspaceRecoveryStore.diskBacked(directory: dir).load())
        #expect(loaded.schemaVersion == WorkspaceRecoverySnapshot.currentVersion)
        #expect(loaded.sessions == old.sessions)
        #expect(loaded.independentFileTabs == nil)
    }

    @Test("Legacy independent Files recover and save under the original snapshot key")
    func legacyResourceRoomRoundTrip() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("workspace.json")
        let roomID = UUID()
        let fileID = UUID()
        let legacy = Data("""
        {
          "schemaVersion": 2, "generation": 1, "savedAt": 0, "hostID": "\(UUID())", "bootID": "boot-a",
          "sessions": [], "sessionOrder": [], "scenes": [], "drafts": [], "fileTabs": [],
          "resourceSessions": [{"id": "\(roomID)", "name": "project", "directory": "/tmp/project"}],
          "independentFileTabs": [{
            "id": "\(fileID)", "resourceSessionID": "\(roomID)", "sessionName": "project",
            "group": "human", "isPrimary": true, "initialDirectory": "/tmp/project"
          }]
        }
        """.utf8)
        try legacy.write(to: file)

        let store = WorkspaceRecoveryStore.diskBacked(directory: dir)
        var loaded = try #require(await store.load())
        #expect(loaded.resourceRooms?.map(\.id) == [roomID])
        #expect(loaded.independentFileTabs?.map(\.id) == [fileID])
        #expect(loaded.independentFileTabs?.first?.resourceSessionID == roomID)

        loaded.bootID = "boot-b"
        let saved = try await store.save(loaded)
        let encoded = try Data(contentsOf: file)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["resourceSessions"] != nil)
        #expect(json["resourceRooms"] == nil)
        #expect(try await WorkspaceRecoveryStore.diskBacked(directory: dir).load() == saved)
    }

    @MainActor
    @Test("Orbie ownership is optional in old snapshots and retained through partial recovery")
    func orbieOwnershipCompatibilityAndPartialRecovery() async throws {
        var original = Self.snapshot()
        let data = try JSONEncoder().encode(original)
        #expect(!String(decoding: data, as: UTF8.self).contains("orbieHostID"))
        #expect(try JSONDecoder().decode(WorkspaceRecoverySnapshot.self, from: data).sessions[0].orbieHostID == nil)
        original.sessions[0].orbieHostID = original.hostID
        let store = WorkspaceRecoveryStore.inMemory()
        let saved = try await store.save(original)
        #expect(try await store.load()?.sessions[0].orbieHostID == original.hostID)
        for liveOwner in [nil, UUID()] {
            var live = saved.sessions[0]
            live.orbieHostID = liveOwner
            let merged = WorkspaceRecoveryController.mergingPartial(source: saved.sessions, live: .init(serverID: "new-server", sessions: [live]))
            #expect(merged[0].orbieHostID == original.hostID)
        }
        var duplicate = original
        var other = original.sessions[0]
        other.id = UUID()
        other.name = "another owner"
        duplicate.sessions.append(other)
        #expect(throws: WorkspaceRecoveryError.self) { try duplicate.validate() }
    }

    @Test("Snapshots survive restart and keep the preceding complete generation")
    func backupAndDeduplication() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = WorkspaceRecoveryStore.diskBacked(directory: dir)
        let first = try await store.save(Self.snapshot())
        var unchanged = first
        unchanged.savedAt = .distantFuture
        unchanged.generation = 999
        #expect(try await store.save(unchanged) == first)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("workspace.previous.json").path))
        var changed = first
        changed.sessions[0].name = "renamed"
        let second = try await store.save(changed)
        #expect(second.generation == first.generation + 1)
        let backup = try JSONDecoder().decode(WorkspaceRecoverySnapshot.self, from: Data(contentsOf: dir.appendingPathComponent("workspace.previous.json")))
        #expect(backup == first)
        #expect(try await WorkspaceRecoveryStore.diskBacked(directory: dir).load() == second)
    }

    @Test("Corrupt and unsupported snapshots block replacement and preserve both files", arguments: [false, true])
    func invalidDiskState(unknownVersion: Bool) async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var snapshot = Self.snapshot()
        snapshot.schemaVersion = 999
        let invalid = try unknownVersion ? JSONEncoder().encode(snapshot) : Data("broken".utf8)
        let file = dir.appendingPathComponent("workspace.json")
        let backup = dir.appendingPathComponent("workspace.previous.json")
        try invalid.write(to: file)
        try Data("last complete snapshot".utf8).write(to: backup)
        let store = WorkspaceRecoveryStore.diskBacked(directory: dir)
        await #expect(throws: (any Error).self) { try await store.load() }
        await #expect(throws: (any Error).self) { try await store.save(Self.snapshot()) }
        #expect(try Data(contentsOf: file) == invalid)
        #expect(try String(contentsOf: backup, encoding: .utf8) == "last complete snapshot")
    }

    @Test("A failed write leaves the previous in-memory and disk generation usable")
    func failedWrite() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = WorkspaceRecoveryStore.diskBacked(directory: dir)
        let saved = try await store.save(Self.snapshot())
        let backup = dir.appendingPathComponent("workspace.previous.json")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        var next = saved
        next.sessions[0].name = "new name"
        await #expect(throws: (any Error).self) { try await store.save(next) }
        #expect(try await store.load() == saved)
        #expect(try await WorkspaceRecoveryStore.diskBacked(directory: dir).load() == saved)
    }

    @Test("Malformed identities and layouts cannot replace a valid snapshot")
    func invalidModel() async throws {
        let original = Self.snapshot()
        let store = WorkspaceRecoveryStore.inMemory(original)
        var duplicate = original
        duplicate.sessions.append(original.sessions[0])
        await #expect(throws: WorkspaceRecoveryError.self) { try await store.save(duplicate) }
        var mismatch = original
        mismatch.sessions[0].windows[0].layout = .pane(UUID(), width: 120, height: 40)
        await #expect(throws: WorkspaceRecoveryError.self) { try await store.save(mismatch) }
        #expect(try await store.load() == original)
    }

    @Test("Shared window links allow different indices but reject conflicting contents and pane ownership")
    func sharedWindowValidation() async throws {
        var snapshot = Self.snapshot()
        var linked = snapshot.sessions[0]
        linked.id = UUID()
        linked.runtimeID = "$2"
        linked.name = "linked"
        linked.windows[0].index = 7
        snapshot.sessions.append(linked)
        let store = WorkspaceRecoveryStore.inMemory()
        let saved = try await store.save(snapshot)
        #expect(try await store.load() == saved)
        var conflicting = snapshot
        conflicting.sessions[1].windows[0].panes[0].unavailableAgentReason = "Different Agent description"
        await #expect(throws: WorkspaceRecoveryError.self) { try await store.save(conflicting) }
        conflicting = snapshot
        conflicting.sessions[1].windows[0].runtimeID = "@99"
        await #expect(throws: WorkspaceRecoveryError.self) { try await store.save(conflicting) }
        conflicting = snapshot
        conflicting.sessions[1].windows[0].id = UUID()
        conflicting.sessions[1].selectedWindowID = conflicting.sessions[1].windows[0].id
        await #expect(throws: WorkspaceRecoveryError.self) { try await store.save(conflicting) }
        #expect(try await store.load() == saved)
    }

    @Test("Nested tmux layouts remap every leaf identity and preserve split geometry")
    func remapLayout() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let layout = WorkspaceRecoveryLayout.horizontal([
            .pane(a, width: 59, height: 40),
            .vertical([.pane(b, width: 60, height: 19), .pane(c, width: 60, height: 20)], width: 60, height: 40),
        ], width: 120, height: 40)
        #expect(layout.isValid)
        let removed = try #require(layout.removing([a, b]))
        #expect(removed == .pane(c, width: 120, height: 40))
        #expect(layout.removing([b])?.isValid == true)
        #expect(layout.removing([a, b, c]) == nil)
        let encoded = try layout.tmuxLayout(panes: [a: "%41", b: "%2", c: "%999"])
        let parsed = try #require(TmuxLayoutParser.parse(encoded))
        #expect(try WorkspaceRecoveryLayout(parsed, identities: ["%41": a, "%2": b, "%999": c]) == layout)
        #expect(throws: WorkspaceRecoveryError.self) { try layout.tmuxLayout(panes: [a: "%41"]) }
        #expect(throws: WorkspaceRecoveryError.self) { try WorkspaceRecoveryLayout(parsed, identities: ["%41": a]) }
    }
}
