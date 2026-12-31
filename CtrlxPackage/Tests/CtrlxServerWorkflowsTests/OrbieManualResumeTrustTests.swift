import CtrlxServerWorkflowsTestSupport
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct OrbieManualResumeTrustTests {
    private func menu(_ directory: String) -> AgentWorkflowTerminalCapture {
        .init(ansi: """
        Folder access
        \(directory)
        Trust this folder? Codex can read, edit, and run files here, subject to your permission settings.
        Folder settings can run code automatically, even without a model request. Continue
        only if you trust these files. Your trust decision will be saved.
        › 1. Trust and continue
        2. Back to Agent Command Center
        enter continue · esc back · ⌃c quit
        """ + String(repeating: "\n", count: 20), width: 212, height: 20, cursorX: 0, cursorY: 0, cursorVisible: false, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex")
    }

    @Test(arguments: [
        "resume", "empty-role-conversation", "refreshed-role", "disabled", "ordinary", "wrong-process", "wrong-conversation",
        "shared", "acl", "symlink", "parent-shared", "parent-acl", "became-shared", "added-acl", "replaced-folder",
        "disabled-after-capture", "disabled-at-launch", "setup-again", "other-native-session", "changed-screen", "copy-mode",
        "human-input", "replaced-process", "lost-receipt", "expired-at-launch", "unarmed",
    ])
    func manualResumeConfirmsOnlyThePinnedOrbie(_ scenario: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let store = OrbieStore(paths: f.paths, hostID: f.hostID)
        let directory = try await store.prepareDirectory()
        let created = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: directory)
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: created.sessionID, windowID: created.windowID, paneID: created.paneID)
        f.observations[0].workspacePane = workspace
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let pane = PaneState(
            paneId: original.paneID,
            sessionName: "Orbie",
            tmuxWindowId: "@0",
            currentPath: directory,
            agentSession: .init(paneId: original.paneID, pluginID: "codex"),
            claudeSessionID: original.conversationID,
            workspaceIdentity: workspace
        )
        let source = try #require(AgentForkSource(pane: pane))
        let proof = AgentSessionIdentity(source: source, processID: String(original.processID), runtimeID: original.processRuntimeID)
        var role = OrbieRecord(hostID: f.hostID)
        role.enabled = scenario != "disabled"
        role.creation = .init(id: UUID(), pluginID: "codex", providerID: nil, directory: directory, pane: workspace)
        role.binding = original
        if scenario == "empty-role-conversation" {
            role.binding?.conversationID = ""
        }
        if scenario == "ordinary" {
            role.creation?.pane?.paneID = UUID()
        }
        if scenario == "wrong-process" {
            var changed = f.observations[0]
            changed.processRuntimeID = "other"
            role.binding = changed.instance(hostID: f.hostID, id: original.id)
        }
        if scenario == "wrong-conversation" {
            role.binding?.conversationID = UUID().uuidString
        }
        try await store.save(role)

        func grantACL(_ path: String) async throws {
            let result = try await withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                try await ProcessRunner.liveValue.run("/bin/chmod", ["+a", "everyone allow add_file,add_subdirectory", path], nil, 5)
            }
            try #require(result.isSuccess)
        }
        let parent = f.paths.orbieDirectory.deletingLastPathComponent().path
        if scenario == "shared" || scenario == "parent-shared" {
            try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: scenario == "shared" ? directory : parent)
        }
        if scenario == "acl" || scenario == "parent-acl" {
            try await grantACL(scenario == "acl" ? directory : parent)
        }
        if scenario == "symlink" {
            let moved = f.root.appendingPathComponent("moved")
            try FileManager.default.moveItem(atPath: directory, toPath: moved.path)
            try FileManager.default.createSymbolicLink(atPath: directory, withDestinationPath: moved.path)
        }

        let trust = try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            try await OrbieResumeFolderTrust.prepare(proof, store: store, currentRecord: { role })
        }
        let rejectedBeforeExit = ["disabled", "ordinary", "wrong-process", "wrong-conversation", "shared", "acl", "symlink", "parent-shared", "parent-acl"].contains(scenario)
        #expect((trust == nil) == rejectedBeforeExit)
        if rejectedBeforeExit {
            try await f.cleanup()
            return
        }
        let trustContext = try #require(trust)
        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed"
        let resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        if scenario == "refreshed-role" {
            role.binding = resumed
            role.binding?.conversationID = ""
            try await store.save(role)
        }
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID,
            workspacePane: workspace,
            detected: .init(path: directory, pluginID: "codex", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        let sends = LockIsolated(0)
        var reads = 0
        var failures = 0
        let claim = f.gate.claim(paneID: original.paneID)
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: ["resume", scenario == "other-native-session" ? UUID().uuidString : original.conversationID, "-C", directory])
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in resumed.processRuntimeID }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { sends.withValue { $0 += 1 } }
                if scenario == "lost-receipt" {
                    throw AgentRestartError("Unknown receipt")
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: f.hostID, gate: f.gate, timeout: .milliseconds(200), pollInterval: .milliseconds(1),
                provider: { _ in CodexPluginCore() }, capture: { _ in
                    reads += 1
                    if reads == 2 {
                        if scenario == "became-shared" {
                            try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: directory)
                        }
                        if scenario == "added-acl" {
                            try await grantACL(directory)
                        }
                        if scenario == "replaced-folder" {
                            try FileManager.default.moveItem(atPath: directory, toPath: f.root.appendingPathComponent("old").path)
                            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                        }
                        if scenario == "disabled-after-capture" {
                            role.enabled = false
                            try await store.save(role)
                        }
                    }
                    if scenario == "human-input", reads == 2 {
                        _ = f.gate.admitEdit(paneID: original.paneID)
                    }
                    var screen = menu(directory)
                    if scenario == "changed-screen", reads == 2 {
                        screen = menu("/other")
                    }
                    if scenario == "copy-mode", reads == 2 {
                        screen = .init(ansi: screen.ansi, width: screen.width, height: screen.height, cursorX: screen.cursorX, cursorY: screen.cursorY, cursorVisible: false, bracketedPaste: true, inCopyMode: true, foregroundCommand: "codex")
                    }
                    if scenario == "replaced-process", reads > 1 {
                        let changed = try #require(AgentProcessBinding(
                            paneID: resumed.paneID,
                            workspacePane: workspace,
                            detected: .init(path: directory, pluginID: "codex", processIDs: ["999"]),
                            runtimeID: { _ in "different" }
                        ))
                        return .init(binding: changed, directory: directory, terminal: screen)
                    }
                    return .init(binding: process, directory: directory, terminal: screen)
                }, validate: { _ in }, send: { action, screen, claim, checkWrite in
                    #expect(action == .trustFolder)
                    if scenario == "disabled-at-launch" {
                        role.enabled = false
                    }
                    if scenario == "setup-again" {
                        role.creation = .init(id: UUID(), pluginID: "codex", providerID: nil, directory: directory, pane: workspace)
                    }
                    if scenario == "expired-at-launch" {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    try await action.send(screen, tmuxService: TmuxService(), gate: f.gate, claim: claim, checkWrite: checkWrite)
                }, onFailure: { _ in failures += 1 }
            )
            monitor.start(workspace: workspace, directory: directory, claim: claim, previousRuntime: original.processRuntimeID, pluginID: "codex", folderTrust: scenario == "unarmed" ? nil : trustContext)
            await monitor.wait(paneID: original.paneID)
            await monitor.shutdown()
        }
        let sent = ["resume", "empty-role-conversation", "refreshed-role", "lost-receipt"].contains(scenario)
        #expect(sends.value == (sent ? 1 : 0))
        #expect(failures == (["human-input", "lost-receipt"].contains(scenario) ? 1 : 0))
        try await f.cleanup()
    }
}
