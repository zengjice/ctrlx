import CtrlxLoopbackTestSupport
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
@Suite(.serialized)
struct AgentChatNavigationHostTests {
    @Test(arguments: [false, true], ["normal", "switched", "switching", "launch", "initial", "initial-selected", "initial-switch", "initial-clear", "initial-nil-switch", "initial-launch", "initial-launch-clear", "initial-refresh", "initial-refresh-clear", "initial-delivery", "initial-delivery-clear", "initial-missing"])
    func navigationChecksTheNativeConversationIndependentlyOfThePaneCache(local: Bool, phase: String) async throws {
        try await runNavigation(local: local, phase: phase, plugin: "codex")
    }

    @Test(arguments: ["codex", "traex"], ["writer-single", "writer-child", "writer-both", "writer-switch", "writer-launch-both", "writer-launch-switch", "writer-before-both", "writer-initial", "writer-empty", "writer-empty-switch", "writer-empty-launch", "writer-initial-switch", "writer-initial-both"])
    func navigationRequiresUniqueMainWriterWithoutNativeSelection(plugin: String, phase: String) async throws {
        for local in [false, true] {
            try await runNavigation(local: local, phase: phase, plugin: plugin)
        }
    }

    private func runNavigation(local: Bool, phase: String, plugin: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = phase.contains("initial") || phase.contains("empty")
        let legacy = phase.hasPrefix("writer-")
        let firstID = UUID().uuidString, secondID = UUID().uuidString
        let sessionID = initial ? "" : firstID
        let handles = LockIsolated<[FileHandle]>([])
        defer { handles.withValue { $0.forEach { try? $0.close() } } }
        let openWriter: @Sendable (String, Bool) throws -> Void = { id, child in
            let file = root.appendingPathComponent("rollout-\(id).jsonl")
            let source: Any = child ? ["subagent": "review"] : "cli"
            let header = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": id, "source": source]])
            try (header + Data([10])).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            handles.withValue { $0.append(handle) }
        }
        if legacy, !phase.contains("empty") {
            try openWriter(firstID, false)
        }
        if phase == "writer-child" {
            try openWriter(secondID, true)
        }
        if phase == "writer-before-both" {
            try openWriter(secondID, false)
        }
        let reader = CodexProcessSessionReader()
        let readerPID = String(ProcessInfo.processInfo.processIdentifier)
        let readerRuntime = try #require(AgentSessionIdentityClient.processRuntimeID(readerPID))
        let workspace = WorkspacePaneIdentity(serverID: "123:456", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let pane = PaneState(paneId: "%0", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo", agentSession: .init(paneId: "%0", pluginID: plugin), claudeSessionID: sessionID.isEmpty ? nil : sessionID, workspaceIdentity: workspace)
        let proof = try sessionID.isEmpty ? nil : AgentSessionIdentity(source: #require(AgentForkSource(pane: pane)), processID: "123", runtimeID: "runtime")
        let stored = LockIsolated<AgentSessionIdentity?>(proof)
        let nativeID = LockIsolated<String?>(phase == "initial" || phase == "initial-nil-switch" ? nil : firstID)
        let writes = LockIsolated(0), launchAttempts = LockIsolated(0)
        let refreshArmed = LockIsolated(false)
        let hostID = UUID()
        let separator = String(PaneInfo.fieldSeparator)
        let row = ["%0", "work", "0", "0", plugin, "/repo", "80", "5", "1", "", "", "", "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
        let prompt = plugin == "codex" ? "› " : "❯ "
        let capture = ["80", "3", "2", "1", "1", "1", "0", plugin].joined(separator: separator) + "\n\n\(prompt)draft\n\n"
        let change: @Sendable () throws -> Void = {
            if legacy {
                if phase.contains("switch") {
                    try handles.withValue { files in
                        for file in files {
                            try file.close()
                        }
                        files.removeAll()
                    }
                }
                try openWriter(secondID, false)
            } else {
                nativeID.setValue(phase.contains("clear") || phase == "switching" ? nil : secondID)
            }
        }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self] = .previewValue
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = { stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            // Discovery intentionally stays stale while navigation reads the actual writer set.
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in initial ? nil : legacy ? firstID : nativeID.value }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { _, _, id in
                legacy ? await reader.ownsSession(processID: readerPID, runtimeID: readerRuntime, conversationID: id) : id == nativeID.value
            }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionID = { _, _ in await reader.navigationSessionID(processID: readerPID, runtimeID: readerRuntime) }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in reader.navigationSessionIDAtLaunch(processID: readerPID, runtimeID: readerRuntime) }
            $0[CodexNativeChatClient.self].binding = { _, runtime in
                legacy ? nil : .init(runtimeID: runtime, serverPID: 124, serverRuntimeID: "fixture", socketPath: "/unused", conversationID: nativeID.value)
            }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, runtime in
                legacy ? nil : .init(runtimeID: runtime, serverPID: 124, serverRuntimeID: "fixture", socketPath: "/unused", conversationID: nativeID.value)
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/\(plugin)", arguments: [], version: plugin == "codex" ? "codex-cli 0.177.4" : "traecli 0.213.1") }
            $0[ProcessRunner.self] = .previewValue
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in
                let output: String
                if executable == "/bin/ps" {
                    output = "100 1 zsh\n123 100 \(plugin)"
                } else if arguments.joined(separator: " ").contains("capture-pane") {
                    output = capture
                } else if arguments.last?.contains("#{pane_pid}") == true {
                    output = ["%0", "100", "/repo"].joined(separator: separator)
                } else if arguments.joined(separator: " ").contains("rename-window") || arguments.contains("list-clients") {
                    output = ""
                } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                    output = row
                } else {
                    throw AgentWorkflowError("Unexpected fixture command: \(arguments)")
                }
                return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                launchAttempts.withValue { $0 += 1 }
                if phase.contains("launch") {
                    try change()
                }
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/test/tmux"
            settings.tmuxSocket = "/private-test"
            let coordinator = AppCoordinator(settings: settings)
            let gate = AgentWorkflowInputGate()
            coordinator.tmuxService.workflowInputGate = gate
            let registry = PluginRegistry()
            let pluginSettings = CodexSettings(exportTelemetry: false)
            try await registry.enable(plugin, host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(pluginSettings), marketplaceSource: root))
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([pane])
            let catalog = AgentRuntimeCatalog(hostID: hostID) { previous in
                let instances = try await coordinator.scanWorkflowInstances(previous: previous, hostID: hostID)
                if
                    refreshArmed.withValue({ let armed = $0
                        $0 = false
                        return armed }) {
                    try change()
                }
                return instances
            }
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentWorkflowStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows.json"), hostID: hostID, inputGate: gate)
            let writer = AgentInputWriter(gate: gate, inspect: { $0 }, submit: { _, _, _, _, _ in throw AgentWorkflowError("Unexpected input") })
            coordinator.agentMessages = AgentMessageService(store: .init(directory: root.appendingPathComponent("messages")), catalog: catalog, writer: writer, temporaryDirectory: root.appendingPathComponent("input"), inspect: { $0 }, occupied: { _ in nil }, provider: { _ in nil }, onFailure: { _ in })
            defer { coordinator.agentMessages = nil
                coordinator.agentRuntimeCatalog = nil
            }
            let target = AgentChatTarget(workspacePane: workspace, pluginID: plugin, conversationID: sessionID)
            let expected = try await coordinator.agentChatInstance(target, navigation: true)
            var clicked = try #require(try await coordinator.handleAgentChat(.init(.snapshot(endingBefore: nil), target: target, expectedHostID: hostID, expectedInstance: expected, controlsOnly: true)).snapshot)
            if phase == "initial-missing" {
                clicked.navigationSelection = nil
            }
            if phase.contains("delivery") {
                try change()
            }
            refreshArmed.setValue(phase.contains("refresh"))
            let barrier = AgentChatNavigationTests.Barrier()
            let previous = Task { try await gate.human(paneID: "%0", editsInput: false) { await barrier.wait() } }
            while !barrier.entered {
                await Task.yield()
            }
            let generation = gate.claim(paneID: "%0").generation
            var finished = false
            let navigation = Task {
                defer { finished = true }
                if local {
                    let endpoint = try #require(coordinator.agentChatEndpoint(for: pane))
                    try await endpoint.sendNavigation(.down, snapshot: clicked, receivedAt: .now)
                } else {
                    let request = ManageAgentChat(.navigate(.up), target: target, expectedHostID: hostID, expectedInstance: clicked.instance, expectedNavigationSelection: clicked.navigationSelection)
                    let wire = try JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(request))
                    _ = try await coordinator.handleAgentChat(wire)
                }
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while gate.claim(paneID: "%0").generation == generation, !finished, ContinuousClock.now < deadline {
                await Task.yield()
            }
            let queued = gate.claim(paneID: "%0").generation != generation
            let allowed = ["normal", "initial", "initial-selected", "writer-single", "writer-child", "writer-initial", "writer-empty"].contains(phase)
            let rejectedBeforeQueue = phase == "writer-before-both" || phase == "initial-missing" || phase.contains("refresh") || phase.contains("delivery")
            if !allowed, !phase.contains("launch"), !rejectedBeforeQueue {
                try change()
            }
            barrier.release()
            try await previous.value
            do {
                try await navigation.value
                #expect(allowed, "\(plugin) \(phase) local=\(local)")
            } catch { #expect(!allowed, "\(plugin) \(phase) local=\(local): \(error)") }
            if phase.contains("both") {
                #expect(await reader.sessionID(processID: readerPID, runtimeID: readerRuntime) == nil)
                #expect(await reader.ownsSession(processID: readerPID, runtimeID: readerRuntime, conversationID: firstID))
                #expect(await reader.ownsSession(processID: readerPID, runtimeID: readerRuntime, conversationID: secondID))
            }
            #expect(queued == !rejectedBeforeQueue)
            #expect(writes.value == (allowed ? 1 : 0))
            #expect((coordinator.windowManager.paneStates["%0"]?.claudeSessionID ?? "") == sessionID)
            let controls = try await coordinator.handleAgentChat(.init(.snapshot(endingBefore: nil), target: target, expectedHostID: hostID, expectedInstance: expected, controlsOnly: true))
            let eligibleNow = allowed || (initial && !phase.contains("both"))
            #expect(controls.snapshot?.canNavigate == eligibleNow, "\(plugin) \(phase) local=\(local)")
            if initial, !allowed, eligibleNow {
                let fresh = try #require(controls.snapshot)
                if local {
                    let endpoint = try #require(coordinator.agentChatEndpoint(for: pane))
                    try await endpoint.sendNavigation(.down, snapshot: fresh, receivedAt: .now)
                } else {
                    let request = ManageAgentChat(.navigate(.up), target: target, expectedHostID: hostID, expectedInstance: fresh.instance, expectedNavigationSelection: fresh.navigationSelection)
                    _ = try await coordinator.handleAgentChat(JSONDecoder().decode(ManageAgentChat.self, from: JSONEncoder().encode(request)))
                }
                #expect(writes.value == 1, "A fresh explicit click can use the new selection")
            }
            await registry.disable(plugin)
        }
    }
}
