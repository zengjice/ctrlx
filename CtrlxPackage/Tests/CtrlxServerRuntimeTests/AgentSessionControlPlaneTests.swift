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
@Suite("Agent Session Control Plane Acceptance (Phase 0, 1, 2)")
struct AgentSessionControlPlaneTests {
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
        paneState: PaneState
    ) async throws -> (AppCoordinator, PluginRegistry) {
        let settings = AppSettings()
        settings.tmuxPath = "/bin/sh"
        let coordinator = AppCoordinator(settings: settings)
        coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
        let registry = PluginRegistry()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await registry.enable(
            "codex",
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

    // MARK: - 1. Pre-turn-1 Codex target publishing & direct rename / working-state model switch

    @Test("Pre-turn-1 Codex publishes PaneState.agentControlTarget without rollout, clears on switching, and allows native rename & working model switch")
    func preTurn1CodexTargetAndNativeControls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-preturn1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bindingState = LockIsolated<CodexNativeChatBinding>(
            .init(
                runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
                conversationID: "thr-pre-1", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
            )
        )
        let renamedTitle = LockIsolated<String?>(nil)
        let switchedSelection = LockIsolated<AgentModelSelection?>(nil)
        let windowTitle = LockIsolated("dev")
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in bindingState.value }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in bindingState.value }
            $0[CodexNativeChatClient.self].rename = { _, _, convID, titleFile, _, beforeWrite in
                #expect(convID == "thr-pre-1")
                let title = try! String(contentsOf: titleFile, encoding: .utf8)
                try! await MainActor.run {
                    try beforeWrite { renamedTitle.setValue(title) }
                }
                return .applied(title)
            }
            $0[CodexNativeChatClient.self].readModels = { _, _, convID, _ in
                AgentNativeModelState(
                    models: models,
                    selection: switchedSelection.value ?? .init(model: "gpt-5.4", effort: "medium"),
                    conversationID: convID,
                    allowsSwitchWhileWorking: true
                )
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, convID, payloadFile, _, beforeWrite in
                #expect(convID == "thr-pre-1")
                struct Payload: Decodable { let model: String
                    let effort: String?
                }
                let payload = try! JSONDecoder().decode(Payload.self, from: Data(contentsOf: payloadFile))
                let next = AgentModelSelection(model: payload.model, effort: payload.effort)
                try! await MainActor.run {
                    try beforeWrite { switchedSelection.setValue(next) }
                }
                return .applied(next)
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                let out: String
                if executable == "/bin/ps" {
                    out = "100 1 zsh\n123 100 codex\n"
                } else if args.last?.contains("#{pane_pid}") == true {
                    out = "%1\(sep)100\(sep)/repo\n"
                } else if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Auth Plan")
                    out = ""
                } else if args.contains("list-panes") || args.contains("display-message") {
                    out = self.makeRow(windowName: windowTitle.value)
                } else {
                    out = ""
                }
                return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, _ in
                Issue.record("Native control path must not send terminal keystrokes")
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            // Note: claudeSessionID == nil (no rollout yet) AND state == .working!
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "runtime"),
                claudeSessionID: nil,
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            // Refresh detected sessions -> PaneState.agentControlTarget published, claudeSessionID stays nil.
            await coordinator.refreshAgentCommandIdentity()
            let publishedTarget = try #require(coordinator.windowManager.paneStates["%1"]?.agentControlTarget)
            #expect(publishedTarget.conversationID == "thr-pre-1")
            #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == nil)

            // Direct rename while working & without rollout -> succeeds natively (.applied).
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "Auth Plan", expectedWorkspacePane: workspace, expectedAgentTarget: publishedTarget)
            #expect(feedback?.outcome == .applied)
            #expect(renamedTitle.value == "Auth Plan")

            // Native model read & working-state switch succeed without rollout.
            let readSnap = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            #expect(readSnap.conversationID == "thr-pre-1")
            #expect(readSnap.controlTransport == .nativeControl)
            #expect(readSnap.allowsSwitchWhileWorking == true)
            #expect(readSnap.unavailableReason == nil)

            let writeSnap = try await coordinator.handleAgentModels(
                .init(
                    workspacePane: workspace,
                    runtimeID: "runtime",
                    selection: .init(model: "gpt-5.4", effort: "high"),
                    expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
                    expectedConversationID: "thr-pre-1"
                ),
                paneID: "%1"
            )
            #expect(writeSnap.selection == .init(model: "gpt-5.4", effort: "high"))
            #expect(switchedSelection.value == .init(model: "gpt-5.4", effort: "high"))

            // Switching state immediately clears PaneState.agentControlTarget.
            bindingState.setValue(.init(
                runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
                conversationID: nil, selectionState: .switching, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: fullCaps
            ))
            #expect(coordinator.windowManager.refreshAgentControlTargets() == true)
            #expect(coordinator.windowManager.paneStates["%1"]?.agentControlTarget == nil)
        }
    }

    // MARK: - 2. A -> B same-model delayed write rejection (Native & TUI) & missing expectedConversationID

    @Test("Delayed model write lacking expectedConversationID or targeting previous conversation A after switch to B is rejected with zero RPC/keys", arguments: [true, false])
    func rejectsMissingOrStaleConversationOnNativeAndTUI(nativeAvailable: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-stale-model-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeWrites = LockIsolated(0)
        let tuiWrites = LockIsolated(0)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-B", selectionState: .verified, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: fullCaps
        )
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in "thr-B" }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in "thr-B" }
            $0[CodexNativeChatClient.self].binding = { _, _ in nativeAvailable ? binding : nil }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in nativeAvailable ? binding : nil }
            $0[CodexNativeChatClient.self].readModels = { _, _, convID, _ in
                guard nativeAvailable else { return nil }
                return AgentNativeModelState(models: models, selection: .init(model: "gpt-5.4", effort: "medium"), conversationID: convID, allowsSwitchWhileWorking: true)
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
                if args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow().utf8), stderr: Data())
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
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-B",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            // 1) Old Viewer omitting expectedConversationID -> rejected on BOTH Native and TUI.
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(
                        workspacePane: workspace,
                        runtimeID: "runtime",
                        selection: .init(model: "gpt-5.4", effort: "high"),
                        expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
                        expectedConversationID: nil
                    ),
                    paneID: "%1"
                )
            }

            // 2) Delayed request for conversation A after switching to B (same model & effort) -> rejected.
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

            #expect(nativeWrites.value == 0)
            #expect(tuiWrites.value == 0)
        }
    }

    // MARK: - 3. Pure shell open -> Agent starts -> Save (nil target) & SyncAgentSessionTitle stale guards

    @Test("Pure shell rename (nil expectedAgentTarget) renames Tab only; stale SyncAgentSessionTitle never renames tmux window or wrong conversation")
    func shellRenameAndManualSyncGuards() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-rename-guards-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tmuxRenames = LockIsolated(0)
        let nativeRenames = LockIsolated(0)
        let tuiWrites = LockIsolated(0)
        let windowTitle = LockIsolated("shell")
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-B", selectionState: .verified, hasHadConversation: true, selectionEpoch: 2, controlCapabilities: fullCaps
        )

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = { _, _, _, _, _, _ in
                nativeRenames.withValue { $0 += 1 }
                return .applied("nope")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    tmuxRenames.withValue { $0 += 1 }
                    windowTitle.setValue("Tab X")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value).utf8), stderr: Data())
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
                isActive: true, windowName: "shell",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-B",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            // 1) Editor opened on pure shell (expectedAgentTarget == nil), then Agent started before save -> Tab-only!
            let shellFeedback = try await coordinator.renameTerminalWindow("@1", name: "Tab X", expectedWorkspacePane: workspace, expectedAgentTarget: nil)
            #expect(shellFeedback == nil)
            #expect(tmuxRenames.value == 1)
            #expect(nativeRenames.value == 0)
            #expect(tuiWrites.value == 0)

            // 2) Manual retry targeting old conversation A after switching to B -> zero tmux rename, zero native/TUI writes!
            let staleConvSync = await coordinator.syncAgentSessionTitle(
                .init(
                    windowId: "@1",
                    expectedTitle: "Tab X",
                    target: .init(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
                ),
                expectedWorkspacePane: workspace
            )
            #expect(staleConvSync.outcome == .notSent)
            #expect(!staleConvSync.canRetry)
            #expect(tmuxRenames.value == 1)
            #expect(nativeRenames.value == 0)
            #expect(tuiWrites.value == 0)

            // 3) Manual retry with stale title after another rename -> rejected without touching tmux or Agent!
            let staleTitleSync = await coordinator.syncAgentSessionTitle(
                .init(
                    windowId: "@1",
                    expectedTitle: "Old Title",
                    target: .init(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-B")
                ),
                expectedWorkspacePane: workspace
            )
            #expect(staleTitleSync.outcome == .notSent)
            #expect(!staleTitleSync.canRetry)
            #expect(tmuxRenames.value == 1)
            #expect(nativeRenames.value == 0)
            #expect(tuiWrites.value == 0)
        }
    }

    // MARK: - 4. Concurrent Mac X / iOS Y rename freshness guard

    @Test("Concurrent tab rename X delayed behind newer rename Y never overwrites session title Y with stale X")
    func concurrentRenameFreshnessGuard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-freshness-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let windowTitle = LockIsolated("init")
        let appliedTitles = LockIsolated<[String]>([])
        let (xGate, releaseX) = AsyncStream<Void>.makeStream()
        let xPaused = LockIsolated(false)
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")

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
                        try beforeWrite { appliedTitles.withValue { $0.append(title) } }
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
                let joined = args.joined(separator: " ")
                if joined.contains("rename-window") {
                    if joined.contains("Title X") {
                        windowTitle.setValue("Title X")
                    } else if joined.contains("Title Y") {
                        windowTitle.setValue("Title Y")
                    }
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") {
                    if windowTitle.value == "Title X", !xPaused.value {
                        xPaused.setValue(true)
                        for await _ in xGate {
                            break
                        }
                    }
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value).utf8), stderr: Data())
                }
                if args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "init",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            let taskX = Task {
                try await coordinator.renameTerminalWindow("@1", name: "Title X", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            }
            while !xPaused.value {
                try await Task.sleep(for: .milliseconds(10))
            }

            // Now iOS submits newer rename Y and finishes Stage A + Stage B.
            let feedbackY = try await coordinator.renameTerminalWindow("@1", name: "Title Y", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(feedbackY?.outcome == .applied)

            // Resume delayed Mac rename X -> must skip stale write!
            releaseX.yield()
            releaseX.finish()
            let feedbackX = try await taskX.value
            #expect(feedbackX?.outcome == .notSent)
            #expect(appliedTitles.value == ["Title Y"])
        }
    }

    // MARK: - 5. needsHumanResponse blocking (openForm == nil + working pendingQuestionIDs)

    @Test("needsHumanResponse blocks working-state native model switches when pendingQuestionIDs is non-empty even if openForm is nil")
    func needsHumanResponseBlockingAcrossAllFourStates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-needs-human-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeWrites = LockIsolated(0)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]
        let injectLateQuestion = LockIsolated(false)
        let paneRef = LockIsolated<AppCoordinator?>(nil)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].readModels = { _, _, convID, _ in
                AgentNativeModelState(models: models, selection: .init(model: "gpt-5.4", effort: "medium"), conversationID: convID, allowsSwitchWhileWorking: true)
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, beforeWrite in
                if injectLateQuestion.value {
                    await MainActor.run {
                        if var updated = paneRef.value?.windowManager.paneStates["%1"] {
                            updated.agentSession?.recordQuestion("q-late")
                            paneRef.value?.windowManager.setPaneStatesForPreview([updated])
                        }
                    }
                }
                do {
                    try await MainActor.run {
                        try beforeWrite { nativeWrites.withValue { $0 += 1 } }
                    }
                    return .applied(.init(model: "gpt-5.4", effort: "high"))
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
                if args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow().utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            var session = AgentSession(paneId: "%1", pluginID: "codex", state: .working, processRuntimeID: "runtime")
            let pane = PaneState(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo", agentSession: session, claudeSessionID: "thr-A", workspaceIdentity: workspace)
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }
            paneRef.setValue(coordinator)
            await coordinator.refreshAgentCommandIdentity()

            // State 1: Ordinary working -> allowed
            let s1 = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            #expect(s1.unavailableReason == nil && s1.allowsSwitchWhileWorking == true)
            #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == true)

            // State 2: Working + pendingQuestionIDs (openForm == nil) -> blocked
            session.recordQuestion("q-1")
            #expect(session.state.openForm == nil && session.needsHumanResponse == true)
            if var updated = coordinator.windowManager.paneStates["%1"] {
                updated.agentSession = session
                coordinator.windowManager.setPaneStatesForPreview([updated])
            }
            #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == false)
            let s2 = try await coordinator.handleAgentModels(.init(workspacePane: workspace, refresh: true), paneID: "%1")
            #expect(s2.unavailableReason != nil)
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "gpt-5.4", effort: "high"), expectedConversationID: "thr-A"),
                    paneID: "%1"
                )
            }
            #expect(nativeWrites.value == 0)

            // State 3: Question resolved -> allowed again
            session.resolveQuestion("q-1")
            if var updated = coordinator.windowManager.paneStates["%1"] {
                updated.agentSession = session
                coordinator.windowManager.setPaneStatesForPreview([updated])
            }
            #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == true)
            let s3 = try await coordinator.handleAgentModels(
                .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "gpt-5.4", effort: "high"), expectedConversationID: "thr-A"),
                paneID: "%1"
            )
            #expect(s3.selection == .init(model: "gpt-5.4", effort: "high"))
            #expect(nativeWrites.value == 1)

            // State 4: Late question arrives after picker opened -> blocked inside beforeWrite (zero extra writes)
            injectLateQuestion.setValue(true)
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "gpt-5.4", effort: "medium"), expectedConversationID: "thr-A"),
                    paneID: "%1"
                )
            }
            #expect(nativeWrites.value == 1)
        }
    }

    // MARK: - 6. Native .uncertain NEVER downgrades to TUI

    @Test("Native .uncertain outcome on rename or model switch NEVER downgrades to TUI keystrokes")
    func uncertainNeverDowngradesToTUI() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-uncertain-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tuiWrites = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = { _, _, _, _, _, _ in
                .uncertain(reason: "RPC timed out after send")
            }
            $0[CodexNativeChatClient.self].readModels = { _, _, convID, _ in
                AgentNativeModelState(models: models, selection: .init(model: "gpt-5.4", effort: "medium"), conversationID: convID, allowsSwitchWhileWorking: true)
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, _ in
                .uncertain(reason: "RPC timed out after send")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Uncertain Tab")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value).utf8), stderr: Data())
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
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
            let renameFeedback = try await coordinator.renameTerminalWindow("@1", name: "Uncertain Tab", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(renameFeedback?.outcome == .uncertain)
            #expect(renameFeedback?.canRetry == false)

            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "gpt-5.4", effort: "high"), expectedConversationID: "thr-A"),
                    paneID: "%1"
                )
            }
            #expect(tuiWrites.value == 0)
        }
    }

    // MARK: - 7. Workflow self-fallback (.unsupported & .notSent(fallbackEligible: true)) without self-deadlock

    @Test("Workflow configureModel falling back from Native to TUI reuses outer gate.workflow without deadlocking", arguments: ["unsupported", "notSentFallback", "revoked"])
    func workflowNativeToTUISelfFallback(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-wf-fallback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let tuiWrites = LockIsolated(0)
        let effort = LockIsolated("medium")
        let sep = String(PaneInfo.fieldSeparator)
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1, controlCapabilities: fullCaps
        )
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium")]
        let gate = AgentWorkflowInputGate()
        let claim = gate.claim(paneID: "%1")
        let authorization = AgentWorkflowWriteAuthorization(expiresAt: .distantFuture)
        try authorization.beginConfiguration()
        defer { authorization.endConfiguration() }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].readModels = { _, _, convID, _ in
                AgentNativeModelState(models: models, selection: .init(model: "gpt-5.4", effort: effort.value), conversationID: convID, allowsSwitchWhileWorking: true)
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, _ in
                if mode == "revoked" {
                    authorization.revoke()
                    return .unsupported(reason: "fallback")
                }
                if mode == "unsupported" {
                    return .unsupported(reason: "fallback")
                }
                return .notSent(reason: "no socket", fallbackEligible: true)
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
            $0[ProcessRunner.self].runWithLaunch = { _, args, _, _, launch in
                // Workflow is fixed-pane addressed -> must NOT require `#{pane_active}`!
                #expect(!args.joined(separator: " ").contains("#{pane_active}"))
                try await launch { tuiWrites.withValue { $0 += 1 } }
                effort.setValue("high")
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: false, // Non-active split pane: Workflow still succeeds!
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A",
                workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }
            coordinator.tmuxService.workflowInputGate = gate
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "codex", conversationID: "thr-A")

            let request = AgentModelControls(
                workspacePane: workspace,
                runtimeID: "runtime",
                selection: .init(model: "gpt-5.4", effort: "high"),
                expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
                expectedConversationID: "thr-A"
            )
            let workflowInput = AgentWorkflowModelInput(
                claim: claim,
                authorization: authorization,
                target: .init(runtimeID: "runtime", conversationID: "thr-A", expectedSelection: .init(model: "gpt-5.4", effort: "medium"))
            )
            if mode == "revoked" {
                await #expect(throws: (any Error).self) {
                    try await gate.workflow(claim) { @MainActor in
                        try await coordinator.handleAgentModels(request, paneID: "%1", workflowInput: workflowInput)
                    }
                }
                #expect(tuiWrites.value == 0)
            } else {
                let result = try await gate.workflow(claim) { @MainActor in
                    try await coordinator.handleAgentModels(request, paneID: "%1", workflowInput: workflowInput)
                }
                #expect(result.selection == .init(model: "gpt-5.4", effort: "high"))
                #expect(tuiWrites.value == 1)
                try gate.validate(claim)
            }
            // Subsequent human input completes normally without wedging the gate.
            let humanDone = LockIsolated(false)
            try await gate.human(paneID: "%1") { @MainActor in
                humanDone.setValue(true)
            }
            #expect(humanDone.value == true)
        }
    }

    // MARK: - 8. Cross-request AB-BA anti-deadlock & editsInput: false preserving Workflow claim

    @Test("Lock hierarchy prevents AB-BA deadlock between Workflow and rename fallback, and editsInput: false zero-write skip preserves Workflow claim")
    func antiDeadlockAndEditsInputFalsePreservesClaim() async throws {
        let gate = AgentWorkflowInputGate()
        let configLock = AgentPaneConfigWriteLock()
        let claim = gate.claim(paneID: "%1")
        let (wfEntered, signalWFEntered) = AsyncStream<Void>.makeStream()
        let (wfRelease, signalWFRelease) = AsyncStream<Void>.makeStream()
        let order = LockIsolated<[String]>([])

        // Workflow acquires outer gate.workflow first, pauses before inner configLock.
        let wfTask = Task {
            try await gate.workflow(claim) {
                signalWFEntered.yield()
                for await _ in wfRelease {
                    break
                }
                try await configLock.withLock(paneID: "%1") {
                    order.withValue { $0.append("workflow") }
                }
            }
        }
        for await _ in wfEntered {
            break
        }

        // Concurrent rename runs native check under configLock -> RELEASES configLock -> queues on gate.human(editsInput: false).
        let renameTask = Task {
            try await configLock.withLock(paneID: "%1") {
                order.withValue { $0.append("rename-native-check") }
            }
            try await gate.human(paneID: "%1", editsInput: false) {
                try await configLock.withLock(paneID: "%1") {
                    // Simulated stale-title zero-write skip: returns without touching PTY.
                    order.withValue { $0.append("rename-tui-skip") }
                }
            }
        }

        while !order.value.contains("rename-native-check") {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Release workflow -> must acquire inner configLock without AB-BA deadlock!
        signalWFRelease.yield()
        signalWFRelease.finish()
        try await wfTask.value
        try await renameTask.value

        #expect(order.value == ["rename-native-check", "workflow", "rename-tui-skip"])
        // Because rename fallback passed `editsInput: false`, the prepared Workflow claim is still valid!
        try gate.validate(claim)

        // Contrast: a real human edit (`editsInput: true`) DOES invalidate the claim.
        try await gate.human(paneID: "%1") { }
        #expect(throws: AgentWorkflowError.self) {
            try gate.validate(claim)
        }
    }

    // MARK: - 9. Phase 1: TUI #{pane_active} split guard & first-step-only zero-write retry & multi-step no-replay

    @Test("TUI model submission includes #{window_id} + #{pane_active} for window-active callers and omits for fixed-pane callers")
    func tuiActivePaneGuardAndFirstStepRetry() throws {
        let capture = AgentWorkflowTerminalCapture(
            ansi: "\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n",
            width: 80, height: 5, cursorX: 2, cursorY: 1, cursorVisible: true,
            bracketedPaste: true, inCopyMode: false, foregroundCommand: "codex"
        )
        let windowGuarded = try AgentModelTmuxSubmission.commands("/model gpt-5.4 --reasoning=high", paneID: "%1", capture: capture, activeWindow: "@1")
        let windowCmd = windowGuarded.flatMap { $0 }.joined(separator: " ")
        #expect(windowCmd.contains("#{==:#{window_id},@1}"))
        #expect(windowCmd.contains("#{pane_active}"))

        let fixedPane = try AgentModelTmuxSubmission.commands("/model gpt-5.4 --reasoning=high", paneID: "%1", capture: capture, activeWindow: nil)
        let fixedCmd = fixedPane.flatMap { $0 }.joined(separator: " ")
        #expect(!fixedCmd.contains("#{pane_active}"))

        let menuKeyGuarded = try AgentModelTmuxSubmission.activePaneGuardedCommands([["send-keys", "-t", "%1", "s"]], paneID: "%1", activeWindow: "@1", requireActivePane: true)
        let menuCmd = menuKeyGuarded.flatMap { $0 }.joined(separator: " ")
        #expect(menuCmd.contains("#{==:#{window_id},@1}"))
        #expect(menuCmd.contains("#{pane_active}"))
    }

    @Test("TUI first-step zero-write rejection retries up to 2 times and succeeds when screen settles")
    func firstStepZeroWriteRetrySucceeds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-retry-step1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let attempts = LockIsolated(0)
        let windowTitle = LockIsolated("dev")
        let sep = String(PaneInfo.fieldSeparator)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in "thr-A" }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in "thr-A" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/codex", arguments: [], version: "codex-cli 0.175.0") }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("Settled")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") {
                    let out = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\n\nTest Model · /repo\n"
                    return .init(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("list-panes") || args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow(windowName: windowTitle.value).utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[ProcessRunner.self].runWithLaunch = { _, _, _, _, launch in
                try await launch { }
                let count = attempts.withValue { v -> Int in v += 1
                    return v
                }
                // Reject first attempt with zero bytes sent; succeed on attempt 2.
                if count == 1 {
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

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "Settled", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(feedback?.outcome == .sent)
            #expect(attempts.value == 2)
        }
    }

    // MARK: - 10. Phase 2: OpenCode & Antigravity native rename contract & credential stripping

    @Test("OpenCode native rename validates ses_ prefix and Antigravity strips loopback LS credentials before sidecar forwarding")
    func phase2OpenCodeAndAntigravityNativeControl() async throws {
        // OpenCode rejects synthetic pane IDs like "%1" and invokes control client for real "ses_..." IDs.
        let openCodeCore = OpenCodePluginCore(sidecar: EchoPluginCore())
        let syntheticContext = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "opencode",
            processID: "123", runtimeID: "r1", identityState: .verified("%1"), workingDirectory: "/repo"
        )
        let syntheticOutcome = await openCodeCore.renameSessionNative("Title", context: syntheticContext) { try $0() }
        if case let .notSent(_, fallbackEligible) = syntheticOutcome {
            #expect(!fallbackEligible)
        } else {
            Issue.record("Expected synthetic %paneID to be rejected, got \(syntheticOutcome)")
        }

        let realContext = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "opencode",
            processID: "123", runtimeID: "r1", identityState: .verified("ses_abc123"), workingDirectory: "/repo"
        )
        await withDependencies {
            $0[OpenCodeNativeControlClient.self].rename = { pid, _, sid, title, _, beforeWrite in
                #expect(pid == 123 && sid == "ses_abc123")
                try! await MainActor.run { try beforeWrite { } }
                return .applied(title)
            }
        } operation: {
            let applied = await openCodeCore.renameSessionNative("OC Title", context: realContext) { try $0() }
            #expect(applied == .applied("OC Title"))
        }

        // Antigravity: verify loopback validation, memory-only storage, credential stripping before sidecar, and shutdown clearing.
        #expect(AntigravityLSEndpoint(address: "127.0.0.1:5387", csrfToken: "secret") != nil)
        #expect(AntigravityLSEndpoint(address: "localhost:5387", csrfToken: "secret") != nil)
        #expect(AntigravityLSEndpoint(address: "192.168.1.10:5387", csrfToken: "secret") == nil)
        #expect(AntigravityLSEndpoint(address: "evil.example:5387", csrfToken: "secret") == nil)

        actor RecordingSidecar: PluginCore {
            static let pluginID = "antigravity"
            var seenFrames: [IngressFrame] = []
            func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
            func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
                seenFrames.append(frame)
                return nil
            }

            func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
            func refreshProjects() async { }
            func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
                nil
            }

            func install(configRoot _: String?) async throws -> InstallResult {
                .alreadyInstalled
            }

            func uninstall(configRoot _: String?) async throws { }
            func installStatus(configRoot _: String?) async -> PluginInstallStatus {
                .installed(version: "1.0.0")
            }

            func shutdown() async { }
            func applySettings(_: Data) async -> SettingsResult {
                .applied
            }
        }
        let sidecar = RecordingSidecar()
        let agyCore = AntigravityPluginCore(sidecar: sidecar)
        let convID = UUID().uuidString
        let payload = try JSONSerialization.data(withJSONObject: [
            "hookEventName": "SessionStart",
            "conversationId": convID,
            "sourceSequence": 1,
        ])
        let frame = IngressFrame(
            pluginID: "antigravity",
            context: [
                "TMUX_PANE": "%1",
                "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:5387",
                "CTRLX_AGY_CSRF_TOKEN": "top-secret-token",
            ],
            payload: payload
        )
        let agyPeer = try #require(PluginIngressPeer.capture(peerPID: 124, userID: 501) { pid in
            if pid == 124 {
                return .init(processID: 124, parentProcessID: 123, userID: 501, startSeconds: 1_000, startMicroseconds: 2)
            }
            if pid == 123 {
                return .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 1_000, startMicroseconds: 1)
            }
            return nil
        })
        _ = await PluginIngressPeer.$current.withValue(agyPeer) {
            await agyCore.handleIngress(frame)
        }
        let forwarded = await sidecar.seenFrames.first
        #expect(forwarded?.context["CTRLX_AGY_LS_ADDRESS"] == nil)
        #expect(forwarded?.context["CTRLX_AGY_CSRF_TOKEN"] == nil)

        let agyContext = AgentSessionControlContext(
            paneID: "%1", workspacePane: workspace, pluginID: "antigravity",
            processID: "123", runtimeID: "501:123:1000:1", identityState: .verified(convID), workingDirectory: "/repo"
        )
        await withDependencies {
            $0[AntigravityConversationClient.self].rename = { endpoint, id, title, _, beforeWrite in
                #expect(endpoint.address == "127.0.0.1:5387" && endpoint.csrfToken == "top-secret-token" && id == convID)
                try! await MainActor.run { try beforeWrite { } }
                return .applied(title)
            }
        } operation: {
            let outcome = await agyCore.renameSessionNative("Agy Title", context: agyContext) { try $0() }
            #expect(outcome == .applied("Agy Title"))
        }

        // Shutdown clears memory-only credentials -> subsequent rename falls back to TUI.
        await agyCore.shutdown()
        let afterShutdown = await agyCore.renameSessionNative("Agy Title 2", context: agyContext) { try $0() }
        if case let .notSent(_, fallbackEligible) = afterShutdown {
            #expect(fallbackEligible)
        } else {
            Issue.record("Expected .notSent(fallbackEligible: true) after shutdown cleared endpoint, got \(afterShutdown)")
        }
    }

    // MARK: - 11. Phase 1: Multi-step OpenCode dialog partial failure cleans up without full replay

    @Test("Multi-step TUI dialog failure after step 1 performs cleanup only and never replays step 1")
    func multiStepDialogPartialFailureCleansUpWithoutReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-multistep-noreplay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let windowTitle = LockIsolated("dev")
        let step1Sends = LockIsolated(0)
        let cleanupSends = LockIsolated(0)
        let dialogShown = LockIsolated(false)
        let sep = String(PaneInfo.fieldSeparator)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/opencode", arguments: [], version: "opencode 1.18.21") }
            $0[OpenCodeNativeControlClient.self].rename = { _, _, _, _, _, _ in
                .unsupported(reason: "force TUI dialog fallback")
            }
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return .init(exitCode: 0, stdout: Data("100 1 zsh\n123 100 opencode\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return .init(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.joined(separator: " ").contains("rename-window") {
                    windowTitle.setValue("New OC")
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if args.joined(separator: " ").contains("capture-pane") {
                    let lines: [String]
                    let cursorX: Int
                    let cursorY: Int
                    if !dialogShown.value {
                        // Ready OpenCode composer matching OpenCodePluginCore.workflowComposer
                        lines = [
                            "Previous answer",
                            "┃  ",
                            "┃  \u{1b}[38;5;8mAsk anything...\u{1b}[39m",
                            "┃  ",
                            "┃  Build · Model",
                            "╹" + String(repeating: "▀", count: 79),
                            "",
                        ]
                        cursorX = 3
                        cursorY = 2
                    } else {
                        // Slash menu appears after step 1 matching AgentTabRenameInput.isFirstSlashOption
                        lines = [
                            "Previous answer",
                            "┃ /rename       Rename Session                 ┃",
                            "┃",
                            "┃  /rename",
                            "┃  Build · Model",
                            "╹" + String(repeating: "▀", count: 79),
                            "",
                        ]
                        cursorX = 10
                        cursorY = 3
                    }
                    let out = ["80", "\(lines.count)", "\(cursorX)", "\(cursorY)", "1", "1", "0", "opencode"].joined(separator: "\u{1f}") + "\n" + lines.joined(separator: "\n") + "\n"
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
                    return .init(exitCode: 0, stdout: Data(), stderr: Data())
                }
                if joined.contains("Enter") {
                    // Fail step 2 (Enter on slash menu) with rejection -> must NOT replay step 1!
                    return .init(exitCode: 0, stdout: Data(AgentModelTmuxSubmission.rejection.utf8), stderr: Data())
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
            let ocCore = OpenCodePluginCore(sidecar: EchoPluginCore())
            registry.installCoreForTesting("opencode", core: ocCore)
            coordinator.pluginRegistry = registry
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                isActive: true, windowName: "dev",
                agentSession: .init(paneId: "%1", pluginID: "opencode", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "ses_12345",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([pane])

            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "opencode", runtimeID: "runtime", conversationID: "ses_12345")
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "New OC", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            #expect(feedback?.outcome == .uncertain)
            #expect(step1Sends.value == 1)
            #expect(cleanupSends.value == 1)
        }
    }

    // MARK: - 12. Workflow PreparedModelTarget preserves original conversation & rejects nil conversationID

    @Test("Workflow prepare rejects nil conversationID snapshot and preserves original PreparedModelTarget into configureModel")
    func workflowPreparedModelTargetPreservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-wf-prepared-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let instances = try await store.reconcile([.init(
            pluginID: "codex", processID: 42, processRuntimeID: "runtime",
            workspacePane: workspace,
            paneID: "%1", conversationID: "thr-A", displayName: "Codex", workingDirectory: "/repo",
            capabilities: .init(maximumInputBytes: 32_000), readiness: .ready
        )])
        let instance = try #require(instances.first)
        let stepModel = AgentModelSelection(model: "gpt-5.4", effort: "high")
        let node = AgentWorkflowNode(name: "Developer", agentInstanceID: instance.id, modelSelection: stepModel)
        let definition = try await store.saveDefinition(
            .init(name: "WF", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "hi")),
            expectedRevision: nil
        )
        let run = try await store.start(definitionID: definition.id, expectedRevision: 1, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let updated = try await store.update(runID: run.id) { _ = try $0.prepareInvocation(nodeID: node.id, now: Date()) }
        let invocation = try #require(updated.invocations.first)

        // 1) Snapshot with nil conversationID is rejected during prepare.
        let nilConvTransport = AgentWorkflowTerminalTransport(
            store: store,
            gate: .init(),
            temporaryDirectory: root.appendingPathComponent("input-nil"),
            inspect: { $0 },
            loadModels: { _ in
                AgentModelSnapshot(runtimeID: "runtime", models: [], selection: nil, unavailableReason: nil, conversationID: nil)
            },
            submit: { _, _, _, _, _ in },
            onFailure: { Issue.record("\($0)") }
        )
        await #expect(throws: AgentWorkflowError.self) {
            try await nilConvTransport.transport.prepare(invocation, instance)
        }

        // 2) Valid snapshot persists PreparedModelTarget(runtimeID, conversationID, expectedSelection) into configureModel.
        let capturedTarget = LockIsolated<PreparedModelTarget?>(nil)
        let validTransport = AgentWorkflowTerminalTransport(
            store: store,
            gate: .init(),
            temporaryDirectory: root.appendingPathComponent("input-valid"),
            inspect: { $0 },
            loadModels: { _ in
                AgentModelSnapshot(
                    runtimeID: "runtime",
                    models: [],
                    selection: .init(model: "gpt-5.4", effort: "medium"),
                    unavailableReason: nil,
                    conversationID: "thr-A"
                )
            },
            configureModel: { _, selection, input in
                #expect(selection == stepModel)
                capturedTarget.setValue(input.target)
                try input.authorization.performConfiguration { }
            },
            submit: { _, _, _, validate, _ in
                try validate { }
            },
            onFailure: { Issue.record("\($0)") }
        )
        try await validTransport.transport.prepare(invocation, instance)
        try await store.update(runID: run.id) {
            try $0.beginWriting(invocationID: invocation.id, instance: instance, now: Date())
        }
        try await validTransport.transport.write(invocation, instance)
        await validTransport.transport.discard(invocation.id)
        #expect(capturedTarget.value == PreparedModelTarget(
            runtimeID: "runtime",
            conversationID: "thr-A",
            expectedSelection: .init(model: "gpt-5.4", effort: "medium")
        ))
    }

    // MARK: - 13. Model switches are allowed while a Workflow reserves the Agent

    @Test("Users can switch models on a Workflow-reserved Agent while preserving busy-TUI, question, and tab-rename guards", arguments: ["native", "tui"], [false, true])
    func userModelSwitchAllowedWhileWorkflowReservesAgent(transport: String, busy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-workflow-model-allow-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let models = [AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium", screenNames: ["GPT-5.4"])]
        let nativeWrites = LockIsolated(0)
        let tuiWrites = LockIsolated(0)
        let renameWrites = LockIsolated(0)
        let effort = LockIsolated("medium")
        let isNative = transport == "native"
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
            controlCapabilities: isNative ? fullCaps : nil
        )
        let hostID = UUID()
        let reservedAgentID = AgentID(hostID: hostID, paneID: workspace.paneID)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in "thr-A" }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in "thr-A" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].rename = { _, _, _, _, _, beforeWrite in
                do {
                    try await MainActor.run {
                        try beforeWrite { renameWrites.withValue { $0 += 1 } }
                    }
                    return .applied("dev")
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
            $0[CodexNativeChatClient.self].readModels = { _, _, _, _ in
                guard isNative else { return nil }
                return .init(models: models, selection: .init(model: "gpt-5.4", effort: effort.value), conversationID: "thr-A", allowsSwitchWhileWorking: true)
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, _, _, beforeWrite in
                do {
                    try await MainActor.run {
                        try beforeWrite { nativeWrites.withValue { $0 += 1 } }
                    }
                    effort.setValue("high")
                    return .applied(.init(model: "gpt-5.4", effort: "high"))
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
                if args.contains("display-message") {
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
            var session = AgentSession(paneId: "%1", pluginID: "codex", state: busy ? .working : .idle, processRuntimeID: "runtime")
            let pane = PaneState(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo", isActive: true, windowName: "dev", agentSession: session, claudeSessionID: "thr-A", workspaceIdentity: workspace)
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }
            let recovery = WorkspaceRecoveryController(
                store: .inMemory(),
                tmux: WorkspaceTmuxClient(
                    capture: { .init(serverID: "1:1", sessions: []) },
                    restore: { _ in .init(state: .init(serverID: "1:1", sessions: []), failures: [], createdPaneIDs: []) }
                ),
                system: .init(bootID: { "test-boot" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                mode: { .layoutAndAgents },
                captureExtras: { $0 },
                present: { _, _ in },
                resumeAgents: { source, _, _, _ in (source, []) },
                resolveHostID: { _ in hostID }
            )
            await recovery.start(periodic: false)
            coordinator.workspaceRecovery = recovery

            let gate = try #require(coordinator.tmuxService.workflowInputGate)
            gate.reserveWorkflowAgents([reservedAgentID])
            coordinator.agentWorkflowStore = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
            coordinator.agentModelCatalogs["%1"] = .init(runtimeID: "runtime", models: models, pluginID: "codex", conversationID: "thr-A")
            await coordinator.refreshAgentCommandIdentity()

            // Verify the coordinator resolves this exact pane to the reserved AgentID.
            #expect(coordinator.agentID(forPane: "%1") == reservedAgentID)
            #expect(gate.isWorkflowReserved(coordinator.agentID(forPane: "%1")))
            #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == isNative)

            // Tab rename sync on the exact same Workflow-reserved pane must remain blocked (zero writes).
            let target = AgentSessionControlTarget(workspacePane: workspace, pluginID: "codex", runtimeID: "runtime", conversationID: "thr-A")
            let renameFeedback = await coordinator.syncAgentSessionTitle(
                .init(windowId: "@1", expectedTitle: "dev", target: target),
                expectedWorkspacePane: workspace
            )
            #expect(renameFeedback.outcome == (isNative ? .notSent : .deferred))
            #expect(renameFeedback.message?.contains("A Workflow is using this Agent") == true)
            #expect(renameWrites.value == 0 && tuiWrites.value == 0)

            let readSnapshot = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            let switchRequest = AgentModelControls(
                workspacePane: workspace,
                runtimeID: "runtime",
                selection: .init(model: "gpt-5.4", effort: "high"),
                expectedSelection: .init(model: "gpt-5.4", effort: "medium"),
                expectedConversationID: "thr-A"
            )
            if isNative || !busy {
                #expect(readSnapshot.unavailableReason == nil)
                let switched = try await coordinator.handleAgentModels(switchRequest, paneID: "%1")
                #expect(switched.selection == .init(model: "gpt-5.4", effort: "high"))
                #expect((isNative ? nativeWrites.value : tuiWrites.value) == 1)
            } else {
                #expect(readSnapshot.unavailableReason == "Wait for the Agent to finish before switching models.")
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(switchRequest, paneID: "%1")
                }
                #expect(tuiWrites.value == 0)
            }

            // Pending human questions still block model switches even on Workflow-reserved native agents.
            if isNative {
                session.recordQuestion("q-workflow")
                if var updated = coordinator.windowManager.paneStates["%1"] {
                    updated.agentSession = session
                    coordinator.windowManager.setPaneStatesForPreview([updated])
                }
                #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == false)
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.handleAgentModels(
                        .init(workspacePane: workspace, runtimeID: "runtime", selection: .init(model: "gpt-5.4", effort: "medium"), expectedConversationID: "thr-A"),
                        paneID: "%1"
                    )
                }
                #expect(nativeWrites.value == 1)
            }
        }
    }

    @Test("External native model switch cannot overwrite an explicit Workflow step model between configure and task submit")
    func externalNativeModelSwitchCannotOverwriteStepModelBetweenConfigureAndSubmit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-step-model-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sep = String(PaneInfo.fieldSeparator)
        let models = [
            AgentModelOption(id: "gpt-5.4", name: "GPT-5.4", efforts: ["medium", "high"], defaultEffort: "medium"),
            AgentModelOption(id: "gpt-5.4-mini", name: "GPT-5.4 Mini", efforts: ["medium"], defaultEffort: "medium"),
        ]
        let binding = CodexNativeChatBinding(
            runtimeID: "runtime", serverPID: 200, serverRuntimeID: "sr", socketPath: "/tmp/s",
            conversationID: "thr-A", selectionState: .verified, hasHadConversation: true, selectionEpoch: 1,
            controlCapabilities: fullCaps
        )
        let hostID = UUID()
        let liveSelection = LockIsolated(AgentModelSelection(model: "gpt-5.4", effort: "medium"))
        let nativeWrites = LockIsolated(0)
        let submittedSelection = LockIsolated<AgentModelSelection?>(nil)
        let (recheckEntered, signalRecheckEntered) = AsyncStream<Void>.makeStream()
        let (releaseRecheck, signalReleaseRecheck) = AsyncStream<Void>.makeStream()
        defer { signalReleaseRecheck.finish() }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in "runtime" }
            $0[CodexNativeChatClient.self].binding = { _, _ in binding }
            $0[CodexNativeChatClient.self].bindingAtLaunch = { _, _ in binding }
            $0[CodexNativeChatClient.self].readModels = { _, _, _, _ in
                .init(models: models, selection: liveSelection.value, conversationID: "thr-A", allowsSwitchWhileWorking: true)
            }
            $0[CodexNativeChatClient.self].setModel = { _, _, _, payloadFile, _, beforeWrite in
                let raw = (try? Data(contentsOf: payloadFile)) ?? Data()
                let decoded = (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
                let target = AgentModelSelection(
                    model: decoded["model"] as? String ?? "gpt-5.4",
                    effort: decoded["effort"] as? String
                )
                do {
                    try await MainActor.run {
                        try beforeWrite { nativeWrites.withValue { $0 += 1 } }
                    }
                    liveSelection.setValue(target)
                    return .applied(target)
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
                if args.contains("display-message") {
                    return .init(exitCode: 0, stdout: Data(self.makeRow().utf8), stderr: Data())
                }
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let pane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "codex", state: .idle, processRuntimeID: "runtime"),
                claudeSessionID: "thr-A", workspaceIdentity: workspace
            )
            let (coordinator, registry) = try await makeCodexCoordinator(root: root, paneState: pane)
            defer { Task { await registry.disable("codex") } }
            let recovery = WorkspaceRecoveryController(
                store: .inMemory(),
                tmux: WorkspaceTmuxClient(
                    capture: { .init(serverID: "1:1", sessions: []) },
                    restore: { _ in .init(state: .init(serverID: "1:1", sessions: []), failures: [], createdPaneIDs: []) }
                ),
                system: .init(bootID: { "test-boot" }, directoryExists: { _ in true }, pathExists: { _ in true }),
                mode: { .layoutAndAgents },
                captureExtras: { $0 },
                present: { _, _ in },
                resumeAgents: { source, _, _, _ in (source, []) },
                resolveHostID: { _ in hostID }
            )
            await recovery.start(periodic: false)
            coordinator.workspaceRecovery = recovery

            let gate = try #require(coordinator.tmuxService.workflowInputGate)
            let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID, inputGate: gate)
            coordinator.agentWorkflowStore = store
            let instances = try await store.reconcile([.init(
                pluginID: "codex", processID: 123, processRuntimeID: "runtime",
                workspacePane: workspace, paneID: "%1", conversationID: "thr-A",
                displayName: "Developer", workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
            )])
            let instance = try #require(instances.first)
            let stepSelection = AgentModelSelection(model: "gpt-5.4", effort: "high")
            let userSelection = AgentModelSelection(model: "gpt-5.4-mini", effort: "medium")
            let node = AgentWorkflowNode(name: "Implement", agentInstanceID: instance.id, modelSelection: stepSelection)
            let definition = try await store.saveDefinition(
                .init(name: "Step Model Guard", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id, initialInput: .init(text: "Task")),
                expectedRevision: nil
            )
            let run = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: Date(), authorizationExpiresAt: .distantFuture, startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let preparedRun = try await store.update(runID: run.id) { _ = try $0.prepareInvocation(nodeID: node.id, now: Date()) }
            let invocation = try #require(preparedRun.invocations.first)
            await coordinator.refreshAgentCommandIdentity()
            #expect(coordinator.agentID(forPane: "%1") == instance.agentID)
            #expect(gate.isWorkflowReserved(coordinator.agentID(forPane: "%1")))

            let inspectCalls = LockIsolated(0)
            let delivery = AgentWorkflowTerminalTransport(
                store: store,
                gate: gate,
                temporaryDirectory: root.appendingPathComponent("input"),
                inspect: { current in
                    let call = inspectCalls.withValue { count -> Int in
                        count += 1
                        return count
                    }
                    // Call 1 is pre-configure inspect; Call 2 is post-configure recheck before submit.
                    if call == 2 {
                        signalRecheckEntered.yield()
                        for await _ in releaseRecheck {
                            break
                        }
                    }
                    return current
                },
                loadModels: { current in
                    try await coordinator.handleAgentModels(.init(workspacePane: current.workspacePane), paneID: current.paneID)
                },
                configureModel: { current, selection, input in
                    let target = try #require(input.target)
                    _ = try await coordinator.handleAgentModels(
                        .init(
                            workspacePane: current.workspacePane,
                            runtimeID: target.runtimeID,
                            selection: selection,
                            expectedSelection: target.expectedSelection,
                            expectedConversationID: target.conversationID
                        ),
                        paneID: current.paneID,
                        workflowInput: input,
                        expectedConversationID: target.conversationID
                    )
                },
                submit: { _, _, _, validate, _ in
                    try validate {
                        submittedSelection.setValue(liveSelection.value)
                    }
                },
                onFailure: { Issue.record("\($0)") }
            )

            try await delivery.transport.prepare(invocation, instance)
            _ = try await store.update(runID: run.id) { try $0.beginWriting(invocationID: invocation.id, instance: instance, now: Date()) }

            let writeTask = Task {
                try await delivery.transport.write(invocation, instance)
            }
            for await _ in recheckEntered {
                break
            }

            // Workflow has confirmed `gpt-5.4 / high` and is paused before submit.
            #expect(liveSelection.value == stepSelection)
            #expect(nativeWrites.value == 1)
            #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == false)

            let midDeliveryRead = try await coordinator.handleAgentModels(.init(workspacePane: workspace), paneID: "%1")
            #expect(midDeliveryRead.selection == stepSelection)
            #expect(midDeliveryRead.unavailableReason == AgentWorkflowInputGate.stepModelDeliveryActiveMessage)

            // External user switch using the freshly read `expectedSelection` must be rejected with zero writes.
            await #expect(throws: AgentModelError.self) {
                try await coordinator.handleAgentModels(
                    .init(
                        workspacePane: workspace,
                        runtimeID: "runtime",
                        selection: userSelection,
                        expectedSelection: midDeliveryRead.selection,
                        expectedConversationID: "thr-A"
                    ),
                    paneID: "%1"
                )
            }
            #expect(liveSelection.value == stepSelection)
            #expect(nativeWrites.value == 1)

            // Resume delivery: task must be submitted under the step's confirmed model.
            signalReleaseRecheck.finish()
            try await writeTask.value
            await delivery.transport.discard(invocation.id)
            #expect(submittedSelection.value == stepSelection)

            // Immediately after submit finishes (Workflow still active/reserving Agent), user switch succeeds.
            #expect(coordinator.supportsWorkingModelSwitch(forPane: "%1") == true)
            let afterSubmit = try await coordinator.handleAgentModels(
                .init(
                    workspacePane: workspace,
                    runtimeID: "runtime",
                    selection: userSelection,
                    expectedSelection: stepSelection,
                    expectedConversationID: "thr-A"
                ),
                paneID: "%1"
            )
            #expect(afterSubmit.selection == userSelection)
            #expect(liveSelection.value == userSelection)
            #expect(nativeWrites.value == 2)
        }
    }

    @Test("AgentMessageService.modelSwitchAvailability ignores Workflow occupancy while keeping message and shutdown guards")
    func modelSwitchAvailabilityAllowsWorkflowOccupancyWhilePreservingMessageAndShutdownGuards() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-model-availability-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "runtime",
            workspacePane: workspace,
            paneID: "%1",
            conversationID: "thr-A",
            displayName: "Dev",
            workingDirectory: root.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let store = AgentMessageStore(directory: root.appendingPathComponent("messages"))
        let catalog = AgentRuntimeCatalog(hostID: hostID, bridgeFile: root.appendingPathComponent("bridges.json")) { _ in [AgentWorkflowObservation(instance)] }
        let writer = AgentInputWriter(gate: AgentWorkflowInputGate(), inspect: { $0 }, submit: { _, _, _, _, _ in })
        let service = AgentMessageService(
            store: store,
            catalog: catalog,
            writer: writer,
            temporaryDirectory: root.appendingPathComponent("input"),
            inspect: { $0 },
            occupied: { _ in "This Agent is participating in a Workflow. Open Workflows or use its terminal to take over." },
            provider: { _ in nil },
            onFailure: { _ in }
        )

        // Chat sending still sees Workflow occupancy, while model switching is allowed for both transports.
        #expect(try await service.availability(instance.agentID) != nil)
        #expect(try await service.modelSwitchAvailability(instance.agentID, supportsWorkingSwitch: false) == nil)
        #expect(try await service.modelSwitchAvailability(instance.agentID, supportsWorkingSwitch: true) == nil)

        // Pending ordinary chat message still blocks TUI model switches, while native working switch remains allowed.
        try await store.insert(AgentMessage(id: UUID(), instance: instance, text: "Pending question"))
        #expect(try await service.modelSwitchAvailability(instance.agentID, supportsWorkingSwitch: false) != nil)
        #expect(try await service.modelSwitchAvailability(instance.agentID, supportsWorkingSwitch: true) == nil)

        // Shutting down blocks both.
        await service.shutdown()
        #expect(try await service.modelSwitchAvailability(instance.agentID, supportsWorkingSwitch: true) != nil)
    }
}
