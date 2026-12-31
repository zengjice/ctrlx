import CtrlxLoopbackTestSupport
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentTabRenameIdentityTests {
    @Test("Renaming hydrates missing pane metadata and verifies a recovered conversation", arguments: ["ready", "metadata", "conversation", "replacement", "draft"])
    func refreshBeforeRename(scenario: String) async throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sessionID = UUID().uuidString
        let live = PaneState(paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo", agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: sessionID, workspaceIdentity: workspace)
        let proof = try AgentSessionIdentity(source: #require(AgentForkSource(pane: live)), processID: "123", runtimeID: "runtime")
        let stored = LockIsolated<AgentSessionIdentity?>(proof)
        let writes = LockIsolated(0)
        let windowTitle = LockIsolated("")
        let separator = String(PaneInfo.fieldSeparator)
        let makeRow: @Sendable () -> String = {
            ["%1", "work", "0", "0", "codex", "/repo", "80", "5", "1", "", "", windowTitle.value, "1", "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1"].joined(separator: separator)
        }
        let result: @Sendable (String, [String]) throws -> ProcessResult = { executable, arguments in
            let output: String
            if executable == "/bin/ps" {
                output = "100 1 zsh\n123 100 codex"
            } else if arguments.joined(separator: " ").contains("capture-pane") {
                let input = scenario == "draft" ? "unsent draft" : "\u{1b}[2mAsk Codex to do anything\u{1b}[0m"
                output = ["80", "5", "2", "1", "1", "1", "0", "codex"].joined(separator: "\u{1f}") + "\n\n› \(input)\n\nTest Model · /repo\n"
            } else if arguments.last?.contains("#{pane_pid}") == true {
                output = ["%1", "100", "/repo"].joined(separator: separator)
            } else if arguments.joined(separator: " ").contains("rename-window") {
                windowTitle.setValue("renamed")
                output = ""
            } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                output = makeRow()
            } else if arguments.contains("list-clients") {
                output = ""
            } else {
                throw AgentWorkflowError("Unexpected fixture command: \(arguments)")
            }
            return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].load = { _ in stored.value }
            $0[AgentSessionIdentityClient.self].save = { stored.setValue($0)
                return true
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in scenario == "replacement" ? "replacement" : "runtime" }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in scenario == "replacement" ? nil : sessionID }
            $0[AgentSessionIdentityClient.self].codexNavigationSessionIDAtLaunch = { _, _ in scenario == "replacement" ? nil : sessionID }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in .init(executable: "/codex", arguments: [], version: "codex-cli 0.175.0") }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in try result(executable, arguments) }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await launch { writes.withValue { $0 += 1 } }
                #expect(arguments.joined(separator: " ").contains("send-keys"))
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-identity-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try await registry.enable("codex", host: MockPluginHost(), env: .init(pluginRoot: root, stateDir: root, appVersion: "test", settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: root))
            coordinator.pluginRegistry = registry
            var cached = live
            if scenario == "metadata" {
                cached.currentPath = ""
            }
            if scenario == "conversation" {
                cached.agentSession = nil
                cached.claudeSessionID = nil
            }
            coordinator.windowManager.setPaneStatesForPreview([cached])
            let target = AgentSessionControlTarget(
                workspacePane: workspace,
                pluginID: "codex",
                runtimeID: "runtime",
                conversationID: sessionID
            )
            let feedback = try await coordinator.renameTerminalWindow("@1", name: "renamed", expectedWorkspacePane: workspace, expectedAgentTarget: target)
            if scenario == "replacement" || scenario == "draft" {
                #expect(feedback?.outcome != .applied && feedback?.outcome != .sent)
                #expect(writes.value == 0)
            } else {
                #expect(feedback?.outcome == .sent)
                #expect(writes.value == 1)
                #expect(coordinator.windowManager.paneStates["%1"]?.claudeSessionID == sessionID)
            }
            await registry.disable("codex")
        }
    }

    @Test(
        "Antigravity tab rename uses native daemon discovery over drafts and handles Channel B 1.6.4 fallback",
        arguments: [
            "native-daemon-with-draft",
            "tui-fallback-best-of-n-ctx",
            "tui-fallback-busy-cancel",
            "native-mismatch-no-fallback",
            "retry-sync-switched-missing-endpoint",
            "tui-fallback-switched-before-launch",
        ]
    )
    func antigravityTabRenameEndToEnd(scenario: String) async throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sessionID = UUID().uuidString.lowercased()
        let switchedSessionID = UUID().uuidString.lowercased()
        let live = PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            isActive: true,
            windowName: scenario == "retry-sync-switched-missing-endpoint" ? "Renamed Agy" : "agy",
            agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: "501:123:1000:1"),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )
        let tuiWrites = LockIsolated(0)
        let nativeWrites = LockIsolated(0)
        let windowTitle = LockIsolated(scenario == "retry-sync-switched-missing-endpoint" ? "Renamed Agy" : "agy")
        let separator = String(PaneInfo.fieldSeparator)
        let makeRow: @Sendable () -> String = {
            [
                "%1", "work", "0", "0", "agy", "/repo", "80", "5", "1", "", "", windowTitle.value, "1", "", "", "", "@1",
                workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1",
            ].joined(separator: separator)
        }
        let ruleColor = "\u{1b}[38;5;240m"
        let topRule = ruleColor + String(repeating: "─", count: 80) + "\u{1b}[39m"
        let ctxBottom = ruleColor + String(repeating: "─", count: 69) + "\u{1b}[38;5;245m ctx 42% " + ruleColor + "──\u{1b}[39m"
        let bestOfN = "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mBest-of-N mode: parallel arms, /model to pick models (shift+tab to cycle)\u{1b}[39m"
        let result: @Sendable (String, [String]) throws -> ProcessResult = { executable, arguments in
            let output: String
            if executable == "/bin/ps" {
                output = "100 1 zsh\n123 100 agy"
            } else if arguments.joined(separator: " ").contains("capture-pane") {
                let rows: [String]
                switch scenario {
                case "native-daemon-with-draft":
                    rows = ["", topRule, "> unsent user draft", ctxBottom, "? for shortcuts"]
                case "tui-fallback-busy-cancel":
                    rows = ["", topRule, "> ", ctxBottom, "esc to cancel   auto · Gemini 4 Neon · xhigh"]
                default:
                    rows = ["Assistant: Codex uses esc to interrupt.", topRule, bestOfN, ctxBottom, "? for shortcuts   auto · Gemini 4 Neon · xhigh"]
                }
                output = ["80", "5", "2", "2", "1", "1", "0", "agy"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
            } else if arguments.last?.contains("#{pane_pid}") == true {
                output = ["%1", "100", "/repo"].joined(separator: separator)
            } else if arguments.joined(separator: " ").contains("rename-window") {
                windowTitle.setValue("Renamed Agy")
                output = ""
            } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                output = makeRow()
            } else if arguments.contains("list-clients") {
                output = ""
            } else {
                throw AgentWorkflowError("Unexpected fixture command: \(arguments)")
            }
            return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }

        let peer = try #require(PluginIngressPeer.capture(peerPID: 123, userID: 501) { pid in
            guard pid == 123 else { return nil }
            return .init(processID: 123, parentProcessID: 1, userID: 501, startSeconds: 1_000, startMicroseconds: 1)
        })
        let discoveredEndpoint = try #require(AntigravityLSEndpoint(address: "127.0.0.1:55702", csrfToken: "daemon-csrf"))
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("rename-agy-e2e-\(UUID())")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { pid in pid == "123" ? "501:123:1000:1" : nil }
            $0[PluginIngressPeerClient.self].captureProcess = { pid in pid == 123 ? peer : nil }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(
                    executable: "/usr/local/bin/agy",
                    arguments: ["--no-server"],
                    configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": tempRoot.path],
                    version: "1.6.4"
                )
            }
            $0[AntigravityProcessSessionClient.self].livePresence = { _, _ in
                switch scenario {
                case "retry-sync-switched-missing-endpoint":
                    return .verified(switchedSessionID, configurationRoot: tempRoot.path)
                case "tui-fallback-best-of-n-ctx",
                     "tui-fallback-switched-before-launch":
                    return .verified(sessionID, configurationRoot: tempRoot.path)
                default:
                    return .unavailable
                }
            }
            $0[AntigravityProcessSessionClient.self].livePresenceAtLaunch = { _, _, _ in
                switch scenario {
                case "tui-fallback-switched-before-launch":
                    return .verified(switchedSessionID, configurationRoot: tempRoot.path)
                case "tui-fallback-best-of-n-ctx":
                    return .verified(sessionID, configurationRoot: tempRoot.path)
                default:
                    return .unavailable
                }
            }
            $0[AntigravityLSEndpointDiscoveryClient.self].discover = { pid, runtime, conv, root in
                #expect(pid == "123" && runtime == "501:123:1000:1" && conv == sessionID && root == tempRoot.path)
                switch scenario {
                case "native-daemon-with-draft":
                    return .found(discoveredEndpoint)
                case "native-mismatch-no-fallback":
                    return .conversationMismatch(reason: "The active Antigravity conversation changed.")
                default:
                    return .unavailable(reason: "Shared server mode")
                }
            }
            $0[AntigravityLSEndpointDiscoveryClient.self].verifyAtLaunch = { _, _, _, _, endpoint in
                endpoint == discoveredEndpoint
            }
            $0[AntigravityConversationClient.self].rename = { endpoint, id, title, _, beforeWrite in
                #expect(endpoint == discoveredEndpoint && id == sessionID)
                do {
                    try await MainActor.run {
                        try beforeWrite { nativeWrites.withValue { $0 += 1 } }
                    }
                    return .applied(title)
                } catch {
                    return .notSent(reason: error.localizedDescription, fallbackEligible: false)
                }
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in try result(executable, arguments) }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await launch { tuiWrites.withValue { $0 += 1 } }
                #expect(arguments.joined(separator: " ").contains("send-keys"))
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
            let logSink = PluginLogSink(logFileURL: tempRoot.appendingPathComponent("agy.log"))
            let host = LivePluginHost(
                pluginID: "antigravity",
                dispatcher: PluginEventDispatcher { _, _, _, _, _, _ in },
                logSink: logSink,
                onSetProjects: { _, _ in },
                onSendText: { _, _, _ in },
                onSendKeys: { _, _, _ in },
                onAgentPanes: { _ in [] },
                captureObservedPeer: { [weak coordinator] origin in await coordinator?.captureObservedPluginPeer(origin) },
                captureOrigin: { [weak coordinator] paneID in await coordinator?.capturePluginEventOrigin(pluginID: "antigravity", paneID: paneID) },
                captureInvocation: { [weak coordinator] origin in await coordinator?.capturePluginProcessInvocation(origin) }
            )
            try await agyCore.initialize(
                .init(pluginRoot: tempRoot, stateDir: tempRoot, appVersion: "test", settings: Data(), marketplaceSource: tempRoot),
                host: host
            )
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([live])

            let target = AgentSessionControlTarget(
                workspacePane: workspace,
                pluginID: "antigravity",
                runtimeID: "501:123:1000:1",
                conversationID: sessionID
            )
            let feedback: AgentSessionRenameFeedback?
            if scenario == "retry-sync-switched-missing-endpoint" {
                feedback = await coordinator.syncAgentSessionTitle(
                    .init(windowId: "@1", expectedTitle: "Renamed Agy", target: target),
                    expectedWorkspacePane: workspace
                )
            } else {
                feedback = try await coordinator.renameTerminalWindow(
                    "@1",
                    name: "Renamed Agy",
                    expectedWorkspacePane: workspace,
                    expectedAgentTarget: target
                )
            }
            switch scenario {
            case "native-daemon-with-draft":
                #expect(feedback?.outcome == .applied)
                #expect(feedback?.message == nil)
                #expect(nativeWrites.value == 1)
                #expect(tuiWrites.value == 0)
            case "tui-fallback-best-of-n-ctx":
                #expect(feedback?.outcome == .sent)
                #expect(feedback?.message == nil)
                #expect(nativeWrites.value == 0)
                #expect(tuiWrites.value == 1)
            case "tui-fallback-busy-cancel":
                #expect(feedback?.outcome == .deferred)
                #expect(feedback?.canRetry == true)
                #expect(nativeWrites.value == 0)
                #expect(tuiWrites.value == 0)
            default:
                #expect(feedback?.outcome == .notSent)
                #expect(feedback?.canRetry == false)
                #expect(nativeWrites.value == 0)
                #expect(tuiWrites.value == 0)
            }
            await agyCore.shutdown()
        }
    }

    @Test(
        "R1: Antigravity Channel B blocks first-sync unlocked/switch and relocated ANTIGRAVITY_APP_DATA_DIR with liveValue while preserving verified fallback",
        arguments: ["first-unlocked-then-switched", "relocated-app-data-dir", "verified-same-session-fallback"]
    )
    func antigravityLivePresenceFirstSyncAndRelocation(scenario: String) async throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sessionID = UUID().uuidString.lowercased()
        let switchedSessionID = UUID().uuidString.lowercased()
        let pid = String(getpid())
        let runtime = try #require(AgentSessionIdentityClient.processRuntimeID(pid))
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rename-agy-r1-\(UUID())")
            .resolvingSymlinksInPath()
        let presenceDir = tempRoot.appendingPathComponent("antigravity-cli/presence")
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        var openFDs: [Int32] = []
        defer {
            for fd in openFDs {
                Darwin.close(fd)
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }
        func lockConversation(_ id: String) throws {
            let path = presenceDir.appendingPathComponent(id + ".lock").path
            let fd = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            try #require(fd >= 0)
            openFDs.append(fd)
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        }
        if scenario == "verified-same-session-fallback" {
            try lockConversation(sessionID)
        }

        let live = PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            isActive: true,
            windowName: "agy",
            agentSession: .init(paneId: "%1", pluginID: "antigravity", state: .idle, processRuntimeID: runtime),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )
        let tuiWrites = LockIsolated(0)
        let windowTitle = LockIsolated("agy")
        let separator = String(PaneInfo.fieldSeparator)
        let makeRow: @Sendable () -> String = {
            [
                "%1", "work", "0", "0", "agy", "/repo", "80", "5", "1", "", "", windowTitle.value, "1", "", "", "", "@1",
                workspace.serverID, workspace.sessionID.uuidString, workspace.windowID.uuidString, workspace.paneID.uuidString, "$1",
            ].joined(separator: separator)
        }
        let ruleColor = "\u{1b}[38;5;240m"
        let topRule = ruleColor + String(repeating: "─", count: 80) + "\u{1b}[39m"
        let ctxBottom = ruleColor + String(repeating: "─", count: 69) + "\u{1b}[38;5;245m ctx 42% " + ruleColor + "──\u{1b}[39m"
        let bestOfN = "\u{1b}[38;5;111m>\u{1b}[39m \u{1b}[38;5;109mBest-of-N mode: parallel arms, /model to pick models (shift+tab to cycle)\u{1b}[39m"
        let result: @Sendable (String, [String]) throws -> ProcessResult = { executable, arguments in
            let output: String
            if executable == "/bin/ps" {
                output = "100 1 zsh\n\(pid) 100 agy"
            } else if arguments.joined(separator: " ").contains("capture-pane") {
                let rows = ["", topRule, bestOfN, ctxBottom, "? for shortcuts   auto · Gemini 4 Neon · xhigh"]
                output = ["80", "5", "2", "2", "1", "1", "0", "agy"].joined(separator: "\u{1f}") + "\n" + rows.joined(separator: "\n") + "\n"
            } else if arguments.last?.contains("#{pane_pid}") == true {
                output = ["%1", "100", "/repo"].joined(separator: separator)
            } else if arguments.joined(separator: " ").contains("rename-window") {
                windowTitle.setValue("Renamed Agy")
                output = ""
            } else if arguments.contains("list-panes") || arguments.contains("display-message") {
                output = makeRow()
            } else if arguments.contains("list-clients") {
                output = ""
            } else {
                throw AgentWorkflowError("Unexpected fixture command: \(arguments)")
            }
            return .init(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }

        let peer = try #require(PluginIngressPeerClient.liveValue.captureProcess(getpid()))
        var roots = ["ANTIGRAVITY_GEMINI_DIR": tempRoot.path]
        if scenario == "relocated-app-data-dir" {
            roots["ANTIGRAVITY_APP_DATA_DIR"] = tempRoot.appendingPathComponent("custom-app-data").path
        }
        let configuredRoots = roots

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { targetPID in targetPID == pid ? runtime : nil }
            $0[PluginIngressPeerClient.self].captureProcess = { targetPID in targetPID == getpid() ? peer : nil }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(
                    executable: "/usr/local/bin/agy",
                    arguments: ["--no-server"],
                    configurationRoots: configuredRoots,
                    version: "1.6.4"
                )
            }
            $0[AntigravityProcessSessionClient.self] = .liveValue
            $0[AntigravityLSEndpointDiscoveryClient.self].discover = { _, _, _, _ in
                .unavailable(reason: "Shared server mode")
            }
            $0[ProcessRunner.self].run = { executable, arguments, _, _ in try result(executable, arguments) }
            $0[ProcessRunner.self].runWithLaunch = { _, arguments, _, _, launch in
                try await launch { tuiWrites.withValue { $0 += 1 } }
                #expect(arguments.joined(separator: " ").contains("send-keys"))
                return .init(exitCode: 0, stdout: Data(), stderr: Data())
            }
        } operation: {
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.tmuxService.workflowInputGate = AgentWorkflowInputGate()
            let registry = PluginRegistry()
            let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
            let logSink = PluginLogSink(logFileURL: tempRoot.appendingPathComponent("agy.log"))
            let host = LivePluginHost(
                pluginID: "antigravity",
                dispatcher: PluginEventDispatcher { _, _, _, _, _, _ in },
                logSink: logSink,
                onSetProjects: { _, _ in },
                onSendText: { _, _, _ in },
                onSendKeys: { _, _, _ in },
                onAgentPanes: { _ in [] },
                captureObservedPeer: { [weak coordinator] origin in await coordinator?.captureObservedPluginPeer(origin) },
                captureOrigin: { [weak coordinator] paneID in await coordinator?.capturePluginEventOrigin(pluginID: "antigravity", paneID: paneID) },
                captureInvocation: { [weak coordinator] origin in await coordinator?.capturePluginProcessInvocation(origin) }
            )
            try await agyCore.initialize(
                .init(pluginRoot: tempRoot, stateDir: tempRoot, appVersion: "test", settings: Data(), marketplaceSource: tempRoot),
                host: host
            )
            registry.installCoreForTesting("antigravity", core: agyCore)
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([live])

            let target = AgentSessionControlTarget(
                workspacePane: workspace,
                pluginID: "antigravity",
                runtimeID: runtime,
                conversationID: sessionID
            )
            let feedback = try await coordinator.renameTerminalWindow(
                "@1",
                name: "Renamed Agy",
                expectedWorkspacePane: workspace,
                expectedAgentTarget: target
            )

            switch scenario {
            case "first-unlocked-then-switched":
                #expect(feedback?.outcome == .notSent)
                #expect(feedback?.canRetry == false)
                #expect(tuiWrites.value == 0)
                // Configuration root must already be cached even though no lock existed on first sync.
                #expect(coordinator.antigravityPresenceRootByPane["%1"]?.runtimeID == runtime)
                #expect(coordinator.antigravityPresenceRootByPane["%1"]?.root == tempRoot.path)
                // Direct async/launch checks must both fail closed while unlocked.
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.verifyNonNativeConversationWriter(
                        paneID: "%1",
                        pluginID: "antigravity",
                        processID: pid,
                        runtimeID: runtime,
                        expectedConversationID: sessionID,
                        isNativeAuthoritative: false
                    )
                }
                #expect(throws: AgentModelError.self) {
                    try coordinator.verifyNonNativeConversationWriterAtLaunch(
                        paneID: "%1",
                        pluginID: "antigravity",
                        processID: pid,
                        runtimeID: runtime,
                        expectedConversationID: sessionID,
                        isNativeAuthoritative: false
                    )
                }
                // Even if the process now switches to conversation B before terminal launch,
                // the synchronous launch-boundary check must reject with zero writes.
                try lockConversation(switchedSessionID)
                #expect(throws: AgentModelError.self) {
                    try coordinator.verifyNonNativeConversationWriterAtLaunch(
                        paneID: "%1",
                        pluginID: "antigravity",
                        processID: pid,
                        runtimeID: runtime,
                        expectedConversationID: sessionID,
                        isNativeAuthoritative: false
                    )
                }
                #expect(tuiWrites.value == 0)
            case "relocated-app-data-dir":
                #expect(feedback?.outcome == .notSent)
                #expect(feedback?.canRetry == false)
                #expect(tuiWrites.value == 0)
                await #expect(throws: AgentModelError.self) {
                    try await coordinator.verifyNonNativeConversationWriter(
                        paneID: "%1",
                        pluginID: "antigravity",
                        processID: pid,
                        runtimeID: runtime,
                        expectedConversationID: sessionID,
                        isNativeAuthoritative: false
                    )
                }
            case "verified-same-session-fallback":
                #expect(feedback?.outcome == .sent)
                #expect(feedback?.message == nil)
                #expect(tuiWrites.value == 1)
            default:
                Issue.record("Unexpected scenario \(scenario)")
            }
            await agyCore.shutdown()
        }
    }
}
