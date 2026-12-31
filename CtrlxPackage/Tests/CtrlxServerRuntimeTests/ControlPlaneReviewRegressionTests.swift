import CtrlxLoopbackTestSupport
import AntigravityPluginCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import OpenCodePluginCore
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
@Suite("Control Plane Round 1 Review Regressions (R01-R14)")
struct ControlPlaneReviewRegressionTests {
    private let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
    private let fullCaps = CodexNativeControlCapabilities(
        threadNameSet: true,
        threadSettingsUpdate: true,
        modelList: true,
        threadReadSettings: true
    )

    private nonisolated func makeRow(
        paneID: String = "%1",
        command: String = "codex",
        windowName: String = "dev",
        isActive: Bool = true,
        isWindowActive: Bool = true
    ) -> String {
        let sep = String(PaneInfo.fieldSeparator)
        return [
            paneID, "work", "0", "0", command, "/repo", "80", "6",
            isActive ? "1" : "0", "", "", windowName, isWindowActive ? "1" : "0",
            "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString,
            workspace.windowID.uuidString, workspace.paneID.uuidString, "$1", "0",
        ].joined(separator: sep)
    }

    private func makeCodexCoordinator(
        root: URL,
        pluginID: String = "codex",
        paneState: PaneState
    ) async throws -> (AppCoordinator, PluginRegistry) {
        let settings = AppSettings()
        settings.tmuxPath = "/bin/sh"
        let coordinator = AppCoordinator(settings: settings)
        coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
        let registry = PluginRegistry()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await registry.enable(
            pluginID,
            host: MockPluginHost(),
            env: .init(
                pluginRoot: root,
                stateDir: root,
                appVersion: "test",
                settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)),
                marketplaceSource: root
            )
        )
        coordinator.pluginRegistry = registry
        coordinator.windowManager.setPaneStatesForPreview([paneState])
        return (coordinator, registry)
    }

    // MARK: - R01: Non-native Codex & Traex verify live writer via codexSessionID

    @Test("R01: Non-native Codex and Traex verify live writer via codexSessionID and block writerChanged/noWriter with zero keys", arguments: ["codex", "traex"], ["ready", "writerChanged", "noWriter"])
    func r01NonNativeCodexAndTraexVerifyLiveWriter(pluginID: String, scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r01-\(pluginID)-\(scenario)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let writerLookups = LockIsolated(0)
        let tuiWrites = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let sep = String(PaneInfo.fieldSeparator)
        let command = pluginID == "traex" ? "traex" : "codex"
        let cliVersion = pluginID == "traex" ? "traecli 0.215.0" : "codex-cli 0.175.0"
        let composerLine = pluginID == "traex"
            ? "❯ \u{1b}[2mAsk TRAE CLI to do anything\u{1b}[0m"
            : "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m"

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in
                writerLookups.withValue { $0 += 1 }
                switch scenario {
                case "ready": return "conv-A"
                case "writerChanged": return "conv-B"
                default: return nil
                }
            }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in
                switch scenario {
                case "ready": return "conv-A"
                case "writerChanged": return "conv-B"
                default: return nil
                }
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/\(command)", arguments: [], version: cliVersion)
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 \(command)\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Renamed")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") {
                    let out = ["80", "5", "2", "1", "1", "1", "0", command].joined(separator: "\u{1f}") + "\n\n\(composerLine)\n\nTest Model · /repo\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: command, windowName: windowTitle.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { tuiWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: pluginID, state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "conv-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, pluginID: pluginID, paneState: pane)
            defer { Task { await registry.disable(pluginID) } }

            await coordinator.refreshAgentCommandIdentity()
            #expect(writerLookups.value > 0)
            if scenario == "ready" {
                #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "conv-A")
            } else {
                #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget == nil)
            }

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: pluginID, runtimeID: "runtime", conversationID: "conv-A")
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "Renamed", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            if scenario == "ready" {
                #expect(feedback?.outcome == .sent)
                #expect(tuiWrites.value == 1)
            } else {
                #expect(feedback?.outcome == .notSent)
                #expect(tuiWrites.value == 0)
            }
        }
    }

    // MARK: - R03: Codex preflight notSent must NOT downgrade to TUI

    @Test("R03: Codex readModels notSent (thread not loaded) aborts model write with zero TUI keys; unsupported still falls back")
    func r03CodexPreflightNotSentNeverDowngradesToTUI() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r03-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tuiWrites = LockIsolated(0)
        let preflightState = LockIsolated("notSent")
        let effort = LockIsolated("medium")
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in "thr-A" }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in "thr-A" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].readModels = { _, _, _, _ in
                if preflightState.value == "notSent" {
                    throw AgentModelError("The conversation is no longer loaded in this Codex instance.")
                }
                return nil
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.first == "display-message" {
                    return .init(exitCode: 0, stdout: Data(self.makeRow().utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let out = ["80", "6", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  GPT-5.4 \(effort.value) · /repo\n\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { tuiWrites.withValue { $0 += 1 } }
                effort.setValue("high")
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "codex", conversationID: "thr-A")

            let req = AgentModelControls(
                workspacePane: workspace,
                runtimeID: "runtime",
                selection: .init(model: "gpt-5.4", effort: "high"),
                expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
                expectedConversationID: "thr-A"
            )

            // Preflight notSent -> MUST fail immediately with ZERO TUI writes.
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(req, paneID: "%1")
            }
            #expect(tuiWrites.value == 0)

            // Preflight unsupported (nil) -> cleanly falls back to TUI.
            preflightState.setValue("unsupported")
            let fallback = try await coordinator.handleAgentModels(req, paneID: "%1")
            #expect(fallback.controlTransport == .terminalCommand)
            #expect(fallback.selection == .init(model: "gpt-5.4", effort: "high"))
            #expect(tuiWrites.value == 1)
        }
    }

    // MARK: - R04: Active pane switch or external title revert while queued stops native rename

    @Test("R04: Switching split pane or reverting tmux title while queued aborts native rename with zero writes", arguments: ["switchPane", "titleReverted", "nativeReady"])
    func r04QueuedRenameRechecksLiveActivePaneAndTitle(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r04-\(scenario)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeWrites = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let paneActive = LockIsolated(true)
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let (blockerStream, releaseBlocker) = AsyncStream<Void>.makeStream()
        let blockerEntered = LockIsolated(false)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = { _, _, _, titleFile, _, beforeWrite in
                let title = try! String(contentsOf: titleFile, encoding: .utf8)
                do {
                    try await MainActor.run {
                        try beforeWrite { nativeWrites.withValue { $0 += 1 } }
                    }
                    return .applied(title)
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value, isActive: paneActive.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            // Occupy per-pane config lock while rename queues up.
            let holdTask = Task {
                try await coordinator.agentConfigWriteLock.withLock(paneID: "%1") {
                    blockerEntered.setValue(true)
                    for await _ in blockerStream {
                        break
                    }
                }
            }
            while !blockerEntered.value {
                try await Task.sleep(for: .milliseconds(10))
            }

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
            let renameTask = Task {
                try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            }
            // Wait until Stage A has committed "Next" and Stage B is queued on the lock.
            while windowTitle.value != "Next" {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(60))

            if scenario == "switchPane" {
                paneActive.setValue(false)
            } else if scenario == "titleReverted" {
                windowTitle.setValue("dev")
            }

            releaseBlocker.yield()
            releaseBlocker.finish()
            _ = try await holdTask.value
            let feedback = try await renameTask.value

            if scenario == "nativeReady" {
                #expect(feedback?.outcome == .applied)
                #expect(nativeWrites.value == 1)
            } else {
                #expect(feedback?.outcome == .notSent)
                #expect(nativeWrites.value == 0)
            }
        }
    }

    // MARK: - R05: Late pending question (openForm == nil) blocks TUI command & menu commit keys

    @Test("R05: Late pendingQuestionIDs with openForm == nil blocks TUI model command launch and Claude commit key")
    func r05LatePendingQuestionBlocksTUICommandAndCommitKeys() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r05-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let rule = String(repeating: "─", count: 80)
        let pickerOpen = LockIsolated(false)
        let commitKeysSent = LockIsolated(0)
        let escapeSent = LockIsolated(0)
        let injectAt = LockIsolated("beforeCommand")
        let coordinatorRef = LockIsolated<AppCoordinator?>(nil)
        let models = [AgentModelOption(id: "test-model", name: "Test Model", efforts: ["low", "high"], defaultEffort: "low")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 claude\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.first == "display-message" {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "claude").utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let lines = pickerOpen.value
                        ? ["Select model", "❯ 1. Test Model ✔", "● Low effort ←/→ to adjust", "Enter to set as default · s to use this session only · Esc to cancel", "", ""]
                        : ["Claude Code v2.1.310", "Test Model with low effort · API Usage Billing", rule, "❯\u{a0}\u{1b}[7m \u{1b}[0m", rule, ""]
                    let out = ["80", "6", "2", "3", "1", "1", "0", "claude"].joined(separator: "\u{1f}") + "\n" + lines.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                let joined = args.joined(separator: " ")
                if joined.contains("Escape") {
                    try await launch { escapeSent.withValue { $0 += 1 } }
                    pickerOpen.setValue(false)
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if injectAt.value == "beforeCommand" {
                    await MainActor.run {
                        if var updated = coordinatorRef.value?.windowManager.paneStates["%1"] {
                            updated.agentSession?.state = .working
                            updated.agentSession?.recordQuestion("q-late-1")
                            coordinatorRef.value?.windowManager.setPaneStatesForPreview([updated])
                        }
                    }
                    try await launch { commitKeysSent.withValue { $0 += 1 } }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if joined.contains(AgentModelTmuxSubmission.rejection) {
                    try await launch { }
                    pickerOpen.setValue(true)
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                // Inject late question right before committing key ('s' / 'Right' / 'Enter').
                if injectAt.value == "beforeCommitKey" {
                    await MainActor.run {
                        if var updated = coordinatorRef.value?.windowManager.paneStates["%1"] {
                            updated.agentSession?.state = .working
                            updated.agentSession?.recordQuestion("q-late-2")
                            coordinatorRef.value?.windowManager.setPaneStatesForPreview([updated])
                        }
                    }
                }
                try await launch { commitKeysSent.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            await registry.enable("claude-code", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: Data(), marketplaceSource: root))
            defer { Task { await registry.disable("claude-code") } }
            coordinator.pluginRegistry = registry
            coordinatorRef.setValue(coordinator)

            let idlePane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "claude-code", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "claude-conv-1",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([idlePane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "claude-code", conversationID: "claude-conv-1")

            let req = AgentModelControls(
                workspacePane: workspace,
                runtimeID: "runtime",
                selection: .init(model: "test-model", effort: "high"),
                expectedSelection: .init(model: "test-model", effort: "low"),
                expectedConversationID: "claude-conv-1"
            )

            // Case 1: Late question before step-1 `/model` launch -> 0 writes!
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(req, paneID: "%1")
            }
            #expect(commitKeysSent.value == 0)

            // Case 2: Reset to idle; late question arrives after picker opened before committing key -> 0 commit keys, safe Escape cleanup!
            injectAt.setValue("beforeCommitKey")
            coordinator.windowManager.setPaneStatesForPreview([idlePane])
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(req, paneID: "%1")
            }
            #expect(commitKeysSent.value == 0)
            #expect(escapeSent.value == 1)
        }
    }

    // MARK: - R06: OpenCode synthetic launch frame (%1) never published as writable target or snapshot

    @Test("R06: OpenCode synthetic pane ID (%1) is never published as agentControlTarget or writable model snapshot until real ses_ ID arrives")
    func r06OpenCodeLaunchFrameNotWritable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r06-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode").utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            registry.installCoreForTesting("opencode", core: OpenCodePluginCore(sidecar: EchoPluginCore()))
            coordinator.pluginRegistry = registry

            var pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "%1", // Synthetic startup frame!
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "opencode", conversationID: nil)

            await coordinator.refreshAgentCommandIdentity()
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget == nil)

            let readSnap = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            #expect(readSnap.conversationID == nil)

            // Rejects writing with synthetic "%1"
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "m1", effort: "high"), expectedConversationID: "%1"),
                    paneID: "%1"
                )
            }

            // Once real ses_ root session arrives, target is published and snapshot becomes writable.
            pane.claudeSessionID = "ses_real123"
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "opencode", conversationID: "ses_real123")
            await coordinator.refreshAgentCommandIdentity()
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_real123")
            let verifiedSnap = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            #expect(verifiedSnap.conversationID == "ses_real123")
        }
    }

    // MARK: - R07: All three Chat endpoints reject writes missing explicit expectedModelConversationID

    @Test("R07: Agent Chat, negotiated Orbie, and legacy Orbie reject model writes lacking expectedModelConversationID even when expectedInstance.conversationID is non-empty")
    func r07ChatEndpointsRejectMissingExplicitModelConversationID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r07-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeWrites = LockIsolated(0)
        let tuiWrites = LockIsolated(0)
        let hostID = UUID()
        let convID = UUID().uuidString
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: convID, selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]
        let initialPane = PaneState(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
            isActive: true, windowName: "dev",
            agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
            claudeSessionID: convID,
            workspaceIdentity: workspace
        )
        let savedIdentity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: initialPane)), processID: "123", runtimeID: "runtime")

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].load = { _ in savedIdentity }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in convID }
            $0[AgentSessionIdentityClient.self].codexOwnsSession = { _, _, id in id == convID }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/codex", arguments: [], version: "codex-cli 0.179.0")
            }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].readModels = { _, _, id, _ in
                AgentNativeModelState(models: models, selection: .init(model: "gpt-5.4", effort: "medium"), conversationID: id, allowsSwitchWhileWorking: true)
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, _ in
                nativeWrites.withValue { $0 += 1 }
                return .applied(.init(model: "gpt-5.4", effort: "high"))
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") || args.first == "if-shell" {
                    let out = ["80", "6", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  GPT-5.4 medium · /repo\n\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow().utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { tuiWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: initialPane)
            defer { Task { await registry.disable("codex") } }

            let instance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 123,
                processRuntimeID: "runtime",
                workspacePane: workspace,
                paneID: "%1",
                conversationID: convID,
                displayName: "Codex",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .ready
            )
            let catalog = AgentRuntimeCatalog(hostID: hostID) { _ in [AgentWorkflowObservation(instance)] }
            let writer = AgentInputWriter(gate: coordinator.tmuxService.workflowInputGate!, inspect: { $0 }, submit: { _, _, _, _, _ in })
            let messages = AgentMessageService(
                store: .init(directory: root.appendingPathComponent("messages")),
                catalog: catalog,
                writer: writer,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { $0 },
                occupied: { _ in nil },
                provider: { _ in nil },
                onFailure: { Issue.record(Comment(rawValue: $0)) }
            )
            try await messages.start()
            coordinator.agentRuntimeCatalog = catalog
            coordinator.agentMessages = messages
            _ = try await catalog.snapshot(refresh: true)
            await coordinator.refreshAgentCommandIdentity()

            // 1) Agent Chat missing expectedModelConversationID -> rejected, zero writes.
            let target = AgentChatTarget(workspacePane: workspace, pluginID: "codex", conversationID: convID)
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentChat(.init(
                    .models(refresh: false, selection: .init(model: "gpt-5.4", effort: "high"), expectedSelection: .init(model: "gpt-5.4", effort: "medium"), runtimeID: "runtime"),
                    target: target,
                    expectedHostID: hostID,
                    expectedInstance: instance,
                    expectedModelConversationID: nil
                ))
            }
            // Read without expectedModelConversationID remains allowed.
            let agentRead = try await coordinator.handleAgentChat(.init(
                .models(refresh: false, selection: nil, expectedSelection: nil, runtimeID: "runtime"),
                target: target,
                expectedHostID: hostID,
                expectedInstance: instance,
                expectedModelConversationID: nil
            ))
            #expect(agentRead.models?.conversationID == convID)

            // 2) Control write WITH explicit expectedModelConversationID succeeds.
            let agentWrite = try await coordinator.handleAgentChat(.init(
                .models(refresh: false, selection: .init(model: "gpt-5.4", effort: "high"), expectedSelection: .init(model: "gpt-5.4", effort: "medium"), runtimeID: "runtime"),
                target: target,
                expectedHostID: hostID,
                expectedInstance: instance,
                expectedModelConversationID: convID
            ))
            #expect(agentWrite.models?.selection == .init(model: "gpt-5.4", effort: "high"))
            #expect(nativeWrites.value == 1)
            #expect(tuiWrites.value == 0)
        }
    }

    // MARK: - R08: First-step zero-write retry re-verifies expectedSelection on fresh capture

    @Test("R08: TUI first-step zero-write retry aborts if effort changed externally between attempts")
    func r08ZeroWriteRetryRechecksExpectedSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r08-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let effort = LockIsolated("medium")
        let attempts = LockIsolated(0)
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "medium", "high"], defaultEffort: "medium")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in "thr-A" }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in "thr-A" }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.first == "display-message" {
                    return .init(exitCode: 0, stdout: Data(self.makeRow().utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let out = ["80", "6", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  GPT-5.4 \(effort.value) · /repo\n\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { }
                let count = attempts.withValue { v -> Int in v += 1
                    return v
                }
                if count == 1 {
                    // Reject first attempt with zero bytes written, and simulate another tmux client changing effort to low!
                    effort.setValue("low")
                    return .init(exitCode: 0, stdout: Data(AgentModelTmuxSubmission.rejection.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "codex", conversationID: "thr-A")

            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(
                        workspacePane: workspace,
                        runtimeID: "runtime",
                        selection: .init(model: "gpt-5.4", effort: "high"),
                        expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
                        expectedConversationID: "thr-A"
                    ),
                    paneID: "%1"
                )
            }
            #expect(attempts.value == 1)
            #expect(effort.value == "low")
        }
    }

    // MARK: - R10: OpenCode dialog cleanup still runs when superseded by a newer tab rename

    @Test("R10: Superseded OpenCode dialog after step 1 still executes cleanup BSpace without replaying step 1")
    func r10SupersededOpenCodeDialogStillCleansUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r10-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let windowTitle = LockIsolated("dev")
        let step1Sends = LockIsolated(0)
        let cleanupSends = LockIsolated(0)
        let dialogShown = LockIsolated(false)
        let sep = String(PaneInfo.fieldSeparator)
        let coordinatorRef = LockIsolated<AppCoordinator?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21") }
            $0[OpenCodeNativeControlClient.self].rename = { _, _, _, _, _, _ in .unsupported(reason: "force TUI") }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("First Title")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") {
                    let lines: [String]
                    let cx: Int
                    let cy: Int
                    if !dialogShown.value {
                        lines = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", "┃  Build · Model", "╹" + String(repeating: "▀", count: 79), ""]
                        cx = 3
                        cy = 2
                    } else {
                        lines = ["Prev", "┃ /rename       Rename Session                 ┃", "┃", "┃  /rename", "┃  Build · Model", "╹" + String(repeating: "▀", count: 79), ""]
                        cx = 10
                        cy = 3
                    }
                    let out = ["80", "\(lines.count)", "\(cx)", "\(cy)", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + lines.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode", windowName: windowTitle.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                try await launch { }
                let joined = args.joined(separator: " ")
                if joined.contains("/rename") {
                    step1Sends.withValue { $0 += 1 }
                    dialogShown.setValue(true)
                    // Simulate a newer tab rename committing Stage A right after step 1!
                    await MainActor.run {
                        windowTitle.setValue("Newer Title")
                        coordinatorRef.value?.windowRenameRevisions[self.workspace.windowID] = 99
                        coordinatorRef.value?.windowRenameTitles[self.workspace.windowID] = "Newer Title"
                    }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if joined.contains("BSpace") || joined.contains("Escape") {
                    cleanupSends.withValue { $0 += 1 }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            registry.installCoreForTesting("opencode", core: OpenCodePluginCore(sidecar: EchoPluginCore()))
            coordinator.pluginRegistry = registry
            coordinatorRef.setValue(coordinator)
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "ses_12345",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "opencode", runtimeID: "runtime", conversationID: "ses_12345")
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "First Title", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(feedback?.outcome == .uncertain)
            #expect(step1Sends.value == 1)
            #expect(cleanupSends.value == 1)
        }
    }

    // MARK: - R11: Antigravity starts HTTP write strictly inside beforeWrite

    @Test("R11: Antigravity executeRename resumes HTTP task synchronously inside beforeWrite and never starts on revoked authorization")
    func r11AntigravityAtomicHTTPStartInsideBeforeWrite() async throws {
        let url = try #require(URL(string: "http://127.0.0.1:5387/product.v1.ConversationService/UpdateConversation"))
        let req = URLRequest(url: url)

        // 1) Revoked beforeWrite -> 0 resume calls, 1 cancel, .notSent(fallbackEligible: false)
        let revokedResumes = LockIsolated(0)
        let revokedCancels = LockIsolated(0)
        let revokedOutcome = await AntigravityConversationClient.executeRename(
            request: req,
            beforeWrite: { _ in throw AgentWorkflowError("revoked") },
            makeTask: { _, _ in
                .init(
                    resume: { revokedResumes.withValue { $0 += 1 } },
                    cancel: { revokedCancels.withValue { $0 += 1 } }
                )
            },
            confirmReadback: { false },
            title: "T"
        )
        #expect(revokedResumes.value == 0)
        #expect(revokedCancels.value == 1)
        if case let .notSent(_, fallback) = revokedOutcome {
            #expect(!fallback)
        } else {
            Issue.record("Expected .notSent, got \(revokedOutcome)")
        }

        // 2) Authorized beforeWrite -> resume runs INSIDE beforeWrite; post-launch transport failure confirms via read-only readback.
        let insideGate = LockIsolated(false)
        let resumedInsideGate = LockIsolated(false)
        let readbacks = LockIsolated(0)
        let postLaunchOutcome = await AntigravityConversationClient.executeRename(
            request: req,
            beforeWrite: { launch in
                insideGate.setValue(true)
                defer { insideGate.setValue(false) }
                try launch()
            },
            makeTask: { _, completion in
                .init(
                    resume: {
                        resumedInsideGate.setValue(insideGate.value)
                        completion(nil, nil, URLError(.networkConnectionLost))
                    },
                    cancel: { }
                )
            },
            confirmReadback: {
                readbacks.withValue { $0 += 1 }
                return true
            },
            title: "Confirmed"
        )
        #expect(resumedInsideGate.value == true)
        #expect(readbacks.value == 1)
        #expect(postLaunchOutcome == .applied("Confirmed"))
    }

    // MARK: - R12: Antigravity restart + resume clears old endpoint and rejects delayed old process frames

    @Test("R12: Antigravity restart resuming same conversation never reuses Process 1 LS endpoint and rejects delayed Process 1 frames")
    func r12AntigravityProcessInstanceBoundEndpoints() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let convID = UUID().uuidString

        let peer1 = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501) { pid in
            if pid == 101 {
                return .init(processID: 101, parentProcessID: 100, userID: 501, startSeconds: 1_000, startMicroseconds: 2)
            }
            if pid == 100 {
                return .init(processID: 100, parentProcessID: 1, userID: 501, startSeconds: 1_000, startMicroseconds: 1)
            }
            return nil
        })
        let peer2 = try #require(PluginIngressPeer.capture(peerPID: 201, userID: 501) { pid in
            if pid == 201 {
                return .init(processID: 201, parentProcessID: 200, userID: 501, startSeconds: 2_000, startMicroseconds: 2)
            }
            if pid == 200 {
                return .init(processID: 200, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1)
            }
            return nil
        })

        // Process 1 registers endpoint E1 for convID.
        let p1Frame = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5387", "CTRLX_AGY_CSRF_TOKEN": "tok-1"],
            payload: JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": convID, "sourceSequence": 1])
        )
        _ = await PluginIngressPeer.$current.withValue(peer1) { await core.handleIngress(p1Frame) }

        // Process 2 restarts in same pane & resumes SAME convID WITHOUT LS endpoint.
        let p2StartNoEndpoint = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": convID, "sourceSequence": 1])
        )
        _ = await PluginIngressPeer.$current.withValue(peer2) { await core.handleIngress(p2StartNoEndpoint) }

        // Delayed old frame from Process 1 must NOT revive E1.
        _ = await PluginIngressPeer.$current.withValue(peer1) { await core.handleIngress(p1Frame) }

        let clientCalls = LockIsolated(0)
        let p2Ctx = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
            processID: "200", runtimeID: "501:200:2000:1", identityState: .verified(convID), workingDirectory: "/repo"
        )
        await withDependencies {
            $0[AntigravityConversationClient.self].rename = { _, _, title, _, _ in
                clientCalls.withValue { $0 += 1 }
                return .applied(title)
            }
        } operation: {
            let outcome = await core.renameSessionNative("Resumed Title", context: p2Ctx) { try $0() }
            if case let .notSent(_, fallback) = outcome {
                #expect(fallback == true)
            } else {
                Issue.record("Expected fallback-eligible .notSent for Process 2 without endpoint, got \(outcome)")
            }
            #expect(clientCalls.value == 0)
        }
    }

    // MARK: - R13: AgentPaneConfigWriteLock enforces shared end-to-end deadline and keeps subsequent queue healthy

    @Test("R13: Expired deadline on AgentPaneConfigWriteLock exits with zero writes while later queued requests still run")
    func r13ConfigWriteLockSharedDeadline() async throws {
        let lock = AgentPaneConfigWriteLock()
        let (holdStream, releaseHold) = AsyncStream<Void>.makeStream()
        let holderStarted = LockIsolated(false)
        let timedOutRan = LockIsolated(false)
        let followerRan = LockIsolated(false)

        let holder = Task {
            try await lock.withLock(paneID: "%1") {
                holderStarted.setValue(true)
                for await _ in holdStream {
                    break
                }
            }
        }
        while !holderStarted.value {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Waiter 1 has a tight 80ms deadline -> must time out without running operation!
        await #expect(throws: AgentPaneConfigWriteLockTimeoutError.self) {
            try await lock.withLock(paneID: "%1", deadline: ContinuousClock.now + .milliseconds(80)) {
                timedOutRan.setValue(true)
            }
        }
        #expect(timedOutRan.value == false)

        // Waiter 2 queued behind holder with generous deadline -> MUST wait until holder releases, then run!
        let follower = Task {
            try await lock.withLock(paneID: "%1", deadline: ContinuousClock.now + .seconds(5)) {
                followerRan.setValue(true)
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(followerRan.value == false)

        releaseHold.yield()
        releaseHold.finish()
        try await holder.value
        try await follower.value
        #expect(followerRan.value == true)
    }

    // MARK: - R14: Plugin manifests & bundled copies bumped to 0.2.13 (Antigravity) and 0.3.1 (OpenCode)

    @Test("R14: Antigravity (0.2.13) and OpenCode (0.3.1) bumped versions allow upgrade detection from 0.2.12 and 0.3.0")
    func r14PluginVersionBumpsRecognizeUpgrade() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let agyManifest = try JSONSerialization.jsonObject(with: Data(contentsOf: repoRoot.appendingPathComponent("plugins/antigravity/plugin.json"))) as? [String: Any]
        let agyBundled = try JSONSerialization.jsonObject(with: Data(contentsOf: repoRoot.appendingPathComponent("CtrlxPackage/Sources/CtrlxServerCore/PluginBundles/plugins/antigravity/plugin.json"))) as? [String: Any]
        let agyVersion = try #require(agyManifest?["version"] as? String)
        #expect(agyVersion == agyBundled?["version"] as? String)
        #expect(AgentPluginResourceClient.updateAvailable(installed: "0.2.12", bundled: agyVersion))

        let ocManifest = try JSONSerialization.jsonObject(with: Data(contentsOf: repoRoot.appendingPathComponent("plugins/opencode/plugin.json"))) as? [String: Any]
        let ocBundled = try JSONSerialization.jsonObject(with: Data(contentsOf: repoRoot.appendingPathComponent("CtrlxPackage/Sources/CtrlxServerCore/PluginBundles/plugins/opencode/plugin.json"))) as? [String: Any]
        let ocVersion = try #require(ocManifest?["version"] as? String)
        #expect(ocVersion == ocBundled?["version"] as? String)
        #expect(AgentPluginResourceClient.updateAvailable(installed: "0.3.0", bundled: ocVersion))

        let ocBridge = try String(contentsOf: repoRoot.appendingPathComponent("plugins/opencode/opencode-bridge/ctrlx.js"), encoding: .utf8)
        #expect(ocBridge.contains("const BRIDGE_VERSION = \"\(ocVersion)\""))
    }

    // MARK: - Round 2 Regressions (R01, R02, R04, R08, R12, R13, R15)

    @Test("R01 (Round 2): Non-native Codex/Traex TUI rename and Codex model switch reject session switch happening right before process launch", arguments: ["codex-rename", "traex-rename", "codex-model"])
    func r01Round2SyncWriterCheckAtLaunchBlocksLateSwitch(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r01r2-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let isTraex = mode == "traex-rename"
        let isModel = mode == "codex-model"
        let pluginID = isTraex ? "traex" : "codex"
        let command = isTraex ? "traex" : "codex"
        let cliVersion = isTraex ? "traecli 0.215.0" : "codex-cli 0.175.0"
        let composerLine = isTraex
            ? "❯ \u{1b}[2mAsk TRAE CLI to do anything\u{1b}[0m"
            : "› \u{1b}[2mAsk Codex to do anything\u{1b}[0m"
        let convA = UUID().uuidString
        let convB = UUID().uuidString
        let liveWriter = LockIsolated(convA)
        let syncChecks = LockIsolated(0)
        let launchedWrites = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in liveWriter.value }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in
                syncChecks.withValue { $0 += 1 }
                return liveWriter.value
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/\(command)", arguments: [], version: cliVersion)
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 \(command)\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") {
                    let out = ["80", "6", "2", "1", "1", "1", "0", command].joined(separator: "\u{1f}") + "\n\n\(composerLine)\n\n  GPT-5.4 medium · /repo\n\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: command, windowName: windowTitle.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                // Session switches from A to B AFTER async writer check, right before launch closure!
                liveWriter.setValue(convB)
                try await launch { launchedWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: pluginID, state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: convA,
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, pluginID: pluginID, paneState: pane)
            defer { Task { await registry.disable(pluginID) } }

            if isModel {
                coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "codex", conversationID: convA)
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "gpt-5.4", effort: "high"), expectedSelection: .init(model: "gpt-5.4", effort: "medium"), expectedConversationID: convA),
                        paneID: "%1",
                        requireActivePane: true
                    )
                }
            } else {
                let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: pluginID, runtimeID: "runtime", conversationID: convA)
                let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
                #expect(feedback?.outcome == .notSent)
            }
            #expect(syncChecks.value >= 1)
            #expect(launchedWrites.value == 0)
        }
    }

    @Test("R02 (Round 2): OpenCode root session.created / session.deleted revoke stale Host targets and block /models writes while ignoring subagents and old processes")
    func r02Round2OpenCodeRootSessionPropagationAndModelGuard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r02r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let tuiWrites = LockIsolated(0)
        let liveActiveSocket = LockIsolated<OpenCodeActiveSessionState>(.unavailable)
        let models = [AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low")]
        let currentPeer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 100, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })
        let olderPeer = try #require(PluginIngressPeer.capture(peerPID: 111, userID: 501) { pid in
            pid == 111 ? .init(processID: 111, parentProcessID: 100, userID: 501, startSeconds: 1_000, startMicroseconds: 1) : nil
        })
        let runtimeID = "501:123:2000:1"

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in liveActiveSocket.value }
            $0[WorkspaceAgentProcessClient.self].modelContext = { _, _, directory, _ in
                AgentModelContext(
                    invocation: .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21"),
                    environment: [:],
                    directory: directory
                )
            }
            $0[ProcessRunner.self].runWithExactEnvironment = { _, _, _, _, _, _ in
                let catalog = "p/m1\n{\n\"id\":\"m1\",\"name\":\"M1\",\"variants\":{\"low\":{},\"high\":{}}\n}\n"
                return .init(exitCode: 0, stdout: Data(catalog.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode").utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { tuiWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: "ses_A",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_A")

            func sendEvent(_ type: String, properties: [String: Any], peer: PluginIngressPeer? = nil) async throws {
                let data = try JSONSerialization.data(withJSONObject: ["type": type, "properties": properties])
                let frame = IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1"], payload: data)
                _ = await PluginIngressPeer.$current.withValue(peer ?? currentPeer) {
                    await ocCore.handleIngress(frame)
                }
            }

            // 1) Root session A becomes active -> Host publishes ses_A.
            try await sendEvent("session.status", properties: ["sessionID": "ses_A", "status": ["type": "busy"]])
            await coordinator.refreshAgentCommandIdentity()
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_A")

            // 2) Child subagent created + busy + older process event -> MUST NOT hijack ses_A!
            try await sendEvent("session.created", properties: ["info": ["id": "ses_child", "parentID": "ses_A"]])
            try await sendEvent("session.status", properties: ["sessionID": "ses_child", "status": ["type": "busy"]])
            try await sendEvent("session.created", properties: ["info": ["id": "ses_old"]], peer: olderPeer)
            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_A"))

            // 3) New root session B created while pane.claudeSessionID is still stale ses_A ->
            //    Host revokes ses_A target, read returns non-writable snapshot, write for ses_A emits 0 keys!
            try await sendEvent("session.created", properties: ["info": ["id": "ses_B"]])
            _ = coordinator.windowManager.refreshAgentControlTargets()
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget == nil)

            let readSnap = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            #expect(readSnap.conversationID == nil)

            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "m1", effort: "high"), expectedConversationID: "ses_A"),
                    paneID: "%1"
                )
            }
            #expect(tuiWrites.value == 0)

            // 4) session.deleted(ses_B) clears tracked identity to .unknown.
            try await sendEvent("session.deleted", properties: ["info": ["id": "ses_B"]])
            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .unknown)

            // 5) Even if ingress still showed ses_A, live control socket reporting ses_B blocks /models write!
            try await sendEvent("session.status", properties: ["sessionID": "ses_A", "status": ["type": "busy"]])
            liveActiveSocket.setValue(.verified("ses_B"))
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "m1", effort: "high"), expectedConversationID: "ses_A"),
                    paneID: "%1"
                )
            }
            #expect(tuiWrites.value == 0)
        }
    }

    @Test("R04 (Round 2): Native rename rejects stale Host cache when live tmux becomes inactive or reverts title during plugin prep", arguments: ["tmuxInactiveAtLaunch", "tmuxRevertedAtLaunch", "normal"])
    func r04Round2NativeRenameLiveTmuxCheckAtLaunch(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r04r2-\(scenario)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeWrites = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let tmuxActive = LockIsolated(true)
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in
                // Simulate live tmux changing during plugin async prep while Host cache stays stale!
                if scenario == "tmuxInactiveAtLaunch" {
                    tmuxActive.setValue(false)
                } else if scenario == "tmuxRevertedAtLaunch" {
                    windowTitle.setValue("dev")
                }
                return binding
            }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = CodexNativeChatClient.liveValue.rename
            $0[ProcessRunner.self].runWithPreparedLaunch = { _, _, _, _, prepare, launch in
                _ = try await prepare()
                try await launch { nativeWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(#"{"state":"applied","title":"Next"}"#.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value, isActive: tmuxActive.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            if scenario == "normal" {
                #expect(feedback?.outcome == .applied)
                #expect(nativeWrites.value == 1)
            } else {
                #expect(feedback?.outcome == .notSent)
                #expect(nativeWrites.value == 0)
            }
        }
    }

    @Test("R08 (Round 2): Claude verifies expectedSelection against opened /model menu when header is scrolled off-screen", arguments: ["changedOffscreen", "changedVisible", "stable"])
    func r08Round2ClaudeOffscreenMenuVerifiesExpectedSelection(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r08r2-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let rule = String(repeating: "─", count: 80)
        let pickerOpen = LockIsolated(false)
        let commitKeysSent = LockIsolated(0)
        let escapeSent = LockIsolated(0)
        let attempt = LockIsolated(0)
        let effort = LockIsolated("low")
        let models = [AgentModelOption(id: "test-model", name: "Test Model", efforts: ["low", "medium", "high"], defaultEffort: "low", screenNames: ["Test Model"])]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 claude\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.first == "display-message" {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "claude").utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let showHeader = mode != "changedOffscreen" || attempt.value == 0
                    let lines = pickerOpen.value
                        ? ["Select model", "❯ 1. Test Model ✔", "● \(effort.value.capitalized) effort ←/→ to adjust", "Enter to set as default · s to use this session only · Esc to cancel", "", ""]
                        : [showHeader ? "Claude Code v2.1.310" : "Recent answer", showHeader ? "Test Model with \(effort.value) effort · API Usage Billing" : "", rule, "❯\u{a0}\u{1b}[7m \u{1b}[0m", rule, ""]
                    let out = ["80", "6", "2", "3", "1", "1", "0", "claude"].joined(separator: "\u{1f}") + "\n" + lines.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                let joined = args.joined(separator: " ")
                if joined.contains("Escape") {
                    try await launch { escapeSent.withValue { $0 += 1 } }
                    pickerOpen.setValue(false)
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                try await launch { }
                if joined.contains(AgentModelTmuxSubmission.rejection) {
                    attempt.withValue { $0 += 1 }
                    if attempt.value == 1 {
                        if mode != "stable" {
                            effort.setValue("medium")
                        }
                        return .init(exitCode: 0, stdout: Data(AgentModelTmuxSubmission.rejection.utf8), stderr: Data())
                    }
                    pickerOpen.setValue(true)
                } else if joined.contains("Right") {
                    effort.setValue(effort.value == "low" ? "medium" : "high")
                } else if args.contains("s") || joined.contains("-- s") || joined.contains("'--' 's'") {
                    commitKeysSent.withValue { $0 += 1 }
                    pickerOpen.setValue(false)
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            await registry.enable("claude-code", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: Data(), marketplaceSource: root))
            defer { Task { await registry.disable("claude-code") } }
            coordinator.pluginRegistry = registry

            let idlePane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "claude-code", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "claude-conv-1",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([idlePane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "claude-code", conversationID: "claude-conv-1")

            let req = AgentModelControls(
                workspacePane: workspace,
                runtimeID: "runtime",
                selection: .init(model: "test-model", effort: "high"),
                expectedSelection: .init(model: "test-model", effort: "low"),
                expectedConversationID: "claude-conv-1"
            )
            if mode == "stable" {
                let response = try await coordinator.handleAgentModels(req, paneID: "%1")
                #expect(response.selection == .init(model: "test-model", effort: "high"))
                #expect(commitKeysSent.value == 1)
            } else {
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(req, paneID: "%1")
                }
                #expect(commitKeysSent.value == 0)
                if mode == "changedOffscreen" {
                    #expect(escapeSent.value >= 1)
                }
            }
        }
    }

    @Test("R12 (Round 2): Antigravity PreToolUse precheck or missing peer cannot bind old server endpoint onto new instance B", arguments: ["precheck", "unscoped", "orderedOldPeer"])
    func r12Round2AntigravityPrecheckCannotBindOldEndpoint(mode: String) async throws {
        actor OriginHost: PluginHost {
            var current: PluginEventOrigin?
            func setOrigin(_ value: PluginEventOrigin) {
                current = value
            }

            func eventOrigin(paneID _: String) async -> PluginEventOrigin? {
                current
            }

            func setProjects(_: [AgentProject]) async { }
            func sendText(sessionID _: String, _: String) async { }
            func sendKeys(sessionID _: String, _: [PluginTmuxKey]) async { }
            func emit(_: PluginEvent) async { }
            func log(_: LogLine) async { }
            func agentPanes() async -> [String] {
                []
            }
        }
        let host = OriginHost()
        let agy = AntigravityPluginCore(sidecar: EchoPluginCore())
        let temp = FileManager.default.temporaryDirectory
        try await agy.initialize(.init(pluginRoot: temp, stateDir: temp, appVersion: "test", settings: Data(), marketplaceSource: temp), host: host)
        defer { Task { await agy.shutdown() } }

        let convID = UUID().uuidString
        let currentOrigin = PluginEventOrigin(pluginID: "antigravity", paneID: "%1", workspacePane: workspace, conversationID: convID, processID: "200", runtimeID: "501:200:2000:1")
        func makePeer(_ pid: Int32, _ start: UInt64) throws -> PluginIngressPeer {
            try #require(PluginIngressPeer.capture(peerPID: pid + 1, userID: 501) { item in
                .init(processID: item, parentProcessID: item == pid ? 1 : pid, userID: 501, startSeconds: start, startMicroseconds: item == pid ? 1 : 2)
            })
        }
        let peerB = try makePeer(200, 2_000)
        let peerA = try makePeer(100, 1_000)
        let startB = try IngressFrame(pluginID: "antigravity", context: ["TMUX_PANE": "%1"], payload: JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": convID, "sourceSequence": 200]))
        let delayedA = try IngressFrame(pluginID: "antigravity", context: ["TMUX_PANE": "%1", "CTRLX_NATIVE_TOOL_PERMISSION": "1", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5387", "CTRLX_AGY_CSRF_TOKEN": "old-secret"], payload: JSONSerialization.data(withJSONObject: ["hookEventName": "PreToolUse", "toolCall": ["id": "id", "name": "lookup"], "conversationId": convID, "sourceSequence": 100]))

        // B's SessionStart arrives BEFORE Host registers B's origin.
        _ = await PluginIngressPeer.$current.withValue(peerB) { await agy.handleIngress(startB) }
        await host.setOrigin(currentOrigin)

        switch mode {
        case "precheck":
            _ = await PluginIngressPeer.$current.withValue(peerA) {
                await PluginIngressPeer.$isReadOnlyPrecheck.withValue(true) {
                    await agy.handleIngress(delayedA)
                }
            }
        case "unscoped":
            _ = await PluginIngressPeer.$current.withValue(nil) {
                await agy.handleIngress(delayedA)
            }
        default:
            _ = await PluginIngressPeer.$current.withValue(peerA) {
                await agy.handleIngress(delayedA)
            }
        }

        let ctx = AgentSessionControlContext(paneID: "%1", workspacePane: workspace, pluginID: "antigravity", processID: currentOrigin.processID, runtimeID: currentOrigin.runtimeID, identityState: .verified(convID), workingDirectory: "/repo")
        let calls = LockIsolated(0)
        await withDependencies {
            $0[AntigravityConversationClient.self].rename = { _, _, title, _, beforeWrite in
                do {
                    try await MainActor.run {
                        try beforeWrite { calls.withValue { $0 += 1 } }
                    }
                    return .applied(title)
                } catch {
                    return .notSent(reason: "blocked")
                }
            }
        } operation: {
            let outcome = await agy.renameSessionNative("B", context: ctx) { try $0() }
            if case .notSent = outcome {
                #expect(calls.value == 0)
            } else {
                Issue.record("Expected .notSent for stale A endpoint under mode=\(mode), got \(outcome)")
            }
        }
    }

    @Test("R13 (Round 2): AgentWorkflowInputGate.human and AgentModelReadRequests.waitForRead enforce deadline while preserving queue order")
    func r13Round2InputGateAndReadRequestsDeadline() async throws {
        let gate = AgentWorkflowInputGate()
        let (holdStream, releaseHold) = AsyncStream<Void>.makeStream()
        let held = LockIsolated(false)
        let timedOutRan = LockIsolated(false)
        let followerRan = LockIsolated(false)

        let holder = Task {
            try await gate.human(paneID: "%1", editsInput: false) {
                held.setValue(true)
                for await _ in holdStream {
                    break
                }
            }
        }
        while !held.value {
            try await Task.sleep(for: .milliseconds(5))
        }

        await #expect(throws: AgentPaneConfigWriteLockTimeoutError.self) {
            try await gate.human(paneID: "%1", editsInput: false, deadline: ContinuousClock.now + .milliseconds(60)) {
                timedOutRan.setValue(true)
            }
        }
        #expect(timedOutRan.value == false)

        let follower = Task {
            try await gate.human(paneID: "%1", editsInput: false, deadline: ContinuousClock.now + .seconds(5)) {
                followerRan.setValue(true)
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(followerRan.value == false)

        releaseHold.yield()
        releaseHold.finish()
        try await holder.value
        try await follower.value
        #expect(followerRan.value == true)

        // AgentModelReadRequests.waitForRead honors deadline without cancelling the shared read.
        let reads = AgentModelReadRequests()
        let (readHold, releaseRead) = AsyncStream<Void>.makeStream()
        let readStarted = LockIsolated(false)
        let readCompleted = LockIsolated(false)
        let readTask = Task { @MainActor in
            try await reads.read(paneID: "%1", identity: workspace, refresh: false) {
                readStarted.setValue(true)
                for await _ in readHold {
                    break
                }
                readCompleted.setValue(true)
                return AgentModelSnapshot(runtimeID: "runtime", models: [], selection: nil, unavailableReason: nil)
            }
        }
        while !readStarted.value {
            try await Task.sleep(for: .milliseconds(5))
        }

        await #expect(throws: AgentModelError.self) {
            try await reads.waitForRead(paneID: "%1", identity: workspace, deadline: ContinuousClock.now + .milliseconds(60))
        }
        #expect(readCompleted.value == false)
        releaseRead.yield()
        releaseRead.finish()
        _ = try await readTask.value
        #expect(readCompleted.value == true)
    }

    @Test("R15 (Round 2): AgentPaneConfigWriteLock normal handoffs never produce spurious CancellationError under rapid contention")
    func r15Round2ConfigWriteLockNoSpuriousCancellation() async throws {
        let serializer = AgentPaneConfigWriteLock()
        let spuriousCancellations = LockIsolated(0)
        let successes = LockIsolated(0)
        for _ in 0..<2_000 {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        do {
                            try await serializer.withLock(paneID: "%1", deadline: ContinuousClock.now + .seconds(10)) {
                                await Task.yield()
                            }
                            successes.withValue { $0 += 1 }
                        } catch is CancellationError {
                            if !Task.isCancelled {
                                spuriousCancellations.withValue { $0 += 1 }
                            }
                        } catch {
                            Issue.record("Unexpected lock error: \(error)")
                        }
                    }
                }
            }
        }
        #expect(successes.value == 4_000)
        #expect(spuriousCancellations.value == 0)

        // True caller cancellation still throws CancellationError promptly.
        let (holdStream, releaseHold) = AsyncStream<Void>.makeStream()
        let started = LockIsolated(false)
        let holder = Task {
            try await serializer.withLock(paneID: "%1") {
                started.setValue(true)
                for await _ in holdStream {
                    break
                }
            }
        }
        while !started.value {
            try await Task.sleep(for: .milliseconds(5))
        }
        let cancelledWaiter = Task {
            try await serializer.withLock(paneID: "%1", deadline: ContinuousClock.now + .seconds(10)) {
                Issue.record("Cancelled waiter should not execute")
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledWaiter.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelledWaiter.value
        }
        releaseHold.yield()
        releaseHold.finish()
        try await holder.value
    }

    // MARK: - Round 3 Regressions (R02, R04, R13, R17, R18, R19, R20)

    @Test("R02 (Round 3): OpenCode launch-boundary state check blocks /models and TUI rename when bridge switches after async activeSession", arguments: ["models-switched", "models-unknown", "rename-switched"])
    func r02Round3OpenCodeSyncStateCheckBlocksLateSwitch(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r02r3-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let launchedWrites = LockIsolated(0)
        let launchState = LockIsolated<OpenCodeActiveSessionState>(.verified("ses_A"))
        let syncChecks = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let models = [AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low")]
        let runtimeID = "501:123:2000:1"
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in .verified("ses_A") }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in
                syncChecks.withValue { $0 += 1 }
                return launchState.value
            }
            $0[OpenCodeNativeControlClient.self].rename = { _, _, _, _, _, _ in
                .unsupported(reason: "force TUI fallback")
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode", windowName: windowTitle.value).utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                // Bridge switches session AFTER last async activeSession query, right before launch!
                launchState.setValue(mode == "models-unknown" ? .unknown : .verified("ses_B"))
                try await launch { launchedWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let created = try JSONSerialization.data(withJSONObject: ["type": "session.created", "properties": ["info": ["id": "ses_A"]]])
            let frame = IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1"], payload: created)
            _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: "ses_A",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_A")

            if mode.hasPrefix("models-") {
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "m1", effort: "high"), expectedConversationID: "ses_A"),
                        paneID: "%1"
                    )
                }
            } else {
                let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "opencode", runtimeID: runtimeID, conversationID: "ses_A")
                let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
                #expect(feedback?.outcome == .notSent)
            }
            #expect(syncChecks.value >= 1)
            #expect(launchedWrites.value == 0)
        }
    }

    @Test("R02 (Round 3): OpenCode live activeSessionAtLaunch reads verified 0600 state file and rejects unknown, wrong PID, or stale mtime")
    func r02Round3OpenCodeLiveStateFileReader() throws {
        let dir = "/tmp/ctrlx-agent-ctl-\(getuid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        let pid: Int32 = 999_881
        let path = "\(dir)/opencode-\(pid).state.json"
        defer { try? FileManager.default.removeItem(atPath: path) }

        let nowSec = UInt64(Date().timeIntervalSince1970)
        let liveRuntime = "\(getuid()):\(pid):\(max(1, nowSec - 5)):1"
        let futureRuntime = "\(getuid()):\(pid):\(nowSec + 60):1"

        try Data(#"{"pid":999881,"state":"verified","sessionID":"ses_liveA"}"#.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, liveRuntime) == .verified("ses_liveA"))
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, futureRuntime) == .unavailable)

        try Data(#"{"pid":999881,"state":"unknown","sessionID":null}"#.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, liveRuntime) == .unknown)

        try Data(#"{"pid":123456,"state":"verified","sessionID":"ses_wrong"}"#.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, liveRuntime) == .unknown)
    }

    @Test("R20 (Round 3): OpenCode retired root ignores retry and non-explicit busy until explicit ctrlx.session.selected returns")
    func r20Round3OpenCodeRetiredRootAndRetryIsolation() async throws {
        let core = OpenCodePluginCore(sidecar: EchoPluginCore())
        let runtimeID = "501:123:2000:1"
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        func send(_ type: String, properties: [String: Any]) async throws {
            let payload = try JSONSerialization.data(withJSONObject: ["type": type, "properties": properties])
            let frame = IngressFrame(
                pluginID: "opencode",
                context: ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1", "CTRLX_SESSION_SELECTION": "1"],
                payload: payload
            )
            _ = await PluginIngressPeer.$current.withValue(peer) { await core.handleIngress(frame) }
        }

        try await send("session.status", properties: ["sessionID": "ses_A", "status": ["type": "busy"]])
        #expect(core.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_A"))

        // User creates root session B -> A becomes retired.
        try await send("session.created", properties: ["info": ["id": "ses_B"]])
        #expect(core.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_B"))

        // Background retry or non-explicit busy on retired root A must NOT hijack B.
        try await send("session.status", properties: ["sessionID": "ses_A", "status": ["type": "retry"]])
        #expect(core.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_B"))

        try await send("session.status", properties: ["sessionID": "ses_A", "status": ["type": "busy"]])
        #expect(core.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_B"))

        // Explicit user return & submission to A emits ctrlx.session.selected -> restores A.
        try await send("ctrlx.session.selected", properties: ["sessionID": "ses_A"])
        #expect(core.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_A"))
    }

    @Test("R04 (Round 3): TUI rename guards live window_name atomically in tmux and rejects external title change during capture-pane")
    func r04Round3TUIWindowNameGuardAndExternalTitleChange() async throws {
        // 1. Verify tmux format literal escaping and window_name guard presence vs cleanup exemption.
        let escaped = AgentModelTmuxSubmission.escapeTmuxFormatLiteral("a,b}c#d")
        #expect(escaped == "a#,b#}c##d")
        let capture = AgentWorkflowTerminalCapture(
            ansi: "", width: 80, height: 6, cursorX: 2, cursorY: 1,
            cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let guarded = try AgentModelTmuxSubmission.guardedCommands(
            [["send-keys", "-t", "%1", "Enter"]],
            paneID: "%1",
            capture: capture,
            activeWindow: "@1",
            expectedWindowName: "a,b}c#d"
        ).flatMap(\.self).joined(separator: " ")
        #expect(guarded.contains("#{==:#{window_name},a#,b#}c##d}"))
        let cleanupGuarded = try AgentModelTmuxSubmission.guardedCommands(
            [["send-keys", "-t", "%1", "Escape"]],
            paneID: "%1",
            capture: capture,
            activeWindow: "@1",
            expectedWindowName: nil
        ).flatMap(\.self).joined(separator: " ")
        #expect(!cleanupGuarded.contains("#{window_name}"))

        // 2. External tmux renames window from "Next" to "external" during capture-pane -> 0 writes!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r04r3-tui-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionID = UUID().uuidString
        let windowTitle = LockIsolated("dev")
        let writes = LockIsolated(0)
        let sep = String(PaneInfo.fieldSeparator)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in sessionID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in sessionID }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/codex", arguments: [], version: "codex-cli 0.175.0")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") {
                    windowTitle.setValue("external")
                    let out = ["80", "6", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\n  GPT-5.4 medium · /repo\n\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "codex", windowName: windowTitle.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: sessionID,
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: sessionID)
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(feedback?.outcome == .notSent)
            #expect(writes.value == 0)
        }
    }

    @Test("R04 + R13 (Round 3): Native Codex rename runs live check once after process setup and recomputes helper/process timeouts from shared deadline", arguments: ["nativeLateTitle", "nativeLateInactive", "nativeBudget"])
    func r04AndR13Round3NativePreparedLaunchAndSharedBudget(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r04r13-\(scenario)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeWrites = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let tmuxActive = LockIsolated(true)
        let preparing = LockIsolated(false)
        let postPrepareChecks = LockIsolated(0)
        let recordedHelperTimeout = LockIsolated<Double?>(nil)
        let recordedProcessTimeout = LockIsolated<Double?>(nil)
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in
                preparing.setValue(true)
                return binding
            }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = CodexNativeChatClient.liveValue.rename
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    if preparing.value {
                        postPrepareChecks.withValue { $0 += 1 }
                        if scenario == "nativeBudget" {
                            try await Task.sleep(for: .milliseconds(1_250))
                        }
                    }
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value, isActive: tmuxActive.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithPreparedLaunch = { _, initialArgs, _, initialTimeout, prepare, launch in
                // Simulate tmux state changing while ProcessRunner prepares executable/env/pipes!
                if scenario == "nativeLateTitle" {
                    windowTitle.setValue("external")
                } else if scenario == "nativeLateInactive" {
                    tmuxActive.setValue(false)
                }
                let updated = try await prepare()
                let effectiveArgs = updated?.arguments ?? initialArgs
                let effectiveTimeout = updated?.timeout ?? initialTimeout
                recordedHelperTimeout.setValue(effectiveArgs.last.flatMap(Double.init))
                recordedProcessTimeout.setValue(effectiveTimeout)
                try await launch { nativeWrites.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(#"{"state":"applied","title":"Next"}"#.utf8), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(postPrepareChecks.value == 1)
            if scenario == "nativeBudget" {
                #expect(feedback?.outcome == .applied)
                #expect(nativeWrites.value == 1)
                let helper = try #require(recordedHelperTimeout.value)
                let process = try #require(recordedProcessTimeout.value)
                #expect(process <= 6.85)
                #expect(helper <= process)
                #expect(helper <= 6.60)
            } else {
                #expect(feedback?.outcome == .notSent)
                #expect(nativeWrites.value == 0)
            }
        }
    }

    @Test("R17 (Round 3): Codex cold-start persisted recovery probes live writer once and transient missing writer recovers on next refresh", arguments: ["coldStored", "coldFresh", "coldMismatch", "hookTemporaryMissing"])
    func r17Round3CodexColdStartAndTransientMissingRecovery(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r17-\(scenario)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionID = UUID().uuidString
        let writerChecks = LockIsolated(0)
        let sep = String(PaneInfo.fieldSeparator)
        let fullPane = PaneState(
            paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
            isActive: true, windowName: "dev",
            agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )
        let stored = try LockIsolated<AgentSessionIdentity?>(
            scenario == "coldFresh"
                ? nil
                : AgentSessionIdentity(source: #require(AgentForkSource(pane: fullPane)), processID: "123", runtimeID: "runtime")
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = {
                stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in
                writerChecks.withValue { $0 += 1 }
                if scenario == "hookTemporaryMissing", writerChecks.value == 1 {
                    return nil
                }
                if scenario == "coldMismatch" {
                    return UUID().uuidString
                }
                return sessionID
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            var initialPane = fullPane
            if scenario.hasPrefix("cold") {
                initialPane.agentSession = nil
                initialPane.claudeSessionID = nil
            }
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: initialPane)
            defer { Task { await registry.disable("codex") } }

            var targets: [String?] = []
            for _ in 1...3 {
                await coordinator.refreshAgentCommandIdentity()
                targets.append(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID)
            }
            let finalPane = try #require(coordinator.windowManager.paneStates["%1"])
            #expect(finalPane.claudeSessionID == sessionID)

            switch scenario {
            case "coldStored",
                 "coldFresh":
                #expect(targets == [sessionID, sessionID, sessionID])
                #expect(writerChecks.value == 1)
            case "coldMismatch":
                #expect(targets == [nil, nil, nil])
            case "hookTemporaryMissing":
                #expect(targets == [nil, sessionID, sessionID])
                #expect(writerChecks.value == 2)
            default:
                Issue.record("Unexpected scenario \(scenario)")
            }
        }
    }

    @Test("R18 (Round 3): OpenCode placeholder %1 allows pinned read and confirmed model switch while rejecting real conversation conflicts", arguments: ["placeholder", "realConflict"])
    func r18Round3OpenCodePlaceholderFinalReturnCheck(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r18-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let runtimeID = "501:123:2000:1"
        let step = LockIsolated(0)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let captureData = try Data(contentsOf: repoRoot.appendingPathComponent("plugins/opencode/tests/fixtures/model-matches.json"))
        let raw = try #require(try JSONSerialization.jsonObject(with: captureData) as? [String: Any])
        let picker = try #require(raw["ansi"] as? String)
            .replacingOccurrences(of: "\u{1b}[38;5;232mFixture One Plus\u{1b}[0m", with: "\u{1b}[38;5;232mFixture One     \u{1b}[0m")
            .replacingOccurrences(of: "\u{1b}[38;5;255mFixture One\u{1b}[38;5;15m" + String(repeating: " ", count: 34), with: "\u{1b}[38;5;255mFixture One Plus\u{1b}[38;5;15m" + String(repeating: " ", count: 29))
        let models = [
            AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low"),
            AgentModelOption(id: "wanted", name: "Fixture One", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "other", name: "Fixture One Plus", efforts: [], defaultEffort: nil),
        ]
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in .verified("ses_A") }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in .verified("ses_A") }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode").utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    if step.value == 1 {
                        let out = ["100", "32", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + picker + "\n"
                        return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                    }
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", step.value == 2 ? "┃  Build · Fixture One" : "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                let batch = args.joined(separator: " ").replacingOccurrences(of: "'", with: "")
                let isModels = batch.contains("/models") || batch.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ").contains("2f 6d 6f 64 65 6c 73")
                try await launch {
                    if isModels {
                        step.setValue(1)
                    }
                    if batch.contains("Enter") {
                        step.setValue(2)
                    }
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let created = try JSONSerialization.data(withJSONObject: ["type": "session.created", "properties": ["info": ["id": "ses_A"]]])
            let frame = IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1"], payload: created)
            _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: mode == "placeholder" ? "%1" : "ses_B",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_A")

            if mode == "placeholder" {
                let pinned = try await coordinator.handleAgentModels(.init(workspacePane: workspace, expectedConversationID: "ses_A"), paneID: "%1")
                #expect(pinned.conversationID == "ses_A")

                let updated = try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedSelection: pinned.selection, expectedConversationID: "ses_A"),
                    paneID: "%1"
                )
                #expect(updated.selection == .init(model: "wanted", effort: nil))
                #expect(step.value == 2)
            } else {
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(.init(workspacePane: workspace, expectedConversationID: "ses_A"), paneID: "%1")
                }
            }
        }
    }

    @Test("R19 (Round 3): Antigravity successor SessionStart registers endpoint even while Host eventOrigin still points to old process A", arguments: ["staleOrigin", "freshOrigin", "scoped", "unscoped", "lateOldHookAfterB"])
    func r19Round3AntigravityStaleOriginAndSharedShellIsolation(mode: String) async throws {
        actor OriginHost: PluginHost {
            var current: PluginEventOrigin?
            func setOrigin(_ value: PluginEventOrigin) {
                current = value
            }

            func eventOrigin(paneID _: String) async -> PluginEventOrigin? {
                current
            }

            func setProjects(_: [AgentProject]) async { }
            func sendText(sessionID _: String, _: String) async { }
            func sendKeys(sessionID _: String, _: [PluginTmuxKey]) async { }
            func emit(_: PluginEvent) async { }
            func log(_: LogLine) async { }
            func agentPanes() async -> [String] {
                []
            }
        }

        let host = OriginHost()
        let agy = AntigravityPluginCore(sidecar: EchoPluginCore())
        let temp = FileManager.default.temporaryDirectory
        try await agy.initialize(.init(pluginRoot: temp, stateDir: temp, appVersion: "test", settings: Data(), marketplaceSource: temp), host: host)
        defer { Task { await agy.shutdown() } }

        let convID = UUID().uuidString
        let originA = PluginEventOrigin(pluginID: "antigravity", paneID: "%1", workspacePane: workspace, conversationID: convID, processID: "100", runtimeID: "501:100:1000:1")
        let originB = PluginEventOrigin(pluginID: "antigravity", paneID: "%1", workspacePane: workspace, conversationID: convID, processID: "200", runtimeID: "501:200:2000:1")

        // Include shared zsh (pid 50) & tmux (pid 10) ancestors to mirror real macOS chains.
        func makePeer(hookPID: Int32, hookStart: UInt64, agyPID: Int32, agyStart: UInt64) throws -> PluginIngressPeer {
            try #require(PluginIngressPeer.capture(peerPID: hookPID, userID: 501) { pid in
                switch pid {
                case hookPID: .init(processID: hookPID, parentProcessID: agyPID, userID: 501, startSeconds: hookStart, startMicroseconds: 2)
                case agyPID: .init(processID: agyPID, parentProcessID: 50, userID: 501, startSeconds: agyStart, startMicroseconds: 1)
                case 50: .init(processID: 50, parentProcessID: 10, userID: 501, startSeconds: 500, startMicroseconds: 1)
                case 10: .init(processID: 10, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 1)
                default: nil
                }
            })
        }

        let peerB = try makePeer(hookPID: 201, hookStart: 2_000, agyPID: 200, agyStart: 2_000)
        let peerA = try makePeer(hookPID: 101, hookStart: 1_000, agyPID: 100, agyStart: 1_000)
        let peerALateChild = try makePeer(hookPID: 105, hookStart: 2_500, agyPID: 100, agyStart: 1_000)

        let hasBEndpoint = ["staleOrigin", "freshOrigin", "lateOldHookAfterB"].contains(mode)
        if mode == "staleOrigin" || mode == "lateOldHookAfterB" {
            await host.setOrigin(originA)
        } else if mode == "freshOrigin" {
            await host.setOrigin(originB)
        }

        let startB = try IngressFrame(
            pluginID: "antigravity",
            context: hasBEndpoint ? ["TMUX_PANE": "%1", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5431", "CTRLX_AGY_CSRF_TOKEN": "tok-B"] : ["TMUX_PANE": "%1"],
            payload: JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": convID, "sourceSequence": 200])
        )
        let oldFrameA = try IngressFrame(
            pluginID: "antigravity",
            context: ["TMUX_PANE": "%1", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5387", "CTRLX_AGY_CSRF_TOKEN": "tok-A"],
            payload: JSONSerialization.data(withJSONObject: ["hookEventName": "PreToolUse", "conversationId": convID, "sourceSequence": 100])
        )

        await PluginIngressPeer.$current.withValue(peerB) {
            let deferred = await agy.deferIngress(startB, emit: { _ in })
            if !deferred {
                _ = await agy.handleIngress(startB)
            }
        }
        await host.setOrigin(originB)

        if mode == "scoped" {
            _ = await PluginIngressPeer.$current.withValue(peerA) { await agy.handleIngress(oldFrameA) }
        } else if mode == "unscoped" {
            _ = await PluginIngressPeer.$current.withValue(nil) { await agy.handleIngress(oldFrameA) }
        } else if mode == "lateOldHookAfterB" {
            _ = await PluginIngressPeer.$current.withValue(peerALateChild) { await agy.handleIngress(oldFrameA) }
        }

        let ctx = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
            processID: originB.processID, runtimeID: originB.runtimeID, identityState: .verified(convID), workingDirectory: "/repo"
        )
        let calls = LockIsolated(0)
        let usedAddress = LockIsolated<String?>(nil)
        await withDependencies {
            $0[AntigravityConversationClient.self].rename = { endpoint, _, title, _, beforeWrite in
                usedAddress.setValue(endpoint.address)
                do {
                    try await MainActor.run {
                        try beforeWrite { calls.withValue { $0 += 1 } }
                    }
                    return .applied(title)
                } catch {
                    return .notSent(reason: "blocked")
                }
            }
        } operation: {
            let outcome = await agy.renameSessionNative("B", context: ctx) { try $0() }
            if hasBEndpoint {
                #expect(outcome == .applied("B"))
                #expect(calls.value == 1)
                #expect(usedAddress.value == "127.0.0.1:5431")
            } else {
                if case let .notSent(_, fallback) = outcome {
                    #expect(fallback)
                } else {
                    Issue.record("Expected fallback .notSent under mode=\(mode), got \(outcome)")
                }
                #expect(calls.value == 0)
            }
        }
    }

    // MARK: - Round 4 Regressions (R02, R21)

    @Test("R02 (Round 4): OpenCode fails closed when launch snapshot disappears after live activeSession while keeping legacy unavailable bridges working", arguments: ["models-missing", "confirm-missing", "rename-missing", "legacy-unavailable"])
    func r02Round4OpenCodeMissingSnapshotFailClosedAndLegacyControl(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r02r4-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let runtimeID = "501:123:2000:1"
        let launchState = LockIsolated<OpenCodeActiveSessionState>(
            mode == "confirm-missing" ? .verified("ses_A") : .unavailable
        )
        let modelsSent = LockIsolated(0)
        let confirmEnterSent = LockIsolated(0)
        let renameSent = LockIsolated(0)
        let step = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let captureData = try Data(contentsOf: repoRoot.appendingPathComponent("plugins/opencode/tests/fixtures/model-matches.json"))
        let raw = try #require(try JSONSerialization.jsonObject(with: captureData) as? [String: Any])
        let picker = try #require(raw["ansi"] as? String)
            .replacingOccurrences(of: "\u{1b}[38;5;232mFixture One Plus\u{1b}[0m", with: "\u{1b}[38;5;232mFixture One     \u{1b}[0m")
            .replacingOccurrences(of: "\u{1b}[38;5;255mFixture One\u{1b}[38;5;15m" + String(repeating: " ", count: 34), with: "\u{1b}[38;5;255mFixture One Plus\u{1b}[38;5;15m" + String(repeating: " ", count: 29))
        let models = [
            AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low"),
            AgentModelOption(id: "wanted", name: "Fixture One", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "other", name: "Fixture One Plus", efforts: [], defaultEffort: nil),
        ]
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in
                mode == "legacy-unavailable" ? .unavailable : .verified("ses_A")
            }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in
                launchState.value
            }
            $0[OpenCodeNativeControlClient.self].rename = { _, _, _, _, _, _ in
                .notSent(reason: "control socket transient failure", fallbackEligible: true)
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode", windowName: windowTitle.value).utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    if step.value == 1 {
                        let out = ["100", "32", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + picker + "\n"
                        return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                    }
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", step.value == 2 ? "┃  Build · Fixture One" : "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                let batch = args.joined(separator: " ").replacingOccurrences(of: "'", with: "")
                let isModels = batch.contains("/models") || batch.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ").contains("2f 6d 6f 64 65 6c 73")
                let isEnter = batch.contains("Enter")
                if mode == "confirm-missing", isEnter {
                    // Snapshot disappears right before the picker confirm Enter!
                    launchState.setValue(.unavailable)
                }
                try await launch {
                    if isModels {
                        modelsSent.withValue { $0 += 1 }
                        step.setValue(1)
                    } else if isEnter {
                        confirmEnterSent.withValue { $0 += 1 }
                        step.setValue(2)
                    } else if !batch.contains("Escape") {
                        renameSent.withValue { $0 += 1 }
                    }
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let created = try JSONSerialization.data(withJSONObject: ["type": "session.created", "properties": ["info": ["id": "ses_A"]]])
            let frame = IngressFrame(pluginID: "opencode", context: ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1"], payload: created)
            _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: "ses_A",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_A")

            switch mode {
            case "models-missing":
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_A"),
                        paneID: "%1"
                    )
                }
                #expect(modelsSent.value == 0)
                #expect(confirmEnterSent.value == 0)
            case "confirm-missing":
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_A"),
                        paneID: "%1"
                    )
                }
                #expect(modelsSent.value == 1)
                #expect(confirmEnterSent.value == 0)
            case "rename-missing":
                let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "opencode", runtimeID: runtimeID, conversationID: "ses_A")
                let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: target)
                #expect(feedback?.outcome == .notSent)
                #expect(renameSent.value == 0)
            case "legacy-unavailable":
                let updated = try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_A"),
                    paneID: "%1"
                )
                #expect(updated.selection == .init(model: "wanted", effort: nil))
                #expect(modelsSent.value == 1)
                #expect(confirmEnterSent.value == 1)
            default:
                Issue.record("Unexpected mode \(mode)")
            }
        }
    }

    @Test("R02 (Round 4): Live activeSessionAtLaunch returns .unknown (never .unavailable) when a private control socket exists without a fresh state file")
    func r02Round4LiveControlSocketMissingOrStaleStateFileFailsClosed() throws {
        let dir = "/tmp/ctrlx-agent-ctl-\(getuid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        let pid: Int32 = 999_882
        let sockPath = "\(dir)/opencode-\(pid).sock"
        let statePath = "\(dir)/opencode-\(pid).state.json"
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            try? FileManager.default.removeItem(atPath: statePath)
        }
        try? FileManager.default.removeItem(atPath: sockPath)
        try? FileManager.default.removeItem(atPath: statePath)

        // Create a real private 0600 Unix domain socket owned by current uid.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer {
            if fd >= 0 {
                close(fd)
            }
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sockPath)

        let nowSec = UInt64(Date().timeIntervalSince1970)
        let liveRuntime = "\(getuid()):\(pid):\(max(1, nowSec - 5)):1"
        let futureRuntime = "\(getuid()):\(pid):\(nowSec + 60):1"

        // 1. Socket exists, state file missing -> .unknown (fail closed!)
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, liveRuntime) == .unknown)

        // 2. Socket exists, state file mtime older than process start -> .unknown (fail closed!)
        try Data(#"{"pid":999882,"state":"verified","sessionID":"ses_oldA","epoch":7}"#.utf8).write(to: URL(fileURLWithPath: statePath))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statePath)
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, futureRuntime) == .unknown)

        // 3. Republished fresh state file -> recovers to .verified("ses_B")!
        try Data(#"{"pid":999882,"state":"verified","sessionID":"ses_B","epoch":8}"#.utf8).write(to: URL(fileURLWithPath: statePath))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statePath)
        #expect(OpenCodeNativeControlClient.liveValue.activeSessionAtLaunch(pid, liveRuntime) == .verified("ses_B"))
    }

    @Test("R21 (Round 4): OpenCode retired root background busy does not clobber Host control target or block active root completion", arguments: [false, true])
    func r21Round4OpenCodeRetiredRootBusyPreservesHostTargetAndCompletion(workflowMode: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r21-\(workflowMode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let runtimeID = "501:123:2000:1"
        let liveActive = LockIsolated<String>("")
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in
                liveActive.value.isEmpty ? .unknown : .verified(liveActive.value)
            }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in
                liveActive.value.isEmpty ? .unknown : .verified(liveActive.value)
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode").utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: nil,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.refreshAgentCommandIdentity()

            var seq: UInt64 = 0
            @MainActor
            func deliver(
                rawType: String,
                rawProps: [String: Any],
                liveBridgeRoot: String,
                translatedSessionID: String? = nil,
                translatedState: AgentState? = nil,
                conversationStarted: Bool = false
            ) async throws -> Bool {
                seq += 1
                liveActive.setValue(liveBridgeRoot)
                let frame = try IngressFrame(
                    pluginID: "opencode",
                    context: workflowMode
                        ? ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1", "CTRLX_WORKFLOW_VERSION": "1", "CTRLX_INGRESS_ACK": "1"]
                        : ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "run-1"],
                    payload: JSONSerialization.data(withJSONObject: ["type": rawType, "properties": rawProps, "sourceSequence": seq])
                )
                _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }
                var accepted = false
                if let translatedSessionID, let translatedState {
                    let event = PluginEvent(
                        pluginID: "opencode",
                        sessionID: translatedSessionID,
                        state: translatedState,
                        tmuxPane: "%1",
                        projectPath: "/repo",
                        conversationStarted: conversationStarted,
                        sourceSequence: seq
                    )
                    accepted = await coordinator.withCurrentPluginEvent(event, peer: peer) {
                        await coordinator.windowManager.applyState(
                            pluginID: "opencode",
                            sessionID: event.sessionID,
                            state: translatedState,
                            tmuxPane: "%1",
                            projectPath: "/repo"
                        )
                    }
                }
                _ = coordinator.windowManager.refreshAgentControlTargets()
                return accepted
            }

            // 1. Lifecycle started -> placeholder "%1"
            _ = try await deliver(rawType: "ctrlx.lifecycle.started", rawProps: [:], liveBridgeRoot: "", translatedSessionID: "%1", translatedState: .idle, conversationStarted: true)
            // 2. A selected & working
            _ = try await deliver(rawType: "ctrlx.session.selected", rawProps: ["sessionID": "ses_A"], liveBridgeRoot: "ses_A")
            _ = try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], liveBridgeRoot: "ses_A", translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_A")

            // 3. B created, selected & working
            _ = try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_B"]], liveBridgeRoot: "ses_B")
            _ = try await deliver(rawType: "ctrlx.session.selected", rawProps: ["sessionID": "ses_B"], liveBridgeRoot: "ses_B")
            _ = try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_B", "status": ["type": "busy"]], liveBridgeRoot: "ses_B", translatedSessionID: "ses_B", translatedState: .working, conversationStarted: true)
            #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == "ses_B")
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_B")

            // 4. Retired A reports background retry & busy (sidecar emits conversationStarted: false) -> Host rejects both!
            let retryAccepted = try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "retry", "attempt": 2]], liveBridgeRoot: "ses_B", translatedSessionID: "ses_A", translatedState: .working, conversationStarted: false)
            let busyAccepted = try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], liveBridgeRoot: "ses_B", translatedSessionID: "ses_A", translatedState: .working, conversationStarted: false)
            #expect(!retryAccepted)
            #expect(!busyAccepted)
            #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == "ses_B")
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_B")
            let resolvedB = try await coordinator.resolveAgentControlIdentity(paneID: "%1", detected: .init(path: "/repo", pluginID: "opencode", processIDs: ["123"]))
            #expect(resolvedB.identityState == .verified("ses_B"))

            // 5. B finishes -> Host accepts completion and clears active working state!
            let bDoneAccepted = try await deliver(
                rawType: workflowMode ? "ctrlx.workflow.completed" : "session.status",
                rawProps: workflowMode ? ["sessionID": "ses_B", "status": "succeeded"] : ["sessionID": "ses_B", "status": ["type": "idle"]],
                liveBridgeRoot: "ses_B",
                translatedSessionID: "ses_B",
                translatedState: .doneWorking(summary: "done"),
                conversationStarted: false
            )
            #expect(bDoneAccepted)
            #expect(coordinator.windowManager.paneStates["%1"]?.agentSession?.state.isActiveWorking == false)
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_B")

            // 6. Explicit return to A -> sidecar emits conversationStarted: true -> Host cleanly rebinds to ses_A!
            _ = try await deliver(rawType: "ctrlx.session.selected", rawProps: ["sessionID": "ses_A"], liveBridgeRoot: "ses_A")
            let aReturnAccepted = try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], liveBridgeRoot: "ses_A", translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            #expect(aReturnAccepted)
            #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == "ses_A")
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_A")
        }
    }

    // MARK: - Round 5 Regressions (R22, R23)

    @Test("R22 (Round 5): Legacy 0.2.3 OpenCode bridge revokes control target when retired root A becomes busy again and sends zero keys for stale B requests", arguments: ["before-return-B-works", "after-return-models-blocked", "after-return-rename-blocked"])
    func r22Round5OpenCodeLegacy023ReturnToRetiredRootRevokesTarget(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r22-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let runtimeID = "501:123:2000:1"
        let modelsSent = LockIsolated(0)
        let confirmSent = LockIsolated(0)
        let renameSent = LockIsolated(0)
        let step = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let captureData = try Data(contentsOf: repoRoot.appendingPathComponent("plugins/opencode/tests/fixtures/model-matches.json"))
        let raw = try #require(try JSONSerialization.jsonObject(with: captureData) as? [String: Any])
        let picker = try #require(raw["ansi"] as? String)
            .replacingOccurrences(of: "\u{1b}[38;5;232mFixture One Plus\u{1b}[0m", with: "\u{1b}[38;5;232mFixture One     \u{1b}[0m")
            .replacingOccurrences(of: "\u{1b}[38;5;255mFixture One\u{1b}[38;5;15m" + String(repeating: " ", count: 34), with: "\u{1b}[38;5;255mFixture One Plus\u{1b}[38;5;15m" + String(repeating: " ", count: 29))
        let models = [
            AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low"),
            AgentModelOption(id: "wanted", name: "Fixture One", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "other", name: "Fixture One Plus", efforts: [], defaultEffort: nil),
        ]
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            // Legacy 0.2.3 has NO control socket and NO state snapshot file.
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in .unavailable }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in .unavailable }
            $0[OpenCodeNativeControlClient.self].rename = { _, _, _, _, _, _ in
                .notSent(reason: "OpenCode native control socket is unavailable.", fallbackEligible: true)
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode", windowName: windowTitle.value).utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    if step.value == 1 {
                        let out = ["100", "32", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + picker + "\n"
                        return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                    }
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", step.value == 2 ? "┃  Build · Fixture One" : "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                let batch = args.joined(separator: " ").replacingOccurrences(of: "'", with: "")
                let isModels = batch.contains("/models") || batch.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ").contains("2f 6d 6f 64 65 6c 73")
                let isEnter = batch.contains("Enter")
                try await launch {
                    if isModels {
                        modelsSent.withValue { $0 += 1 }
                        step.setValue(1)
                    } else if isEnter {
                        confirmSent.withValue { $0 += 1 }
                        step.setValue(2)
                    } else if !batch.contains("Escape") {
                        renameSent.withValue { $0 += 1 }
                    }
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: nil,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.refreshAgentCommandIdentity()

            // Legacy 0.2.3 context: NO CTRLX_SESSION_SELECTION, NO CTRLX_WORKFLOW_VERSION.
            let legacyContext = ["TMUX_PANE": "%1", "OPENCODE_RUN_ID": "legacy-023-run", "OPENCODE_PROJECT_DIR": "/repo"]
            var seq: UInt64 = 0
            @MainActor
            func deliver(
                rawType: String,
                rawProps: [String: Any],
                translatedSessionID: String? = nil,
                translatedState: AgentState? = nil,
                conversationStarted: Bool = false
            ) async throws {
                seq += 1
                let frame = try IngressFrame(
                    pluginID: "opencode",
                    context: legacyContext,
                    payload: JSONSerialization.data(withJSONObject: ["type": rawType, "properties": rawProps, "sourceSequence": seq])
                )
                _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }
                if let translatedSessionID, let translatedState {
                    let event = PluginEvent(
                        pluginID: "opencode",
                        sessionID: translatedSessionID,
                        state: translatedState,
                        tmuxPane: "%1",
                        projectPath: "/repo",
                        conversationStarted: conversationStarted,
                        sourceSequence: seq
                    )
                    _ = await coordinator.withCurrentPluginEvent(event, peer: peer) {
                        await coordinator.windowManager.applyState(
                            pluginID: "opencode",
                            sessionID: event.sessionID,
                            state: translatedState,
                            tmuxPane: "%1",
                            projectPath: "/repo"
                        )
                    }
                }
                _ = coordinator.windowManager.refreshAgentControlTargets()
            }

            // 1-7: A completes, B completes (exact 0.2.3 sequence).
            try await deliver(rawType: "ctrlx.lifecycle.started", rawProps: [:], translatedSessionID: "%1", translatedState: .idle, conversationStarted: true)
            try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_A"]])
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "idle"]], translatedSessionID: "ses_A", translatedState: .doneWorking(summary: "A"))
            try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_B"]])
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_B", "status": ["type": "busy"]], translatedSessionID: "ses_B", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_B", "status": ["type": "idle"]], translatedSessionID: "ses_B", translatedState: .doneWorking(summary: "B"))

            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_B")

            if mode == "before-return-B-works" {
                #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_B")
                let updated = try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_B"),
                    paneID: "%1",
                    requireActivePane: true
                )
                #expect(updated.selection == .init(model: "wanted", effort: nil))
                #expect(modelsSent.value == 1)
                #expect(confirmSent.value == 1)
                return
            }

            // 8-9: User returns to existing A on 0.2.3 -> only busy & idle arrive (no ctrlx.session.selected).
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: false)
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "idle"]], translatedSessionID: "ses_A", translatedState: .doneWorking(summary: "A2"), conversationStarted: false)

            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .unknown)
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget == nil)
            let resolved = try await coordinator.resolveAgentControlIdentity(paneID: "%1", detected: .init(path: "/repo", pluginID: "opencode", processIDs: ["123"]))
            #expect(resolved.identityState == .unknown)

            if mode == "after-return-models-blocked" {
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, expectedConversationID: "ses_B"),
                        paneID: "%1",
                        requireActivePane: true
                    )
                }
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_B"),
                        paneID: "%1",
                        requireActivePane: true
                    )
                }
                #expect(modelsSent.value == 0)
                #expect(confirmSent.value == 0)
            } else {
                let staleTarget = AgentSessionControlTarget(workspacePane: workspace, pluginID: "opencode", runtimeID: runtimeID, conversationID: "ses_B")
                let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: staleTarget)
                #expect(feedback?.outcome == .notSent)
                #expect(renameSent.value == 0)
            }
        }
    }

    @Test("R23 (Round 5): Legacy 0.3.0 OpenCode bridge recovers verified root A via ctrlx.workflow.submitted without ctrlx.session.selected while rejecting stale B")
    func r23Round5OpenCodeLegacy030WorkflowSubmittedRecoversTargetWithoutSelectedFrame() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r23-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let runtimeID = "501:123:2000:1"
        let writes = LockIsolated(0)
        let models = [
            AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low"),
            AgentModelOption(id: "wanted", name: "Fixture One", efforts: [], defaultEffort: nil),
        ]
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            // Legacy 0.3.0 has NO control socket and NO state snapshot file.
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in .unavailable }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in .unavailable }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode").utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: nil,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.refreshAgentCommandIdentity()

            // Legacy 0.3.0 context: workflow bridge enabled, NO CTRLX_SESSION_SELECTION, NO ctrlx.session.selected frames.
            let context030 = [
                "TMUX_PANE": "%1",
                "OPENCODE_RUN_ID": "legacy-030-run",
                "CTRLX_WORKFLOW_VERSION": "1",
                "CTRLX_INGRESS_ACK": "1",
                "OPENCODE_PROJECT_DIR": "/repo",
            ]
            var seq: UInt64 = 0
            @MainActor
            func deliver(
                rawType: String,
                rawProps: [String: Any],
                translatedSessionID: String? = nil,
                translatedState: AgentState? = nil,
                conversationStarted: Bool = false
            ) async throws {
                seq += 1
                let frame = try IngressFrame(
                    pluginID: "opencode",
                    context: context030,
                    payload: JSONSerialization.data(withJSONObject: ["type": rawType, "properties": rawProps, "sourceSequence": seq])
                )
                _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }
                if let translatedSessionID, let translatedState {
                    let event = PluginEvent(
                        pluginID: "opencode",
                        sessionID: translatedSessionID,
                        state: translatedState,
                        tmuxPane: "%1",
                        projectPath: "/repo",
                        conversationStarted: conversationStarted,
                        sourceSequence: seq
                    )
                    _ = await coordinator.withCurrentPluginEvent(event, peer: peer) {
                        await coordinator.windowManager.applyState(
                            pluginID: "opencode",
                            sessionID: event.sessionID,
                            state: translatedState,
                            tmuxPane: "%1",
                            projectPath: "/repo"
                        )
                    }
                }
                _ = coordinator.windowManager.refreshAgentControlTargets()
            }

            // A -> B (both complete cleanly).
            try await deliver(rawType: "ctrlx.lifecycle.started", rawProps: [:], translatedSessionID: "%1", translatedState: .idle, conversationStarted: true)
            try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_A"]])
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u0", "transcriptPath": "/tmp/a.jsonl", "text": "A"], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u0", "transcriptPath": "/tmp/a.jsonl", "text": "AnsA", "status": "succeeded"], translatedSessionID: "ses_A", translatedState: .doneWorking(summary: "AnsA"))
            try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_B"]])
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_B", "nativeTurnID": "msg_u1", "transcriptPath": "/tmp/b.jsonl", "text": "B"], translatedSessionID: "ses_B", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_B", "nativeTurnID": "msg_u1", "transcriptPath": "/tmp/b.jsonl", "text": "AnsB", "status": "succeeded"], translatedSessionID: "ses_B", translatedState: .doneWorking(summary: "AnsB"))
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_B")

            // Malformed workflow submit or late completion without submitted for retired A must stay ignored!
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_A", "nativeTurnID": "bad", "transcriptPath": "relative.jsonl", "text": "bad"])
            try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u0", "transcriptPath": "/tmp/a.jsonl", "text": "LateA", "status": "succeeded"])
            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_B"))

            // Valid 0.3.0 ctrlx.workflow.submitted for A (no ctrlx.session.selected) recovers A cleanly!
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u2", "transcriptPath": "/tmp/a.jsonl", "text": "ReturnA"], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], translatedSessionID: "ses_A", translatedState: .working)
            try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u2", "transcriptPath": "/tmp/a.jsonl", "text": "AnsA2", "status": "succeeded"], translatedSessionID: "ses_A", translatedState: .doneWorking(summary: "AnsA2"))

            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_A"))
            #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == "ses_A")
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_A")

            // A pinned read succeeds; stale B read & write are rejected with 0 keys!
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_A")
            let readA = try await coordinator.handleAgentModels(
                .init(workspacePane: workspace, expectedConversationID: "ses_A"),
                paneID: "%1",
                requireActivePane: true
            )
            #expect(readA.conversationID == "ses_A")

            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, expectedConversationID: "ses_B"),
                    paneID: "%1",
                    requireActivePane: true
                )
            }
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_B"),
                    paneID: "%1",
                    requireActivePane: true
                )
            }
            #expect(writes.value == 0)
        }
    }

    // MARK: - Round 6 Regression (R22 · 0.3.0 missing submit)

    @Test("R22 (Round 6): Legacy 0.3.0 bridge revokes B control target when returning to A without delivered workflow submit and sends zero keys for stale B", arguments: ["connection-drop-models", "connection-drop-rename", "sdk-empty-models", "sdk-empty-rename", "stay-on-B-control"])
    func r22Round6OpenCodeLegacy030MissingSubmitRevokesTarget(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-r22r6-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let runtimeID = "501:123:2000:1"
        let modelsSent = LockIsolated(0)
        let confirmSent = LockIsolated(0)
        let renameSent = LockIsolated(0)
        let step = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let captureData = try Data(contentsOf: repoRoot.appendingPathComponent("plugins/opencode/tests/fixtures/model-matches.json"))
        let raw = try #require(try JSONSerialization.jsonObject(with: captureData) as? [String: Any])
        let picker = try #require(raw["ansi"] as? String)
            .replacingOccurrences(of: "\u{1b}[38;5;232mFixture One Plus\u{1b}[0m", with: "\u{1b}[38;5;232mFixture One     \u{1b}[0m")
            .replacingOccurrences(of: "\u{1b}[38;5;255mFixture One\u{1b}[38;5;15m" + String(repeating: " ", count: 34), with: "\u{1b}[38;5;255mFixture One Plus\u{1b}[38;5;15m" + String(repeating: " ", count: 29))
        let models = [
            AgentModelOption(id: "m1", name: "M1", efforts: ["low", "high"], defaultEffort: "low"),
            AgentModelOption(id: "wanted", name: "Fixture One", efforts: [], defaultEffort: nil),
            AgentModelOption(id: "other", name: "Fixture One Plus", efforts: [], defaultEffort: nil),
        ]
        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            pid == 123 ? .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 2_000, startMicroseconds: 1) : nil
        })

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in runtimeID }
            // Legacy 0.3.0 has NO control socket and NO state snapshot file.
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in .unavailable }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in .unavailable }
            $0[OpenCodeNativeControlClient.self].rename = { _, _, _, _, _, _ in
                .notSent(reason: "OpenCode native control socket is unavailable.", fallbackEligible: true)
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Next")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(command: "opencode", windowName: windowTitle.value).utf8), stderr: Data())
                }
                if args.first == "if-shell" {
                    if step.value == 1 {
                        let out = ["100", "32", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + picker + "\n"
                        return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                    }
                    let rows = ["Prev", "┃  ", "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m", "┃  ", step.value == 2 ? "┃  Build · Fixture One" : "┃  Build · M1", "╹" + String(repeating: "▀", count: 79), ""]
                    let out = ["80", "\(rows.count)", "3", "2", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                let batch = args.joined(separator: " ").replacingOccurrences(of: "'", with: "")
                let isModels = batch.contains("/models") || batch.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ").contains("2f 6d 6f 64 65 6c 73")
                let isEnter = batch.contains("Enter")
                try await launch {
                    if isModels {
                        modelsSent.withValue { $0 += 1 }
                        step.setValue(1)
                    } else if isEnter {
                        confirmSent.withValue { $0 += 1 }
                        step.setValue(2)
                    } else if !batch.contains("Escape") {
                        renameSent.withValue { $0 += 1 }
                    }
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry

            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: runtimeID),
                claudeSessionID: nil,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])
            await coordinator.refreshAgentCommandIdentity()

            let context030 = [
                "TMUX_PANE": "%1",
                "OPENCODE_RUN_ID": "legacy-030-missing-submit",
                "CTRLX_WORKFLOW_VERSION": "1",
                "CTRLX_INGRESS_ACK": "1",
                "OPENCODE_PROJECT_DIR": "/repo",
            ]
            var seq: UInt64 = 0
            @MainActor
            func deliver(
                rawType: String,
                rawProps: [String: Any],
                translatedSessionID: String? = nil,
                translatedState: AgentState? = nil,
                conversationStarted: Bool = false
            ) async throws {
                seq += 1
                let frame = try IngressFrame(
                    pluginID: "opencode",
                    context: context030,
                    payload: JSONSerialization.data(withJSONObject: ["type": rawType, "properties": rawProps, "sourceSequence": seq])
                )
                _ = await PluginIngressPeer.$current.withValue(peer) { await ocCore.handleIngress(frame) }
                if let translatedSessionID, let translatedState {
                    let event = PluginEvent(
                        pluginID: "opencode",
                        sessionID: translatedSessionID,
                        state: translatedState,
                        tmuxPane: "%1",
                        projectPath: "/repo",
                        conversationStarted: conversationStarted,
                        sourceSequence: seq
                    )
                    _ = await coordinator.withCurrentPluginEvent(event, peer: peer) {
                        await coordinator.windowManager.applyState(
                            pluginID: "opencode",
                            sessionID: event.sessionID,
                            state: translatedState,
                            tmuxPane: "%1",
                            projectPath: "/repo"
                        )
                    }
                }
                _ = coordinator.windowManager.refreshAgentControlTargets()
            }

            // A -> B complete cleanly on 0.3.0.
            try await deliver(rawType: "ctrlx.lifecycle.started", rawProps: [:], translatedSessionID: "%1", translatedState: .idle, conversationStarted: true)
            try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_A"]])
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u0", "transcriptPath": "/tmp/a.jsonl", "text": "A"], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u0", "transcriptPath": "/tmp/a.jsonl", "text": "AnsA", "status": "succeeded"], translatedSessionID: "ses_A", translatedState: .doneWorking(summary: "AnsA"))
            try await deliver(rawType: "session.created", rawProps: ["info": ["id": "ses_B"]])
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_B", "nativeTurnID": "msg_u1", "transcriptPath": "/tmp/b.jsonl", "text": "B"], translatedSessionID: "ses_B", translatedState: .working, conversationStarted: true)
            try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_B", "nativeTurnID": "msg_u1", "transcriptPath": "/tmp/b.jsonl", "text": "AnsB", "status": "succeeded"], translatedSessionID: "ses_B", translatedState: .doneWorking(summary: "AnsB"))

            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: runtimeID, models: models, pluginID: "opencode", conversationID: "ses_B")

            if mode == "stay-on-B-control" {
                #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_B")
                let updated = try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_B"),
                    paneID: "%1",
                    requireActivePane: true
                )
                #expect(updated.selection == .init(model: "wanted", effort: nil))
                #expect(modelsSent.value == 1)
                #expect(confirmSent.value == 1)
                return
            }

            if mode.hasPrefix("connection-drop-") {
                // Transient socket failure drops ctrlx.workflow.submitted(A) (leaving a sequence gap),
                // then busy, idle, and ctrlx.workflow.completed arrive for A.
                seq += 1
                try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: false)
                try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "idle"]])
                try await deliver(rawType: "ctrlx.workflow.completed", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u2", "transcriptPath": "/tmp/a.jsonl", "text": "AnsA2", "status": "succeeded"], translatedSessionID: "ses_A", translatedState: .doneWorking(summary: "AnsA2"))
            } else {
                // SDK session.get returns empty data -> 0.3.0 skips ctrlx.workflow.submitted entirely
                // with NO sequence gap; only busy & idle arrive for A.
                try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "busy"]], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: false)
                try await deliver(rawType: "session.status", rawProps: ["sessionID": "ses_A", "status": ["type": "idle"]])
            }

            // Must revoke B target to .unknown (neither trust stale B nor blindly trust A).
            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .unknown)
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget == nil)
            let resolved = try await coordinator.resolveAgentControlIdentity(paneID: "%1", detected: .init(path: "/repo", pluginID: "opencode", processIDs: ["123"]))
            #expect(resolved.identityState == .unknown)

            if mode.hasSuffix("-models") {
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, expectedConversationID: "ses_B"),
                        paneID: "%1",
                        requireActivePane: true
                    )
                }
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: runtimeID, selection: .init(model: "wanted", effort: nil), expectedConversationID: "ses_B"),
                        paneID: "%1",
                        requireActivePane: true
                    )
                }
                #expect(modelsSent.value == 0)
                #expect(confirmSent.value == 0)
            } else {
                let staleTarget = AgentSessionControlTarget(workspacePane: workspace, pluginID: "opencode", runtimeID: runtimeID, conversationID: "ses_B")
                let feedback = try await coordinator.renameTerminalWindow("@1", name: "Next", expectedWorkspacePane: workspace, expectedAgentTarget: staleTarget)
                #expect(feedback?.outcome == .notSent)
                #expect(renameSent.value == 0)
            }

            // Subsequent valid ctrlx.workflow.submitted for A recovers A cleanly.
            try await deliver(rawType: "ctrlx.workflow.submitted", rawProps: ["sessionID": "ses_A", "nativeTurnID": "msg_u3", "transcriptPath": "/tmp/a.jsonl", "text": "Recovered"], translatedSessionID: "ses_A", translatedState: .working, conversationStarted: true)
            #expect(ocCore.nativeControlIdentity(paneID: "%1", processID: 123, runtimeID: runtimeID)?.state == .verified("ses_A"))
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget?.conversationID == "ses_A")
        }
    }
}
