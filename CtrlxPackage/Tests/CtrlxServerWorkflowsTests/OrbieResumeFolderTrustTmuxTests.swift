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
struct OrbieResumeFolderTrustTmuxTests {
    @Test(arguments: ["confirm", "revoke", "copy-mode", "ordinary"])
    func privateTerminalReceivesAtMostOneConfirmation(_ scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-trust-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try #require(TmuxBinaryLocator.liveValue.find())
        let socket = root.appendingPathComponent("tmux.sock").path
        let runner = ProcessRunner.liveValue
        func tmux(_ args: [String]) async throws -> String {
            let result = try await runner.run(binary, ["-S", socket, "-f", "/dev/null"] + args, nil, 5)
            try #require(result.isSuccess, Comment(rawValue: result.stderrString))
            return result.stdoutString.trimmingCharacters(in: .newlines)
        }
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
            $0[RoomDirectoryClient.self] = .liveValue
            $0[AgentRestartProcessClient.self] = .liveValue
            $0[AgentSessionIdentityClient.self].runtimeID = { AgentSessionIdentityClient.processRuntimeID($0) }
        } operation: {
            let paths = CtrlxPaths(stateRootOverride: root.appendingPathComponent("state"))
            let hostID = UUID(), conversation = UUID().uuidString
            let store = OrbieStore(paths: paths, hostID: hostID)
            let directory = try await store.prepareDirectory()
            _ = try await tmux(["new-session", "-d", "-s", "fixture", "-x", "240", "-y", "30", "-c", directory, "/bin/sleep", "30"])
            do {
                let service = TmuxService(tmuxPath: binary, socketPath: socket)
                service.zdotDirOverride = root.path
                let gate = AgentWorkflowInputGate()
                service.workflowInputGate = gate
                var genericWatches = 0
                var genericClaim: AgentWorkflowInputGate.Claim?
                service.onAgentPromptLaunch = { _, _, claim, _, _, _ in
                    genericWatches += 1
                    genericClaim = claim
                }
                let info = try #require(await service.refreshPanes().first)
                let workspace = try #require(info.workspaceIdentity)
                let pid = try await tmux(["display-message", "-p", "-t", info.paneId, "#{pane_pid}"])
                let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
                let pane = PaneState(
                    paneId: info.paneId,
                    sessionName: info.sessionName,
                    tmuxWindowId: info.tmuxWindowId,
                    currentPath: directory,
                    agentSession: .init(paneId: info.paneId, pluginID: "codex"),
                    claudeSessionID: conversation,
                    workspaceIdentity: workspace
                )
                let source = try #require(AgentForkSource(pane: pane))
                let proof = AgentSessionIdentity(source: source, processID: pid, runtimeID: runtime)
                let original = try AgentWorkflowInstance(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: #require(Int32(pid)),
                    processRuntimeID: runtime,
                    workspacePane: workspace,
                    paneID: info.paneId,
                    conversationID: conversation,
                    displayName: "Orbie",
                    workingDirectory: directory,
                    capabilities: nil,
                    readiness: .ready
                )
                var role = OrbieRecord(hostID: hostID)
                role.enabled = true
                role.creation = .init(id: UUID(), pluginID: "codex", providerID: nil, directory: directory, pane: workspace)
                role.binding = original
                try await store.save(role)
                let trust = try #require(try await OrbieResumeFolderTrust.prepare(proof, store: store, currentRecord: { role }))
                let output = root.appendingPathComponent("received")
                let script = root.appendingPathComponent("prompt.py")
                let prompt = """
                Folder access
                \(directory)
                Trust this folder? Codex can read, edit, and run files here, subject to your permission settings.
                Folder settings can run code automatically, even without a model request. Continue
                only if you trust these files. Your trust decision will be saved.
                › 1. Trust and continue
                2. Back to Agent Command Center
                enter continue · esc back · ⌃c quit
                """
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                let literal = try String(decoding: encoder.encode(prompt), as: UTF8.self)
                try """
                import os, sys, tty
                tty.setraw(0)
                os.write(1, ('\u{1b}[?1049h\u{1b}[?25l' + \(literal).replace('\\n', '\\r\\n')).encode())
                with open(sys.argv[1], 'wb', buffering=0) as result:
                    while True:
                        result.write(os.read(0, 1))
                """.write(to: script, atomically: true, encoding: .utf8)
                let claim = gate.claim(paneID: info.paneId)
                let candidate = LockIsolated(original)
                candidate.withValue { $0.readiness = .busy }
                let failed = AgentWorkflowInstance(
                    hostID: hostID, pluginID: "codex", processID: original.processID, processRuntimeID: "failed-before-auto-resume",
                    workspacePane: workspace, paneID: info.paneId, conversationID: conversation,
                    displayName: "Orbie", workingDirectory: directory, capabilities: nil, readiness: .busy
                )
                let staleWrites = LockIsolated(0)
                let (waiting, entered) = AsyncStream.makeStream(of: Void.self)
                let oldRetry = Task<AgentWorkflowInstance, Error> { @MainActor in
                    let live = try await AgentMessageAutoResume.waitForReady(failed, timeout: .seconds(5), validate: { try gate.validate(claim) }, snapshot: {
                        entered.yield()
                        return [candidate.value]
                    }, inspect: { $0 })
                    try await gate.workflow(claim) {
                        try gate.perform(claim) { staleWrites.withValue { $0 += 1 } }
                    }
                    return live
                }
                defer { oldRetry.cancel() }
                for await _ in waiting {
                    break
                }
                entered.finish()
                var orbieClaim: AgentWorkflowInputGate.Claim?
                let handlePrompts: (@MainActor @Sendable (AgentWorkflowInputGate.Claim) -> Void)?
                if scenario == "ordinary" {
                    handlePrompts = nil
                } else {
                    handlePrompts = { orbieClaim = $0 }
                }
                let command = AgentRestartLaunch(resume: .init(command: .init(command: "/usr/bin/python3", args: [script.path, output.path])))
                try await service.restartAgent(proof, command: command, handleStartupPrompts: handlePrompts) { }
                #expect(genericWatches == (scenario == "ordinary" ? 1 : 0))
                let monitorClaim = try #require(scenario == "ordinary" ? genericClaim : orbieClaim)
                #expect(monitorClaim.generation == claim.generation + 1)
                #expect(throws: AgentWorkflowError.self) { try gate.validate(claim) }
                try gate.validate(monitorClaim)
                for _ in 0..<100 where !FileManager.default.fileExists(atPath: output.path) {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(FileManager.default.fileExists(atPath: output.path))
                let resumedPID = try await tmux(["display-message", "-p", "-t", info.paneId, "#{pane_pid}"])
                let resumedRuntime = try #require(AgentSessionIdentityClient.processRuntimeID(resumedPID))
                let resumedProcessID = try #require(Int32(resumedPID))
                let resumed = AgentWorkflowInstance(
                    hostID: hostID, pluginID: "codex", processID: resumedProcessID, processRuntimeID: resumedRuntime,
                    workspacePane: workspace, paneID: info.paneId, conversationID: conversation,
                    displayName: "Orbie", workingDirectory: directory, capabilities: nil, readiness: .ready
                )
                candidate.setValue(resumed)
                do {
                    _ = try await oldRetry.value
                    Issue.record("Manual takeover let the old automatic retry continue")
                } catch {
                    #expect(error is AgentWorkflowError)
                }
                #expect(staleWrites.value == 0)
                let binding = try #require(AgentProcessBinding(
                    paneID: info.paneId,
                    workspacePane: workspace,
                    detected: .init(path: directory, pluginID: "codex", processIDs: [resumedPID]),
                    runtimeID: { _ in resumedRuntime }
                ))
                var reads = 0
                try await withDependencies {
                    $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                        .init(executable: "/bin/codex", arguments: ["resume", conversation, "-C", directory])
                    }
                } operation: {
                    let monitor = AgentPromptMonitor(
                        hostID: hostID, gate: gate, timeout: .milliseconds(500), pollInterval: .milliseconds(10), provider: { _ in CodexPluginCore() },
                        capture: { _ in
                            reads += 1
                            if scenario == "copy-mode", reads == 2 {
                                _ = try await tmux(["copy-mode", "-t", info.paneId])
                            }
                            if scenario == "copy-mode", reads == 3 {
                                _ = try await tmux(["send-keys", "-X", "-t", info.paneId, "cancel"])
                            }
                            return try await .init(binding: binding, directory: directory, terminal: service.captureAgentTerminal(paneID: info.paneId, identity: workspace))
                        }, validate: { _ in }, send: { action, snapshot, claim, checkWrite in
                            if scenario == "revoke" {
                                role.enabled = false
                            }
                            try await action.send(snapshot, tmuxService: service, gate: gate, claim: claim, checkWrite: checkWrite)
                        }, onFailure: { error in Issue.record("Unexpected failure: \(error)") }
                    )
                    monitor.start(workspace: workspace, directory: directory, claim: monitorClaim, previousRuntime: runtime, pluginID: "codex", folderTrust: scenario == "ordinary" ? nil : trust)
                    await monitor.wait(paneID: info.paneId)
                    await monitor.shutdown()
                }
                #expect(try Data(contentsOf: output) == (["revoke", "ordinary", "copy-mode"].contains(scenario) ? Data() : Data([13])))
            } catch {
                _ = try? await tmux(["kill-server"])
                throw error
            }
            _ = try await tmux(["kill-server"])
        }
    }
}
