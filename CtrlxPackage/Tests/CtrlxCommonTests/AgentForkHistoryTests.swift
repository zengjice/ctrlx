import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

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
