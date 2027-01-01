import ConcurrencyExtras
import CtrlxNetworking
import Darwin
import Foundation
import Testing
@testable import CtrlxCore

struct AgentForkHistoryTests {
    @Test("History lookup selects the exact conversation's config root for both Agents")
    func exactHistory() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fork-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let id = UUID().uuidString.lowercased()
        let codex = fixture.appendingPathComponent("custom codex")
        let claude = fixture.appendingPathComponent("custom claude")
        for file in [codex.appendingPathComponent("sessions/2026/09/rollout-date-\(id).jsonl"), claude.appendingPathComponent("projects/-repo/\(id).jsonl")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let client = AgentForkHistoryClient.liveValue
        #expect(try await client.root(id, [fixture.path, codex.path], .codex) == codex.resolvingSymlinksInPath().path)
        #expect(try await client.root(id, [fixture.path, claude.path], .claude) == claude.resolvingSymlinksInPath().path)
        await #expect(throws: AgentForkError.self) { try await client.root(UUID().uuidString, [codex.path], .codex) }
        await #expect(throws: AgentForkError.self) { try await client.root("--last", [codex.path], .codex) }
        let duplicate = fixture.appendingPathComponent("other/projects/-repo/\(id).jsonl")
        try FileManager.default.createDirectory(at: duplicate.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: duplicate)
        await #expect(throws: AgentForkError.self) { try await client.root(id, [claude.path, fixture.appendingPathComponent("other").path], .claude) }
        // The same root listed twice is not a second conversation.
        #expect(try await client.root(id, [claude.path, claude.path], .claude) == claude.resolvingSymlinksInPath().path)
        let located = try await client.locate(id, [claude.path], .claude)
        #expect(located.root == claude.resolvingSymlinksInPath().path)
        #expect(located.filePath == claude.appendingPathComponent("projects/-repo/\(id).jsonl").resolvingSymlinksInPath().path)

        // Two matching files under the same root are rejected as ambiguous.
        let sameRootDuplicate = claude.appendingPathComponent("projects/-other/\(id).jsonl")
        try FileManager.default.createDirectory(at: sameRootDuplicate.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: sameRootDuplicate)
        await #expect(throws: AgentForkError.self) { try await client.locate(id, [claude.path], .claude) }
    }

    @Test("History lookup ignores empty/relative roots, rejects symlinked storage escaping root, and skips dangling symlinks")
    func ignoresEmptyRootsSymlinkEscapesAndDanglingLinks() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fork-history-sec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let id = UUID().uuidString.lowercased()
        let validRoot = fixture.appendingPathComponent("valid")
        let validFile = validRoot.appendingPathComponent("projects/-repo/\(id).jsonl")
        try FileManager.default.createDirectory(at: validFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: validFile)

        // Root with a dangling matching symlink must not abort lookup of the valid root.
        let danglingRoot = fixture.appendingPathComponent("dangling")
        let danglingDir = danglingRoot.appendingPathComponent("projects/-repo")
        try FileManager.default.createDirectory(at: danglingDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: danglingDir.appendingPathComponent("\(id).jsonl").path,
            withDestinationPath: fixture.appendingPathComponent("does-not-exist.jsonl").path
        )

        // Root whose `projects` directory is a symlink escaping outside that root must be ignored.
        let escapedTarget = fixture.appendingPathComponent("outside-projects/-repo/\(id).jsonl")
        try FileManager.default.createDirectory(at: escapedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: escapedTarget)
        let escapingRoot = fixture.appendingPathComponent("escaping")
        try FileManager.default.createDirectory(at: escapingRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: escapingRoot.appendingPathComponent("projects").path,
            withDestinationPath: fixture.appendingPathComponent("outside-projects").path
        )

        let client = AgentForkHistoryClient.liveValue
        let located = try await client.locate(id, ["", "relative/path", danglingRoot.path, escapingRoot.path, validRoot.path], .claude)
        #expect(located.root == validRoot.resolvingSymlinksInPath().path)
        #expect(located.filePath == validFile.resolvingSymlinksInPath().path)

        await #expect(throws: AgentForkError.self) {
            _ = try await client.locate(id, [escapingRoot.path], .claude)
        }
    }

    @Test("Incremental directory index reuses unchanged subdirectories and detects additions, duplicates, deletions, case, and errors")
    func incrementalDirectoryIndexSemantics() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fork-history-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let rootA = fixture.appendingPathComponent("root-a")
        let rootB = fixture.appendingPathComponent("root-b")
        let day1 = rootA.appendingPathComponent("sessions/2026/12/30")
        let day2 = rootA.appendingPathComponent("sessions/2026/12/31")
        try FileManager.default.createDirectory(at: day1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: day2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB.appendingPathComponent("sessions/2026/12/31"), withIntermediateDirectories: true)

        let id1 = UUID().uuidString.lowercased()
        let id2 = UUID().uuidString.lowercased()
        let idUpper = UUID().uuidString.uppercased()
        let hiddenID = UUID().uuidString.lowercased()

        let file1 = day1.appendingPathComponent("rollout-2026-12-30-\(id1).jsonl")
        let fileUpper = day2.appendingPathComponent("ROLLOUT-2026-12-31-\(idUpper).JSONL")
        let hiddenFile = day2.appendingPathComponent(".rollout-\(hiddenID).jsonl")
        let hiddenDir = day2.appendingPathComponent(".hidden")
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try Data().write(to: file1)
        try Data().write(to: fileUpper)
        try Data().write(to: hiddenFile)
        try Data().write(to: hiddenDir.appendingPathComponent("rollout-\(hiddenID).jsonl"))
        try Data().write(to: day2.appendingPathComponent("unrelated.txt"))

        let resolver = AgentForkHistoryResolver()
        let client = AgentForkHistoryClient.liveCached(resolver: resolver)

        // First lookup populates the directory index.
        let found1 = try await client.locate(id1, [rootA.path, rootB.path], .codex)
        #expect(found1.filePath == file1.resolvingSymlinksInPath().path)
        let afterCold = await resolver.metrics()
        #expect(afterCold.directoryReads > 0)

        // Second lookup on unchanged tree hits directory cache with zero new readdirs.
        let foundUpper = try await client.locate(idUpper.lowercased(), [rootA.path, rootB.path], .codex)
        #expect(foundUpper.filePath == fileUpper.resolvingSymlinksInPath().path)
        let afterWarm = await resolver.metrics()
        #expect(afterWarm.directoryReads == afterCold.directoryReads)
        #expect(afterWarm.directoryCacheHits > afterCold.directoryCacheHits)

        // Hidden files and hidden directories remain ignored.
        await #expect(throws: AgentForkError.self) {
            _ = try await client.locate(hiddenID, [rootA.path], .codex)
        }

        // Adding a new file in day2 updates only day2's mtime and is immediately discovered.
        let file2 = day2.appendingPathComponent("rollout-2026-12-31-\(id2).jsonl")
        try Data().write(to: file2)
        let found2 = try await client.locate(id2, [rootA.path, rootB.path], .codex)
        #expect(found2.filePath == file2.resolvingSymlinksInPath().path)
        let afterAdd = await resolver.metrics()
        #expect(afterAdd.directoryReads == afterWarm.directoryReads + 1)

        // Adding a duplicate in another root must trigger ambiguity even with a warm cache.
        let dupInRootB = rootB.appendingPathComponent("sessions/2026/12/31/rollout-\(id1).jsonl")
        try Data().write(to: dupInRootB)
        await #expect(throws: AgentForkError.self) {
            _ = try await client.locate(id1, [rootA.path, rootB.path], .codex)
        }
        try FileManager.default.removeItem(at: dupInRootB)

        // Deleting a file invalidates that directory and reports historyMissing.
        try FileManager.default.removeItem(at: file2)
        do {
            _ = try await client.locate(id2, [rootA.path], .codex)
            Issue.record("Expected historyMissing error after deleting file2")
        } catch let error as AgentForkError {
            #expect(error.reason == .historyMissing)
        }

        // Scan error (unreadable subdirectory) fails without caching a poisoned result.
        let restricted = rootA.appendingPathComponent("sessions/2026/12/restricted")
        try FileManager.default.createDirectory(at: restricted, withIntermediateDirectories: true)
        let restrictedID = UUID().uuidString.lowercased()
        let restrictedFile = restricted.appendingPathComponent("rollout-\(restrictedID).jsonl")
        try Data().write(to: restrictedFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restricted.path) }

        await #expect(throws: AgentForkError.self) {
            _ = try await client.locate(restrictedID, [rootA.path], .codex)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restricted.path)
        let recovered = try await client.locate(restrictedID, [rootA.path], .codex)
        #expect(recovered.filePath == restrictedFile.resolvingSymlinksInPath().path)
    }

    @Test("R02: Storage path replaced by a regular file and DT_UNKNOWN probe errors throw non-historyMissing errors without poisoning cache")
    func storageFileReplacementAndUnknownEntryProbeFailure() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fork-history-r02-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let id = UUID().uuidString.lowercased()

        // 1. Storage path replaced by a regular file (ENOTDIR) must fail with reason == nil (NOT .historyMissing).
        let fileRoot = fixture.appendingPathComponent("file-root")
        try FileManager.default.createDirectory(at: fileRoot, withIntermediateDirectories: true)
        let storageFile = fileRoot.appendingPathComponent("sessions")
        try Data("not a directory".utf8).write(to: storageFile)

        let resolver = AgentForkHistoryResolver()
        let client = AgentForkHistoryClient.liveCached(resolver: resolver)
        do {
            _ = try await client.locate(id, [fileRoot.path], .codex)
            Issue.record("Expected inspection error when storage path is a regular file")
        } catch let error as AgentForkError {
            #expect(error.reason == nil)
        }

        // Restoring storage path to a directory with the history file recovers cleanly on the next scan.
        try FileManager.default.removeItem(at: storageFile)
        let restoredFile = fileRoot.appendingPathComponent("sessions/2026/rollout-\(id).jsonl")
        try FileManager.default.createDirectory(at: restoredFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: restoredFile)
        let afterRestore = try await client.locate(id, [fileRoot.path], .codex)
        #expect(afterRestore.filePath == restoredFile.resolvingSymlinksInPath().path)

        // 2. DT_UNKNOWN child probe error (e.g., EIO) must propagate error without caching parent, then recover when probe succeeds.
        let probeRoot = fixture.appendingPathComponent("probe-root")
        let nestedDir = probeRoot.appendingPathComponent("sessions/sub")
        let nestedFile = nestedDir.appendingPathComponent("rollout-\(id).jsonl")
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data().write(to: nestedFile)

        let injectProbeError = LockIsolated(true)
        let unknownResolver = AgentForkHistoryResolver { path, _ in
            if injectProbeError.value, path.hasSuffix("/sub") {
                return .error(EIO)
            }
            return AgentForkHistoryResolver.defaultProbeEntryKind(path: path, reportedType: DT_UNKNOWN)
        }
        let unknownClient = AgentForkHistoryClient.liveCached(resolver: unknownResolver)
        do {
            _ = try await unknownClient.locate(id, [probeRoot.path], .codex)
            Issue.record("Expected inspection error when DT_UNKNOWN child probe fails with EIO")
        } catch let error as AgentForkError {
            #expect(error.reason == nil)
        }

        // Parent directory must NOT have been cached as empty/incomplete; recovery rescans and finds the nested file.
        injectProbeError.setValue(false)
        let recoveredNested = try await unknownClient.locate(id, [probeRoot.path], .codex)
        #expect(recoveredNested.filePath == nestedFile.resolvingSymlinksInPath().path)
        let metricsAfterRecover = await unknownResolver.metrics()
        #expect(metricsAfterRecover.directoryCacheHits == 0)
        // Subsequent lookup on unchanged tree now hits the warm cache.
        _ = try await unknownClient.locate(id, [probeRoot.path], .codex)
        let metricsAfterWarm = await unknownResolver.metrics()
        #expect(metricsAfterWarm.directoryCacheHits > 0)
    }

    @Test("Cancelled history lookup propagates CancellationError")
    func propagatesCancellation() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-fork-history-cancel-\(UUID().uuidString)")
        let dir = fixture.appendingPathComponent("sessions/2026")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let resolver = AgentForkHistoryResolver()
        let client = AgentForkHistoryClient.liveCached(resolver: resolver)
        let id = UUID().uuidString.lowercased()

        let task = Task {
            try await client.locate(id, [fixture.path], .codex)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @MainActor
    @Test("Viewer Fork capability is explicit and cleared on downgrade/disconnect")
    func viewerCapability() {
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: [:], supportsAgentFork: true))
        #expect(store.hostsSupportingAgentFork.contains("host"))
        store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: [:]))
        #expect(!store.hostsSupportingAgentFork.contains("host"))
        store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: [:], supportsAgentFork: true))
        store.clearRooms(for: "host")
        #expect(!store.hostsSupportingAgentFork.contains("host"))
    }

    @MainActor
    @Test("Viewer Handoff capability is explicit and cleared on downgrade/disconnect")
    func viewerHandoffCapability() {
        let store = RoomStore()
        store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: [:], supportsAgentHandoff: true))
        #expect(store.hostsSupportingAgentHandoff.contains("host"))
        store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: [:]))
        #expect(!store.hostsSupportingAgentHandoff.contains("host"))
        store.handleStateUpdate(SessionStateMessage(pairId: "host", paneStates: [:], supportsAgentHandoff: true))
        store.clearRooms(for: "host")
        #expect(!store.hostsSupportingAgentHandoff.contains("host"))
    }
}
