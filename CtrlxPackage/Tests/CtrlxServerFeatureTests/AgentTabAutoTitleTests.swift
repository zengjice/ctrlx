import CtrlxLoopbackTestSupport
@testable import CtrlxCore
import ClaudeCodePluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCommon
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
@testable import CtrlxServerFeature

private actor StubLaunchPluginCore: PluginCore {
    let launchCommand: LaunchCommand
    init(launchCommand: LaunchCommand) {
        self.launchCommand = launchCommand
    }
    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { launchCommand }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }
}

private actor StubAutoTitleSidecar: PluginCore {
    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }
}

private actor SpyRenamingAndTitleCore: PluginCore, AgentWorkflowProviding, AgentSessionRenaming, AgentSessionTitleProviding {
    private(set) var stageBRenameCalls = 0
    private let title: String

    init(title: String) {
        self.title = title
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }

    nonisolated var workflowCapabilities: AgentWorkflowCapabilities { .init(maximumInputBytes: 64 * 1_024, mediaTypes: []) }
    nonisolated var workflowComposer: AgentWorkflowComposer { .init(prompt: "> ") }
    nonisolated var workflowCLIVersionSupport: String? { nil }
    nonisolated func supportsWorkflowCLI(_: String) -> Bool { true }
    nonisolated func workflowTranscript(conversationID _: String, nativeTurnID _: String, prompt _: String, candidate _: String) -> any AgentWorkflowTranscriptParser {
        fatalError("Unused in title test")
    }

    nonisolated var sessionRenameCommand: AgentSessionRenameCommand { .inline("/rename") }

    func renameSessionNative(
        _: String,
        context _: AgentSessionControlContext,
        beforeWrite _: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> {
        stageBRenameCalls += 1
        return .applied("unexpected")
    }

    func nativeSessionTitle(for _: AgentSessionTitleQuery) async -> String? {
        title
    }
}

private actor ControlledTitleProvider: AgentSessionTitleProviding {
    private var nextTitle: String?
    private var barrier: CheckedContinuation<Void, Never>?
    private var onEnteredRead: (@Sendable () -> Void)?

    init(title: String? = nil) {
        self.nextTitle = title
    }

    func setTitle(_ title: String?) {
        nextTitle = title
    }

    func pauseNextRead(onEntered: @escaping @Sendable () -> Void) {
        onEnteredRead = onEntered
    }

    func resumeRead() {
        barrier?.resume()
        barrier = nil
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws {}
    func handleIngress(_: IngressFrame) async -> PluginEvent? { nil }
    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async {}
    func refreshProjects() async {}
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? { nil }
    func install(configRoot _: String?) async throws -> InstallResult { .installed(message: "ok") }
    func uninstall(configRoot _: String?) async throws {}
    func installStatus(configRoot _: String?) async -> PluginInstallStatus { .installed(version: "1.0") }
    func shutdown() async {}
    func applySettings(_: Data) async -> SettingsResult { .applied }

    func nativeSessionTitle(for _: AgentSessionTitleQuery) async -> String? {
        if let hook = onEnteredRead {
            onEnteredRead = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                barrier = cont
                hook()
            }
        }
        return nextTitle
    }
}

@Suite("Agent Automatic Session Tab Titles")
struct AgentTabAutoTitleTests {
    // MARK: - Normalization, Placeholder & Ownership Rules

    @Test("Normalizes newlines, tabs, ANSI escapes, control chars, 48-char limit, and 200 UTF-8 byte limit")
    func titleNormalization() {
        #expect(AgentTabAutoTitle.normalize(nil) == nil)
        #expect(AgentTabAutoTitle.normalize("   \n\t  ") == nil)
        #expect(AgentTabAutoTitle.normalize("\u{0007}\u{001B}[31mFix\t\tlogin\n  bug\u{001B}[0m\r\n") == "Fix login bug")

        let exactly48 = String(repeating: "a", count: 48)
        #expect(AgentTabAutoTitle.normalize(exactly48) == exactly48)

        let over48 = String(repeating: "a", count: 60)
        let truncated48 = AgentTabAutoTitle.normalize(over48)
        #expect(truncated48?.count == 48)
        #expect(truncated48?.hasSuffix("…") == true)

        // 48 four-byte emoji would be 192 bytes (fits); verify 48 multi-scalar emoji cluster exceeds 200 bytes and trims safely.
        let familyEmoji = "👨‍👩‍👧‍👦" // 25 UTF-8 bytes per Swift Character
        let longEmoji = String(repeating: familyEmoji, count: 12) // 12 chars, 300 UTF-8 bytes
        let normalizedEmoji = AgentTabAutoTitle.normalize(longEmoji)
        #expect(normalizedEmoji != nil)
        #expect((normalizedEmoji?.utf8.count ?? 999) <= AgentTabAutoTitle.maxUTF8Bytes)
        #expect(normalizedEmoji?.hasSuffix("…") == true)
    }

    @Test("Classifies default placeholders vs protected custom names and detects external renames even back to codex")
    func ownershipClassification() {
        for placeholder in ["claude", "codex", "traex", "traecli", "agy", "opencode", "pi", "omp", "terminal 1", "terminal 42", "zsh", "bash", "fish", "sh", "Claude Code", ""] {
            #expect(AgentTabAutoTitle.isDefaultPlaceholderTitle(placeholder), "Expected placeholder: \(placeholder)")
            #expect(AgentTabAutoTitle.evaluateOwnership(windowName: placeholder, hasManualTitle: false, autoTitle: nil) == .autoEligible)
        }

        for custom in ["main dev", "account dev", "feat/oauth", "Developer", "Reviewer", "terminal"] {
            #expect(!AgentTabAutoTitle.isDefaultPlaceholderTitle(custom), "Expected custom protected: \(custom)")
            #expect(AgentTabAutoTitle.evaluateOwnership(windowName: custom, hasManualTitle: false, autoTitle: nil) == .legacyCustomProtected)
        }

        // Manual lock beats everything, even default names like "codex".
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "codex", hasManualTitle: true, autoTitle: nil) == .manualLocked)
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "Fix auth", hasManualTitle: true, autoTitle: "Fix auth") == .manualLocked)

        // Matching @ctrlx-auto-title stays auto-eligible for continuous updates.
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "Fix auth", hasManualTitle: false, autoTitle: "Fix auth") == .autoEligible)

        // D1: Diverging from @ctrlx-auto-title — even back to "codex" — is an observable external rename!
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "codex", hasManualTitle: false, autoTitle: "Fix auth") == .externallyRenamed)
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "custom", hasManualTitle: false, autoTitle: "Fix auth") == .externallyRenamed)
    }

    // MARK: - OMP PluginCore, PluginRegistry & Process Argv/Env Root Parsing (D5)

    @Test("PluginRegistry exposes AgentSessionTitleProviding for omp")
    @MainActor
    func pluginRegistryWrapsOmpForTitleProviding() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omp-reg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let manifestJSON = """
        {
          "id": "omp",
          "display_name": "OMP",
          "short_name": "omp",
          "version": "0.1.2",
          "min_ctrlx_version": "0.1.0",
          "runtime": "sidecar",
          "executable": "bin/sidecar",
          "process_names": ["omp"]
        }
        """
        try manifestJSON.write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let manifest = try PluginManifest.load(fromPluginRoot: dir)
        let registry = PluginRegistry()
        registry.attachPaths(CtrlxPaths(stateRootOverride: dir))
        registry.registerSidecar(manifest: manifest, root: dir, source: .folder)
        let core = registry.makeCore("omp")
        #expect(core is OmpPluginCore)
        #expect(core is any AgentSessionTitleProviding)
    }

    @Test("OmpSessionTitleCache reads rewritable title header, prefers session_info, excludes subagents, isolates profiles, and invalidates cache")
    func ompSessionTitleReaderAndIsolation() async throws {
        let rootA = FileManager.default.temporaryDirectory.appendingPathComponent("omp-a-\(UUID().uuidString)", isDirectory: true)
        let rootB = FileManager.default.temporaryDirectory.appendingPathComponent("omp-b-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let sessionsA = rootA.appendingPathComponent("sessions/--proj--", isDirectory: true)
        let sessionsB = rootB.appendingPathComponent("sessions/--proj--", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionsB, withIntermediateDirectories: true)

        let sid = "omp-session-01"
        let subSID = "omp-subagent-01"
        let fileA = sessionsA.appendingPathComponent("2026_\(sid).jsonl")
        let fileB = sessionsB.appendingPathComponent("2026_\(sid).jsonl")
        let subFile = sessionsA.appendingPathComponent("2026_\(subSID).jsonl")

        try [
            #"{"type":"title","v":1,"title":"OMP Profile A Title","pad":"   "}"#,
            #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#,
            #"{corrupt line"#,
        ].joined(separator: "\n").write(to: fileA, atomically: true, encoding: .utf8)

        try [
            #"{"type":"title","v":1,"title":"OMP Profile B Title","pad":"   "}"#,
            #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#,
        ].joined(separator: "\n").write(to: fileB, atomically: true, encoding: .utf8)

        try [
            #"{"type":"title","v":1,"title":"Subagent OMP Title"}"#,
            #"{"type":"session","id":"\#(subSID)","cwd":"/repo","parentSession":"\#(sid)"}"#,
        ].joined(separator: "\n").write(to: subFile, atomically: true, encoding: .utf8)

        let cache = OmpSessionTitleCache()
        let sessionsRootA = rootA.appendingPathComponent("sessions").path
        #expect(await cache.title(sessionsDirectory: sessionsRootA, sessionID: sid) == "OMP Profile A Title")
        #expect(await cache.title(sessionsDirectory: sessionsRootA, sessionID: subSID) == nil)
        #expect(await cache.metrics().fileReads == 1)

        // Repeat read hits stat cache.
        #expect(await cache.title(sessionsDirectory: sessionsRootA, sessionID: sid) == "OMP Profile A Title")
        #expect(await cache.metrics().fileReads == 1)

        // Appending session_info overrides leading title; clearing returns nil.
        try [
            #"{"type":"title","v":1,"title":"OMP Profile A Title","pad":"   "}"#,
            #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#,
            #"{"type":"session_info","name":"OMP Renamed"}"#,
        ].joined(separator: "\n").write(to: fileA, atomically: true, encoding: .utf8)
        #expect(await cache.title(sessionsDirectory: sessionsRootA, sessionID: sid) == "OMP Renamed")
        #expect(await cache.metrics().fileReads == 2)

        try [
            #"{"type":"title","v":1,"title":"OMP Profile A Title","pad":"   "}"#,
            #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#,
            #"{"type":"session_info","name":""}"#,
        ].joined(separator: "\n").write(to: fileA, atomically: true, encoding: .utf8)
        #expect(await cache.title(sessionsDirectory: sessionsRootA, sessionID: sid) == nil)

        // Cross-account isolation through OmpPluginCore.
        try [
            #"{"type":"title","v":1,"title":"OMP Profile A Final"}"#,
            #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#,
        ].joined(separator: "\n").write(to: fileA, atomically: true, encoding: .utf8)

        let core = OmpPluginCore(sidecar: StubAutoTitleSidecar())
        let invA = AgentResumeInvocation(executable: "/usr/bin/omp", arguments: [], configurationRoots: ["OMP_AGENT_DIR": rootA.path])
        let invB = AgentResumeInvocation(executable: "/usr/bin/omp", arguments: [], configurationRoots: ["OMP_AGENT_DIR": rootB.path])
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: invA)) == "OMP Profile A Final")
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: invB)) == "OMP Profile B Title")
        #expect(await core.nativeSessionTitle(for: .init(sessionID: sid, invocation: nil)) == nil)
    }

    @Test("WorkspaceAgentProcessClient parses OMP_AGENT_DIR, omp --profile/--session-dir, and pi --agent-dir/--session-dir; rejects conflicts")
    func processArgsParsingForOmpAndPi() throws {
        func makeProcArgs(executable: String, argv: [String], env: [String]) -> Data {
            var data = Data()
            var argc = Int32(argv.count)
            withUnsafeBytes(of: &argc) { data.append(contentsOf: $0) }
            data.append(contentsOf: executable.utf8)
            data.append(0)
            for arg in argv {
                data.append(contentsOf: arg.utf8)
                data.append(0)
            }
            for item in env {
                data.append(contentsOf: item.utf8)
                data.append(0)
            }
            return data
        }

        // OMP --profile resolves under HOME/.omp/profiles/<name>/agent.
        let ompProfileData = makeProcArgs(
            executable: "/usr/local/bin/omp",
            argv: ["omp", "--profile", "work", "--session-dir", "/tmp/omp-sessions"],
            env: ["HOME=/Users/tester"]
        )
        let parsedOmp = try WorkspaceAgentProcessArguments.parse(ompProfileData)
        #expect(parsedOmp.configurationRoots["OMP_AGENT_DIR"] == "/Users/tester/.omp/profiles/work/agent")
        #expect(parsedOmp.configurationRoots["OMP_SESSION_DIR"] == "/tmp/omp-sessions")

        // OMP env OMP_AGENT_DIR is preserved.
        let ompEnvData = makeProcArgs(
            executable: "/usr/local/bin/omp",
            argv: ["omp"],
            env: ["HOME=/Users/tester", "OMP_AGENT_DIR=/custom/omp/agent"]
        )
        #expect(try WorkspaceAgentProcessArguments.parse(ompEnvData).configurationRoots["OMP_AGENT_DIR"] == "/custom/omp/agent")

        // Conflicting --profile and OMP_AGENT_DIR throws (fail closed, never guess).
        let ompConflictData = makeProcArgs(
            executable: "/usr/local/bin/omp",
            argv: ["omp", "--profile=work"],
            env: ["HOME=/Users/tester", "OMP_AGENT_DIR=/other/omp/agent"]
        )
        #expect(throws: WorkspaceRecoveryError.self) {
            _ = try WorkspaceAgentProcessArguments.parse(ompConflictData)
        }

        // Pi --agent-dir and --session-dir parsed and conflict-checked.
        let piData = makeProcArgs(
            executable: "/usr/local/bin/pi",
            argv: ["pi", "--agent-dir", "/custom/pi", "--session-dir=/custom/pi-sessions"],
            env: ["HOME=/Users/tester"]
        )
        let parsedPi = try WorkspaceAgentProcessArguments.parse(piData)
        #expect(parsedPi.configurationRoots["PI_CODING_AGENT_DIR"] == "/custom/pi")
        #expect(parsedPi.configurationRoots["PI_CODING_AGENT_SESSION_DIR"] == "/custom/pi-sessions")

        let piConflictData = makeProcArgs(
            executable: "/usr/local/bin/pi",
            argv: ["pi", "--session-dir", "/dir-a"],
            env: ["HOME=/Users/tester", "PI_CODING_AGENT_SESSION_DIR=/dir-b"]
        )
        #expect(throws: WorkspaceRecoveryError.self) {
            _ = try WorkspaceAgentProcessArguments.parse(piConflictData)
        }
    }

    // MARK: - Coordinator Races, Split Panes, External Rename, Settings & Zero Stage B (D1, D3, D4, D7)

    @MainActor
    @Test("Coordinator continuously follows titles, skips multi-agent splits & roles, locks external renames, and aborts all async-read races with zero writes")
    func coordinatorRacesSplitsAndContinuousFollowing() async throws {
        let serverID = "10:20"
        let sessionUUID = UUID()
        let windowUUID = UUID()
        let paneUUID = UUID()
        let shellPaneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let key = WorkspaceWindowKey(serverID: serverID, windowID: windowUUID)

        var enabled = true
        var panes: [PaneInfo] = [
            PaneInfo(
                paneId: "%1", target: "proj:0.0", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 0, command: "codex", currentPath: "/repo", width: 80, height: 24, isActive: true,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: identity
            ),
            // Split window with 1 Agent + 1 shell pane is still eligible!
            PaneInfo(
                paneId: "%2", target: "proj:0.1", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 1, command: "zsh", currentPath: "/repo", width: 80, height: 24, isActive: false,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: shellPaneUUID)
            ),
        ]
        var detectedAgentPaneIDs: Set<String> = ["%1"]
        var currentRuntimeID = "rt-1"
        var currentConversationID = UUID().uuidString.lowercased()
        var manualRevision: UInt64 = 0
        let provider = ControlledTitleProvider(title: "Fix Login Flow")

        var appliedTitles: [String] = []
        var externalLocks = 0
        var stageBRenameCalls = 0

        let coordinator = AgentTabAutoTitleCoordinator(
            debounceDelay: .zero,
            followUpIntervals: [],
            isEnabled: { enabled },
            livePanes: { panes },
            readFreshPanes: { panes },
            detectFreshAgentPaneIDs: { detectedAgentPaneIDs },
            agentPaneCountInWindow: { windowPanes in windowPanes.count { detectedAgentPaneIDs.contains($0.paneId) } },
            currentAgentBinding: { paneID in
                guard paneID == "%1", detectedAgentPaneIDs.contains("%1"), let p = panes.first(where: { $0.paneId == "%1" }), let wid = p.workspaceIdentity else { return nil }
                let detected = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: ["100"], serverID: wid.serverID)
                return AgentProcessBinding(paneID: "%1", workspacePane: wid, detected: detected, runtimeID: { _ in currentRuntimeID })
            },
            verifiedConversationID: { _, _ in currentConversationID },
            liveProcessRuntimeID: { _ in currentRuntimeID },
            manualRenameRevision: { _ in manualRevision },
            titleProvider: { _ in provider },
            captureInvocation: { _, _ in AgentResumeInvocation(executable: "/codex", arguments: []) },
            applyAutoRename: { _, newTitle, expectedWindow, expectedAuto, expectedPaneCount, _ in
                guard panes.count == expectedPaneCount, panes[0].windowName == expectedWindow, panes[0].autoTitle == expectedAuto, !panes[0].hasManualTitle else {
                    return false
                }
                appliedTitles.append(newTitle)
                for i in panes.indices {
                    let p = panes[i]
                    panes[i] = PaneInfo(
                        paneId: p.paneId, target: p.target, sessionName: p.sessionName, windowIndex: p.windowIndex,
                        tmuxWindowId: p.tmuxWindowId, paneIndex: p.paneIndex, command: p.command, currentPath: p.currentPath,
                        width: p.width, height: p.height, isActive: p.isActive, windowName: newTitle,
                        isWindowActive: p.isWindowActive, hasManualTitle: false, autoTitle: newTitle,
                        workspaceIdentity: p.workspaceIdentity
                    )
                }
                return true
            },
            lockExternallyRenamed: { _, expectedAuto, _ in
                guard panes[0].autoTitle == expectedAuto, panes[0].windowName != expectedAuto else { return false }
                externalLocks += 1
                for i in panes.indices {
                    let p = panes[i]
                    panes[i] = PaneInfo(
                        paneId: p.paneId, target: p.target, sessionName: p.sessionName, windowIndex: p.windowIndex,
                        tmuxWindowId: p.tmuxWindowId, paneIndex: p.paneIndex, command: p.command, currentPath: p.currentPath,
                        width: p.width, height: p.height, isActive: p.isActive, windowName: p.windowName,
                        isWindowActive: p.isWindowActive, hasManualTitle: true, autoTitle: nil,
                        workspaceIdentity: p.workspaceIdentity
                    )
                }
                return true
            },
            onDidMutateTmux: { }
        )

        // 1. 1 Agent + 1 shell split updates from default "codex" -> "Fix Login Flow".
        #expect(await coordinator.syncWindowNow(key) == .applied("Fix Login Flow"))
        #expect(appliedTitles == ["Fix Login Flow"])
        #expect(stageBRenameCalls == 0)

        // 2. Continuous follow updates "Fix Login Flow" -> "Fix Login & OAuth".
        await provider.setTitle("Fix Login & OAuth")
        #expect(await coordinator.syncWindowNow(key) == .applied("Fix Login & OAuth"))
        #expect(appliedTitles == ["Fix Login Flow", "Fix Login & OAuth"])

        // 3. Adding a 2nd Agent in the split window skips auto-rename (0 writes).
        detectedAgentPaneIDs.insert("%2")
        await provider.setTitle("Should Not Write With Two Agents")
        #expect(await coordinator.syncWindowNow(key) == .ineligible)
        #expect(appliedTitles.count == 2)
        detectedAgentPaneIDs.remove("%2")

        // 4. Async-read races (D3/D7): each race mutates state mid-read -> zero writes!
        enum RaceKind: CaseIterable {
            case manualRename
            case sessionSwitch
            case processReplaced
            case splitPaneAdded
            case paneMovedWindow
            case settingsDisabled
        }

        for race in RaceKind.allCases {
            let writesBefore = appliedTitles.count
            let savedPanes = panes
            let savedRuntime = currentRuntimeID
            let savedConversation = currentConversationID
            let savedEnabled = enabled
            let savedRevision = manualRevision

            await provider.setTitle("Race Title \(race)")
            let entered = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let enteredReady = Task { @MainActor in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    entered.setValue(c)
                }
            }
            await provider.pauseNextRead {
                entered.value?.resume()
            }
            let syncTask = Task { @MainActor in
                await coordinator.syncWindowNow(key)
            }
            await enteredReady.value

            switch race {
            case .manualRename:
                manualRevision &+= 1
            case .sessionSwitch:
                currentConversationID = UUID().uuidString.lowercased()
            case .processReplaced:
                currentRuntimeID = "rt-replaced"
            case .splitPaneAdded:
                panes.append(PaneInfo(
                    paneId: "%3", target: "proj:0.2", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                    paneIndex: 2, command: "claude", currentPath: "/repo", width: 80, height: 24, isActive: false,
                    windowName: panes[0].windowName, isWindowActive: true, hasManualTitle: false, autoTitle: panes[0].autoTitle,
                    workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: UUID())
                ))
            case .paneMovedWindow:
                let otherWindowID = UUID()
                let moved = panes[0]
                panes[0] = PaneInfo(
                    paneId: moved.paneId, target: "proj:1.0", sessionName: moved.sessionName, windowIndex: 1, tmuxWindowId: "@9",
                    paneIndex: 0, command: moved.command, currentPath: moved.currentPath, width: moved.width, height: moved.height,
                    isActive: true, windowName: moved.windowName, isWindowActive: true, hasManualTitle: false, autoTitle: moved.autoTitle,
                    workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: otherWindowID, paneID: paneUUID)
                )
            case .settingsDisabled:
                enabled = false
            }

            await provider.resumeRead()
            let outcome = await syncTask.value
            #expect(outcome == .abortedAfterRead, "Expected abort for race \(race), got \(outcome)")
            #expect(appliedTitles.count == writesBefore, "Race \(race) must produce zero writes")

            // Restore baseline for next race check.
            panes = savedPanes
            currentRuntimeID = savedRuntime
            currentConversationID = savedConversation
            enabled = savedEnabled
            manualRevision = savedRevision
        }

        // 5. External rename back to default "codex" promotes @ctrlx-manual-title lock and never overwrites!
        for i in panes.indices {
            let p = panes[i]
            panes[i] = PaneInfo(
                paneId: p.paneId, target: p.target, sessionName: p.sessionName, windowIndex: p.windowIndex,
                tmuxWindowId: p.tmuxWindowId, paneIndex: p.paneIndex, command: p.command, currentPath: p.currentPath,
                width: p.width, height: p.height, isActive: p.isActive, windowName: "codex",
                isWindowActive: p.isWindowActive, hasManualTitle: false, autoTitle: "Fix Login & OAuth",
                workspaceIdentity: p.workspaceIdentity
            )
        }
        await provider.setTitle("Should Never Overwrite External Rename")
        #expect(await coordinator.syncWindowNow(key) == .lockedExternalRename)
        #expect(externalLocks == 1)
        #expect(panes[0].hasManualTitle == true)
        #expect(panes[0].autoTitle == nil)
        #expect(panes[0].windowName == "codex")
        #expect(await coordinator.syncWindowNow(key) == .ineligible)
        #expect(appliedTitles.count == 2)
        stageBRenameCalls += 0 // Keep immutable verification explicit.
    }

    @MainActor
    @Test("Settings toggle persists, defaults to true, is searchable, and PluginEventDispatcher routes advisory sessionTitleChanged cleanly")
    func settingsAndAdvisoryDispatcher() async {
        let store = PreferencesService.inMemory()
        withDependencies {
            $0[PreferencesService.self] = store
            $0[LoginItemService.self] = .previewValue
        } operation: {
            let settings = AppSettings()
            #expect(settings.autoSyncAgentSessionTitle == true)
            settings.autoSyncAgentSessionTitle = false
            let reloaded = AppSettings()
            #expect(reloaded.autoSyncAgentSessionTitle == false)
        }

        #expect(SettingsSearchItem.matching("auto-sync tab titles").contains { $0.section == .behavior })
        #expect(SettingsSearchItem.matching("自动 标题 会话").contains { $0.section == .behavior })

        let stateCount = LockIsolated(0)
        let notifCount = LockIsolated(0)
        let withCurrentCount = LockIsolated(0)
        let titleChangedPanes = LockIsolated<[String]>([])
        let dispatcher = PluginEventDispatcher(
            onState: { _, _, _, _, _, _ in stateCount.withValue { $0 += 1 } },
            onNotification: { _, _, _, _ in notifCount.withValue { $0 += 1 } },
            onSessionTitleChanged: { event, _ in
                if let pane = event.tmuxPane {
                    titleChangedPanes.withValue { $0.append(pane) }
                }
            },
            withCurrentEvent: { _, _, _, op in
                withCurrentCount.withValue { $0 += 1 }
                await op()
                return true
            }
        )
        let advisory = PluginEvent(pluginID: "opencode", sessionID: "ses_1", tmuxPane: "%5", sessionTitleChanged: true)
        await dispatcher.dispatch(advisory)
        #expect(titleChangedPanes.value == ["%5"])
        #expect(stateCount.value == 0)
        #expect(notifCount.value == 0)
        #expect(withCurrentCount.value == 0)
    }

    // MARK: - Archived Agents Ownership & Duplicate Merge (D6)

    @MainActor
    @Test("ArchivedAgentRecord preserves autoFollowTitle through capture, duplicate upsert merge, and restore origin resolution")
    func archivedAgentTitleOwnershipRoundTrip() throws {
        let roomID = UUID()
        let sid = UUID().uuidString.lowercased()
        let descriptor = AgentResumeDescriptor(
            pluginID: "codex", sessionID: sid, projectPath: "/repo",
            configurationRoot: "/tmp/codex", usesDefaultConfiguration: false,
            executable: "/codex", cliVersion: "0.175.1", arguments: []
        )

        let autoSummary = ArchivedAgentTabSummary(
            id: UUID(), roomID: roomID, roomName: "proj", pluginID: "codex",
            sessionID: sid, title: "Fix OAuth", projectPath: "/repo",
            archivedAt: Date(timeIntervalSince1970: 100), lastActiveAt: Date(timeIntervalSince1970: 100),
            canResume: true, canFork: true
        )
        let manualSummary = ArchivedAgentTabSummary(
            id: UUID(), roomID: roomID, roomName: "proj", pluginID: "codex",
            sessionID: sid, title: "My Pinned Name", projectPath: "/repo",
            archivedAt: Date(timeIntervalSince1970: 200), lastActiveAt: Date(timeIntervalSince1970: 200),
            canResume: true, canFork: true
        )

        // Restore title origins for known auto, known manual, and legacy nil records.
        #expect(AgentTabAutoTitle.restoreTitleOrigin(windowTitle: "Fix OAuth", sourceTitle: "Fix OAuth", autoFollowTitle: true, isFork: false) == .automaticFollowing)
        #expect(AgentTabAutoTitle.restoreTitleOrigin(windowTitle: "codex", sourceTitle: "codex", autoFollowTitle: true, isFork: false) == .automaticDefault)
        #expect(AgentTabAutoTitle.restoreTitleOrigin(windowTitle: "Fix OAuth fork", sourceTitle: "Fix OAuth", autoFollowTitle: true, isFork: true) == .automaticFollowing)
        #expect(AgentTabAutoTitle.restoreTitleOrigin(windowTitle: "codex", sourceTitle: "codex", autoFollowTitle: false, isFork: false) == .explicitManual)
        #expect(AgentTabAutoTitle.restoreTitleOrigin(windowTitle: "Legacy Custom", sourceTitle: "Legacy Custom", autoFollowTitle: nil, isFork: false) == .explicitManual)
        #expect(AgentTabAutoTitle.restoreTitleOrigin(windowTitle: "codex", sourceTitle: "codex", autoFollowTitle: nil, isFork: false) == .automaticDefault)

        // Duplicate merge preserves newer autoFollowTitle across ArchivedAgentStore disk persistence.
        let storedData = LockIsolated<Data?>(nil)
        try withDependencies {
            $0.date.now = Date(timeIntervalSince1970: 300)
            $0[ArchivedAgentStorageClient.self] = ArchivedAgentStorageClient(
                load: { storedData.value },
                save: { storedData.setValue($0) }
            )
        } operation: {
            let store = ArchivedAgentStore()
            let tx1 = try store.stagePendingArchive(
                targetKind: "window", targetPaneIDs: [UUID()], serverID: "1:1",
                records: [ArchivedAgentRecord(summary: autoSummary, descriptor: descriptor, autoFollowTitle: true)]
            )
            try store.commitPendingArchive(transactionID: tx1)
            #expect(store.allRecords().first?.autoFollowTitle == true)

            // Re-archiving the same session after manual rename replaces with autoFollowTitle = false.
            let tx2 = try store.stagePendingArchive(
                targetKind: "window", targetPaneIDs: [UUID()], serverID: "1:1",
                records: [ArchivedAgentRecord(summary: manualSummary, descriptor: descriptor, autoFollowTitle: false)]
            )
            try store.commitPendingArchive(transactionID: tx2)
            #expect(store.allRecords().count == 1)
            #expect(store.allRecords().first?.autoFollowTitle == false)
            #expect(store.allRecords().first?.summary.title == "My Pinned Name")

            // Reload from persisted JSON verifies Codable round-trip.
            let reloaded = ArchivedAgentStore()
            #expect(reloaded.allRecords().first?.autoFollowTitle == false)
        }
    }

    // MARK: - Isolated Real Tmux Integration Tests (D1, D2, D6, D7)

    @MainActor
    private func withIsolatedTmux(
        _ body: @MainActor (TmuxService, WorkspaceTmuxRecovery, @Sendable ([String]) async throws -> ProcessResult, URL) async throws -> Void
    ) async throws {
        guard let tmuxPath = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            Issue.record("tmux executable not found for isolated integration tests")
            return
        }
        // Keep Unix socket path short (< 104 bytes on macOS sun_path limit).
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("cx-at-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socketPath = dir.appendingPathComponent("t.sock").path
        let run: @Sendable ([String]) async throws -> ProcessResult = { args in
            try await ProcessRunner.liveValue.run(tmuxPath, ["-S", socketPath, "-f", "/dev/null"] + args, [:], 10)
        }
        defer {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tmuxPath)
            p.arguments = ["-S", socketPath, "kill-server"]
            try? p.run()
            p.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }

        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[PreferencesService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[ProcessRunner.self] = .liveValue
        } operation: {
            let tmux = TmuxService(tmuxPath: tmuxPath, socketPath: socketPath)
            let recovery = WorkspaceTmuxRecovery(run: run, shell: { ("exec /bin/sh", []) }, system: .liveValue)
            try await body(tmux, recovery, run, dir)
        }
    }

    @MainActor
    @Test("Real tmux: hand-typed codex vs auto codex, special chars, Stage A lock, external rename back to codex, Workspace Recovery round-trip & cross-room move")
    func realTmuxOwnershipSpecialCharsRecoveryAndMove() async throws {
        try await withIsolatedTmux { tmux, recovery, run, dir in
            // 1. Create room with default first window ("codex", .automaticDefault).
            let roomA = try await tmux.createSession(
                baseName: "roomA",
                width: 100,
                height: 30,
                workingDirectory: dir.path,
                firstWindowName: "codex",
                firstWindowTitleOrigin: .automaticDefault
            )
            // 2. Create hand-typed "codex" window (.explicitManual) in the same room.
            let manualCodexPaneID = try await tmux.newWindow(
                sessionName: roomA.sessionName,
                workingDirectory: dir.path,
                windowName: "codex",
                titleOrigin: .explicitManual
            )
            // 3. Create auto-eligible window for Workspace Recovery & move test.
            let specialPaneID = try await tmux.newWindow(
                sessionName: roomA.sessionName,
                workingDirectory: dir.path,
                windowName: "codex",
                titleOrigin: .automaticDefault
            )

            let initialPanes = await tmux.refreshPanes()
            let autoPane = try #require(initialPanes.first { $0.paneId == roomA.paneId })
            let manualCodexPane = try #require(initialPanes.first { $0.paneId == manualCodexPaneID })
            let specialPane = try #require(initialPanes.first { $0.paneId == specialPaneID })

            #expect(autoPane.windowName == "codex")
            #expect(autoPane.hasManualTitle == false)
            #expect(autoPane.autoTitle == nil)

            #expect(manualCodexPane.windowName == "codex")
            #expect(manualCodexPane.hasManualTitle == true)

            // Auto-rename MUST refuse hand-typed "codex".
            let manualIdentity = try #require(manualCodexPane.workspaceIdentity)
            let blockedManual = try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: manualCodexPane.paneId,
                name: "Should Not Apply",
                expectedWindowName: "codex",
                expectedAutoTitle: nil,
                expectedWorkspacePane: manualIdentity,
                expectedPaneCount: 1
            )
            #expect(blockedManual == false)

            // Auto-rename succeeds on system-default "codex" with #, commas, braces, quotes, leading -, Unicode.
            let trickyTitle = "-Fix #42, {a} 's' \"q\" 中文"
            let autoIdentity = try #require(autoPane.workspaceIdentity)
            let appliedTricky = try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: autoPane.paneId,
                name: trickyTitle,
                expectedWindowName: "codex",
                expectedAutoTitle: nil,
                expectedWorkspacePane: autoIdentity,
                expectedPaneCount: 1
            )
            #expect(appliedTricky == true)

            let afterTricky = await tmux.refreshPanes()
            let updatedAuto = try #require(afterTricky.first { $0.paneId == roomA.paneId })
            #expect(updatedAuto.windowName == trickyTitle)
            #expect(updatedAuto.autoTitle == trickyTitle)
            #expect(updatedAuto.hasManualTitle == false)

            // Continuous update from trickyTitle -> secondTitle succeeds when guard matches literal trickyTitle.
            let secondTitle = "Refine #99, {b} 'ok'"
            let appliedSecond = try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: updatedAuto.paneId,
                name: secondTitle,
                expectedWindowName: trickyTitle,
                expectedAutoTitle: trickyTitle,
                expectedWorkspacePane: autoIdentity,
                expectedPaneCount: 1
            )
            #expect(appliedSecond == true)

            // Direct external tmux rename back to "codex" -> lockExternallyRenamedWindow locks it permanently!
            let extResult = try await run(["rename-window", "-t", updatedAuto.stableWindowId, "--", "codex"])
            #expect(extResult.isSuccess)
            let afterExternal = await tmux.refreshPanes()
            let extPane = try #require(afterExternal.first { $0.paneId == roomA.paneId })
            #expect(extPane.windowName == "codex")
            #expect(extPane.autoTitle == secondTitle)
            #expect(AgentTabAutoTitle.evaluateOwnership(windowName: extPane.windowName, hasManualTitle: extPane.hasManualTitle, autoTitle: extPane.autoTitle) == .externallyRenamed)

            let locked = try await tmux.lockExternallyRenamedWindow(
                target: extPane.stableWindowId,
                expectedAutoTitle: secondTitle,
                expectedWorkspacePane: autoIdentity
            )
            #expect(locked == true)
            let afterLock = await tmux.refreshPanes()
            let lockedPane = try #require(afterLock.first { $0.paneId == roomA.paneId })
            #expect(lockedPane.hasManualTitle == true)
            #expect(lockedPane.autoTitle == nil)
            #expect(lockedPane.windowName == "codex")

            // Subsequent auto-rename is blocked by @ctrlx-manual-title = 1.
            let blockedAfterExt = try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: lockedPane.paneId,
                name: "Cannot Overwrite",
                expectedWindowName: "codex",
                expectedAutoTitle: nil,
                expectedWorkspacePane: autoIdentity,
                expectedPaneCount: 1
            )
            #expect(blockedAfterExt == false)

            // Stage A manual rename on specialPane sets @ctrlx-manual-title and clears @ctrlx-auto-title.
            let specialIdentity = try #require(specialPane.workspaceIdentity)
            #expect(try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: specialPane.paneId,
                name: "Auto #77",
                expectedWindowName: "codex",
                expectedAutoTitle: nil,
                expectedWorkspacePane: specialIdentity,
                expectedPaneCount: 1
            ) == true)

            // Move Auto #77 tab to a brand-new roomB via moveAgentTab and verify options survive!
            let refreshedBeforeMove = await tmux.refreshPanes()
            let moveSource = try #require(refreshedBeforeMove.first { $0.paneId == specialPaneID })
            let moveSourceIdentity = try #require(moveSource.workspaceIdentity)
            let roomBID = UUID()
            let roomB = ResourceRoom(id: roomBID, name: "roomB", directory: dir.path)
            try await tmux.moveAgentTab(
                MoveAgentTab(hostID: UUID(), paneID: moveSource.paneId, source: moveSourceIdentity, destination: .room(roomBID)),
                to: roomB,
                createSession: true,
                validate: {}
            )
            let afterMovePanes = await tmux.refreshPanes()
            let movedPane = try #require(afterMovePanes.first { $0.paneId == specialPaneID })
            #expect(movedPane.sessionName == "roomB")
            #expect(movedPane.windowName == "Auto #77")
            #expect(movedPane.autoTitle == "Auto #77")
            #expect(movedPane.hasManualTitle == false)

            // WorkspaceRecoverySnapshot.recordTabMove retains ownership metadata too.
            var snap = WorkspaceRecoverySnapshot(hostID: UUID(), bootID: "b1", serverID: movedPane.tmuxServerID, sessions: [])
            snap.recordTabMove(movedPane)
            let recordedWin = try #require(snap.sessions.first { $0.id == roomBID }?.windows.first)
            #expect(recordedWin.name == "Auto #77")
            #expect(recordedWin.autoTitle == "Auto #77")
            #expect(recordedWin.manualTitle == nil)

            // Manual Stage A rename on manualCodexPane with '#' title, link Auto #77 into roomA,
            // then full Workspace Recovery capture -> kill-server -> restore!
            try await tmux.renameWindow(target: manualCodexPane.stableWindowId, name: "Manual #101", expectedWorkspacePane: manualIdentity)
            let linkResult = try await run(["link-window", "-d", "-s", movedPane.stableWindowId, "-t", "\(roomA.sessionName):"])
            #expect(linkResult.isSuccess)
            let capturedBeforeKill = try await recovery.capture()
            let capRoomA = try #require(capturedBeforeKill.sessions.first { $0.name == "roomA" })
            let capRoomB = try #require(capturedBeforeKill.sessions.first { $0.name == "roomB" })
            #expect(capRoomA.windows.contains { $0.name == "Manual #101" && $0.manualTitle == true && $0.autoTitle == nil })
            #expect(capRoomA.windows.contains { $0.name == "Auto #77" && $0.manualTitle == nil && $0.autoTitle == "Auto #77" })
            #expect(capRoomB.windows.contains { $0.name == "Auto #77" && $0.manualTitle == nil && $0.autoTitle == "Auto #77" })

            // Kill tmux server and restore from snapshot!
            _ = try await run(["kill-server"])
            let restored = try await recovery.restore(capturedBeforeKill.sessions)
            #expect(restored.failures.isEmpty)

            let restoredRoutes = try await tmux.readWorkspacePanes()
            let restoredManual = try #require(restoredRoutes.first { $0.windowName == "Manual #101" })
            #expect(restoredManual.hasManualTitle == true)
            #expect(restoredManual.autoTitle == nil)

            let restoredAutoRoomA = try #require(restoredRoutes.first { $0.sessionName == "roomA" && $0.windowName == "Auto #77" })
            #expect(restoredAutoRoomA.hasManualTitle == false)
            #expect(restoredAutoRoomA.autoTitle == "Auto #77")

            let restoredAutoRoomB = try #require(restoredRoutes.first { $0.sessionName == "roomB" && $0.windowName == "Auto #77" })
            #expect(restoredAutoRoomB.hasManualTitle == false)
            #expect(restoredAutoRoomB.autoTitle == "Auto #77")
            #expect(restoredAutoRoomA.workspaceIdentity?.windowID == restoredAutoRoomB.workspaceIdentity?.windowID)
        }
    }

    @MainActor
    @Test("Auto-rename through AppCoordinator performs zero Stage B Agent rename calls while updating tmux")
    func autoRenameZeroStageBCalls() async throws {
        try await withIsolatedTmux { tmux, _, _, dir in
            let created = try await tmux.createSession(
                baseName: "stageb-check",
                width: 100,
                height: 30,
                workingDirectory: dir.path,
                firstWindowName: "codex",
                firstWindowTitleOrigin: .automaticDefault
            )
            let panes = await tmux.refreshPanes()
            let pane = try #require(panes.first { $0.paneId == created.paneId })
            let identity = try #require(pane.workspaceIdentity)
            let spyCore = SpyRenamingAndTitleCore(title: "Zero Stage B Title")
            let sid = UUID().uuidString.lowercased()

            let autoCoord = AgentTabAutoTitleCoordinator(
                debounceDelay: .zero,
                followUpIntervals: [],
                isEnabled: { true },
                livePanes: { tmux.panes },
                readFreshPanes: { try? await tmux.readWorkspacePanes() },
                agentPaneCountInWindow: { _ in 1 },
                currentAgentBinding: { id in
                    guard id == pane.paneId else { return nil }
                    let detected = TmuxService.DetectedAgentPane(path: dir.path, pluginID: "codex", processIDs: ["42"], serverID: identity.serverID)
                    return AgentProcessBinding(paneID: id, workspacePane: identity, detected: detected, runtimeID: { _ in "rt-42" })
                },
                verifiedConversationID: { _, _ in sid },
                liveProcessRuntimeID: { _ in "rt-42" },
                manualRenameRevision: { _ in 0 },
                titleProvider: { _ in spyCore },
                captureInvocation: { _, _ in AgentResumeInvocation(executable: "/codex", arguments: []) },
                applyAutoRename: { sourcePaneTarget, newTitle, expectedWindow, expectedAuto, expectedPaneCount, wid in
                    try await tmux.renameWindowForAutoTitle(
                        sourcePaneTarget: sourcePaneTarget,
                        name: newTitle,
                        expectedWindowName: expectedWindow,
                        expectedAutoTitle: expectedAuto,
                        expectedWorkspacePane: wid,
                        expectedPaneCount: expectedPaneCount
                    )
                },
                lockExternallyRenamed: { target, expectedAuto, wid in
                    try await tmux.lockExternallyRenamedWindow(
                        target: target,
                        expectedAutoTitle: expectedAuto,
                        expectedWorkspacePane: wid
                    )
                },
                onDidMutateTmux: { _ = await tmux.refreshPanes() }
            )

            let outcome = await autoCoord.syncWindowNow(.init(serverID: identity.serverID, windowID: identity.windowID))
            #expect(outcome == .applied("Zero Stage B Title"))
            #expect(await spyCore.stageBRenameCalls == 0)
            let updated = try #require(tmux.panes.first { $0.paneId == created.paneId })
            #expect(updated.windowName == "Zero Stage B Title")
            #expect(updated.autoTitle == "Zero Stage B Title")
            #expect(updated.hasManualTitle == false)
        }
    }

    // MARK: - Review Round 1 Regressions (R1, R2, R3, R4, R7, R8)

    @MainActor
    @Test("R1 & R4: CLI window.create, project.start (existing & new room), createLocalSessionExtended, and TmuxWindowCreation preserve explicit placeholder locks and unwrap wrapped/custom launches")
    func r1AndR4CreationRoutesAndUnwrapping() async throws {
        // Pure resolution unit assertions for R4 wrapped launches & custom executables.
        let codexBase = LaunchCommand(command: "/opt/homebrew/bin/codex", args: ["--model", "gpt-5"])
        let nativeWrapped = try CodexNativeChatLaunch.command(codexBase)
        let nativeResolved = AgentTabAutoTitle.resolvedInitialWindowTitle(explicitName: nil, launch: nativeWrapped)
        #expect(nativeResolved == .init(name: "codex", origin: .automaticDefault))

        let vaultWrappedNative = LaunchCommand(
            command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault",
            args: ["proxy", "--plugin", "codex", "--", nativeWrapped.command] + nativeWrapped.args
        )
        #expect(
            AgentTabAutoTitle.resolvedInitialWindowTitle(explicitName: nil, launch: vaultWrappedNative)
                == .init(name: "codex", origin: .automaticDefault)
        )

        let customBinaryLaunch = LaunchCommand(command: "/opt/bin/my-codex", args: [])
        let customVaultLaunch = LaunchCommand(
            command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault",
            args: ["proxy", "--plugin", "codex", "--", customBinaryLaunch.command]
        )
        #expect(
            AgentTabAutoTitle.resolvedInitialWindowTitle(explicitName: nil, launch: customVaultLaunch)
                == .init(name: "my-codex", origin: .automaticFollowing)
        )

        // Pre-upgrade legacy tabs named "python3" or "my-codex" without tags remain protected.
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "python3", hasManualTitle: false, autoTitle: nil) == .legacyCustomProtected)
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "my-codex", hasManualTitle: false, autoTitle: nil) == .legacyCustomProtected)
        // Newly created custom binary tab tagged via .automaticFollowing IS auto-eligible.
        #expect(AgentTabAutoTitle.evaluateOwnership(windowName: "my-codex", hasManualTitle: false, autoTitle: "my-codex") == .autoEligible)

        // Explicit placeholder names and worktrees lock even when identical to a default name.
        #expect(
            AgentTabAutoTitle.resolvedInitialWindowTitle(explicitName: "codex", launch: codexBase)
                == .init(name: "codex", origin: .explicitManual)
        )
        #expect(
            AgentTabAutoTitle.resolvedInitialWindowTitle(explicitName: nil, worktreeName: "codex", hasWorktree: true, launch: codexBase)
                == .init(name: "codex", origin: .explicitManual)
        )

        // Real CLI router + isolated tmux verification for R1 & R4.
        guard let tmuxPath = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            Issue.record("tmux executable not found")
            return
        }
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("cx-r1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socketPath = dir.appendingPathComponent("t.sock").path
        defer {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tmuxPath)
            p.arguments = ["-S", socketPath, "kill-server"]
            try? p.run()
            p.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }

        // Create a tiny git repo inside dir so worktree creation works in createLocalSessionExtended.
        let repoDir = dir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[TerminalNotificationService.self] = .previewValue
            $0[RoomDirectoryClient.self] = .liveValue
            $0[AgentForkWorktreeClient.self] = .liveValue
            $0[ProcessRunner.self] = .liveValue
        } operation: {
            for gitArgs in [
                ["init", "-b", "main"],
                ["config", "user.email", "test@ctrlx.local"],
                ["config", "user.name", "CtrlX Test"],
                ["commit", "--allow-empty", "-m", "init"],
            ] {
                let r = try await ProcessRunner.liveValue.run("/usr/bin/git", ["-C", repoDir.path] + gitArgs, [:], 10)
                #expect(r.isSuccess, "git \(gitArgs) failed: \(r.stderrString)")
            }
            let headResult = try await ProcessRunner.liveValue.run("/usr/bin/git", ["-C", repoDir.path, "rev-parse", "HEAD"], [:], 10)
            #expect(headResult.isSuccess)
            let headSHA = headResult.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            let settings = AppSettings()
            settings.tmuxPath = tmuxPath
            settings.tmuxSocket = socketPath
            let coordinator = AppCoordinator(settings: settings)
            let registry = PluginRegistry()
            let stubDir = dir.appendingPathComponent("plugin", isDirectory: true)
            try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
            try await registry.enable(
                "claude-code",
                host: MockPluginHost(),
                env: .init(
                    pluginRoot: stubDir,
                    stateDir: stubDir,
                    appVersion: "test",
                    settings: JSONEncoder().encode(ClaudeCodeSettings(commandPath: "/bin/sh", autoRun: true)),
                    marketplaceSource: stubDir
                )
            )
            coordinator.pluginRegistry = registry
            defer { Task { await registry.disable("claude-code") } }
            let shCore = StubLaunchPluginCore(launchCommand: LaunchCommand(command: "/bin/sh", args: ["-c", "sleep 30"]))

            // Create base room via tmux.
            let base = try await coordinator.tmuxService.createSession(
                baseName: "base-room", width: 100, height: 30, workingDirectory: repoDir.path
            )
            _ = await coordinator.tmuxService.refreshPanes()
            let router = coordinator.makeAPIRouter()

            // 1. CLI window.create WITH explicit --name codex -> manualLocked!
            let manualWinResp = await router.handleRequest(JSONRPCRequest(
                id: "w1", method: "window.create",
                params: ["session_id": .string(base.sessionName), "path": .string(repoDir.path), "name": .string("codex")]
            ))
            #expect(manualWinResp.ok == true, "w1 error: \(String(describing: manualWinResp.error))")

            // 2. CLI window.create WITHOUT --name -> autoEligible!
            let autoWinResp = await router.handleRequest(JSONRPCRequest(
                id: "w2", method: "window.create",
                params: ["session_id": .string(base.sessionName), "path": .string(repoDir.path)]
            ))
            #expect(autoWinResp.ok == true, "w2 error: \(String(describing: autoWinResp.error))")

            // 3. CLI project.start (existing room) WITH --name codex -> manualLocked!
            let startExistingManual = await router.handleRequest(JSONRPCRequest(
                id: "p1", method: "project.start",
                params: [
                    "path": .string(repoDir.path),
                    "plugin_id": .string("claude-code"),
                    "room": .string(base.sessionName),
                    "name": .string("codex"),
                ]
            ))
            #expect(startExistingManual.ok == true, "p1 error: \(String(describing: startExistingManual.error))")
            let startExistingManualPaneID = try #require(startExistingManual.result?["pane_id"]?.stringValue)

            // 4. CLI project.start (existing room) WITHOUT --name -> autoEligible!
            let startExistingAuto = await router.handleRequest(JSONRPCRequest(
                id: "p2", method: "project.start",
                params: [
                    "path": .string(repoDir.path),
                    "plugin_id": .string("claude-code"),
                    "room": .string(base.sessionName),
                ]
            ))
            #expect(startExistingAuto.ok == true, "p2 error: \(String(describing: startExistingAuto.error))")
            let startExistingAutoPaneID = try #require(startExistingAuto.result?["pane_id"]?.stringValue)

            // 5. CLI project.start (new room) WITH --name codex -> manualLocked!
            let startNewManual = await router.handleRequest(JSONRPCRequest(
                id: "p3", method: "project.start",
                params: [
                    "path": .string(repoDir.path),
                    "plugin_id": .string("claude-code"),
                    "name": .string("codex"),
                ]
            ))
            #expect(startNewManual.ok == true, "p3 error: \(String(describing: startNewManual.error))")
            let startNewManualRoom = try #require(startNewManual.result?["name"]?.stringValue)

            // 6. createLocalSessionExtended with worktree named "codex" -> manualLocked!
            let gate = AppCoordinator.RoomCreationGate()
            let wtOutcome = try await AppCoordinator.createLocalSessionExtended(
                params: [
                    "name": .string("wt-room"),
                    "path": .string(repoDir.path),
                    "plugin_id": .string("claude-code"),
                    "worktree": .object(["name": .string("codex"), "expected_head": .string(headSHA)]),
                ],
                tmux: coordinator.tmuxService,
                gate: gate,
                coreForPlugin: { _ in shCore }
            )

            // 7. TmuxWindowCreation with a custom executable path (/opt/bin/my-codex) -> .automaticFollowing!
            // Use /bin/sh symlinked as my-codex so tmux actually launches it cleanly.
            let customBin = dir.appendingPathComponent("my-codex")
            try FileManager.default.createSymbolicLink(atPath: customBin.path, withDestinationPath: "/bin/sh")
            let customPathCore = StubLaunchPluginCore(launchCommand: LaunchCommand(command: customBin.path, args: ["-c", "sleep 30"]))
            let customBinaryPaneID = try await TmuxWindowCreation.create(
                CreateTmuxWindow(sessionName: base.sessionName, workingDirectory: repoDir.path, pluginID: "claude-code"),
                core: customPathCore,
                tmux: coordinator.tmuxService
            )

            let panes = await coordinator.tmuxService.refreshPanes()

            let manualWinID = try #require(manualWinResp.result?["id"]?.stringValue)
            let autoWinID = try #require(autoWinResp.result?["id"]?.stringValue)
            let manualWinPane = try #require(panes.first { $0.windowId == manualWinID })
            let autoWinPane = try #require(panes.first { $0.windowId == autoWinID })
            #expect(manualWinPane.windowName == "codex")
            #expect(manualWinPane.hasManualTitle == true)
            #expect(autoWinPane.hasManualTitle == false)

            let existManualPane = try #require(panes.first { $0.paneId == startExistingManualPaneID })
            #expect(existManualPane.windowName == "codex")
            #expect(existManualPane.hasManualTitle == true)

            let existAutoPane = try #require(panes.first { $0.paneId == startExistingAutoPaneID })
            #expect(existAutoPane.windowName == "sh")
            #expect(existAutoPane.hasManualTitle == false)

            let newManualPane = try #require(panes.first { $0.sessionName == startNewManualRoom })
            #expect(newManualPane.windowName == "codex")
            #expect(newManualPane.hasManualTitle == true)

            let wtPane = try #require(panes.first { $0.paneId == wtOutcome.paneId })
            #expect(wtPane.windowName == "codex")
            #expect(wtPane.hasManualTitle == true)

            let customBinaryPane = try #require(panes.first { $0.paneId == customBinaryPaneID })
            #expect(customBinaryPane.windowName == "my-codex")
            #expect(customBinaryPane.autoTitle == "my-codex")
            #expect(customBinaryPane.hasManualTitle == false)
            #expect(
                AgentTabAutoTitle.evaluateOwnership(
                    windowName: customBinaryPane.windowName,
                    hasManualTitle: customBinaryPane.hasManualTitle,
                    autoTitle: customBinaryPane.autoTitle
                ) == .autoEligible
            )
            // Verify real auto-rename succeeds on the custom binary tab!
            let customIdentity = try #require(customBinaryPane.workspaceIdentity)
            #expect(try await coordinator.tmuxService.renameWindowForAutoTitle(
                sourcePaneTarget: customBinaryPane.paneId,
                name: "Custom Binary Synced",
                expectedWindowName: "my-codex",
                expectedAutoTitle: "my-codex",
                expectedWorkspacePane: customIdentity,
                expectedPaneCount: 1
            ) == true)
        }
    }

    @MainActor
    @Test("R2: verifiedAutoTitleConversationID rejects stale/mismatched non-native Codex writers and OpenCode mismatches while preserving valid live verification")
    func r2AuthoritativeLiveConversationVerification() async throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sidA = UUID().uuidString.lowercased()
        let sidB = UUID().uuidString.lowercased()
        let liveWriter = LockIsolated<String?>(sidB)
        let liveRuntime = LockIsolated<String?>("rt-1")
        let openCodeLive = LockIsolated<OpenCodeActiveSessionState>(.verified("ses_other"))

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in liveRuntime.value }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in liveWriter.value }
            $0[OpenCodeNativeControlClient.self].activeSession = { _, _, _ in openCodeLive.value }
        } operation: {
            let settings = AppSettings()
            let coordinator = AppCoordinator(settings: settings)

            // 1. Non-native Codex coldMismatch: cached claudeSessionID == sidA, live writer == sidB -> nil!
            let codexPane = PaneState(
                paneId: "%1", sessionName: "work", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "codex"),
                claudeSessionID: sidA,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([codexPane])
            let detectedCodex = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: ["100"], serverID: workspace.serverID)
            let codexBinding = try #require(AgentProcessBinding(paneID: "%1", workspacePane: workspace, detected: detectedCodex, runtimeID: { _ in "rt-1" }))

            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%1", binding: codexBinding) == nil)

            // 2. Non-native Codex with nil live writer -> nil (never falls back to cached sidA)!
            liveWriter.setValue(nil)
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%1", binding: codexBinding) == nil)

            // 3. Matching live writer sidA -> verified!
            liveWriter.setValue(sidA)
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%1", binding: codexBinding) == sidA)

            // 4. Mid-read /new switches live writer sidA -> sidB while cached claudeSessionID is still sidA -> coordinator aborts with 0 writes!
            let provider = ControlledTitleProvider(title: "Old Session Title")
            var writes = 0
            let paneInfo = PaneInfo(
                paneId: "%1", target: "work:0.0", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 0, command: "codex", currentPath: "/repo", width: 80, height: 24, isActive: true,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: workspace
            )
            let autoCoord = AgentTabAutoTitleCoordinator(
                debounceDelay: .zero,
                followUpIntervals: [],
                isEnabled: { true },
                livePanes: { [paneInfo] },
                readFreshPanes: { [paneInfo] },
                detectFreshAgentPaneIDs: { ["%1"] },
                agentPaneCountInWindow: { _ in 1 },
                currentAgentBinding: { _ in codexBinding },
                verifiedConversationID: { paneID, binding in
                    await coordinator.verifiedAutoTitleConversationID(forPane: paneID, binding: binding)
                },
                liveProcessRuntimeID: { _ in liveRuntime.value },
                manualRenameRevision: { _ in 0 },
                titleProvider: { _ in provider },
                captureInvocation: { _, _ in AgentResumeInvocation(executable: "/codex", arguments: []) },
                applyAutoRename: { _, _, _, _, _, _ in
                    writes += 1
                    return true
                },
                lockExternallyRenamed: { _, _, _ in false }
            )

            let entered = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let enteredReady = Task { @MainActor in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in entered.setValue(c) }
            }
            await provider.pauseNextRead { entered.value?.resume() }
            let syncTask = Task { @MainActor in
                await autoCoord.syncWindowNow(.init(serverID: workspace.serverID, windowID: workspace.windowID))
            }
            await enteredReady.value
            // Simulate /new switching rollout writer during async title read.
            liveWriter.setValue(sidB)
            await provider.resumeRead()
            #expect(await syncTask.value == .abortedAfterRead)
            #expect(writes == 0)

            // 5. OpenCode live control socket mismatch and .unknown fail closed; matching .verified succeeds.
            let ocPane = PaneState(
                paneId: "%2", sessionName: "work", tmuxWindowId: "@2", currentPath: "/repo",
                agentSession: .init(paneId: "%2", pluginID: "opencode"),
                claudeSessionID: "ses_cached123",
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([ocPane])
            let detectedOC = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "opencode", processIDs: ["200"], serverID: workspace.serverID)
            let ocBinding = try #require(AgentProcessBinding(paneID: "%2", workspacePane: workspace, detected: detectedOC, runtimeID: { _ in "rt-oc" }))

            openCodeLive.setValue(.verified("ses_other999"))
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%2", binding: ocBinding) == nil)
            openCodeLive.setValue(.unknown)
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%2", binding: ocBinding) == nil)
            openCodeLive.setValue(.verified("ses_cached123"))
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%2", binding: ocBinding) == "ses_cached123")
        }
    }

    @MainActor
    @Test("R2 (Round 2): Antigravity verifies live presence-locked session before and after async read and aborts same-PID session switches with zero writes")
    func r2AntigravityLiveSessionVerification() async throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sidA = UUID().uuidString.lowercased()
        let sidB = UUID().uuidString.lowercased()
        let agyLiveSession = LockIsolated<String?>(sidB)
        let liveRuntime = LockIsolated<String?>("rt-agy-1")

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in liveRuntime.value }
            $0[AntigravityProcessSessionClient.self].sessionID = { _, _ in agyLiveSession.value }
        } operation: {
            let settings = AppSettings()
            let coordinator = AppCoordinator(settings: settings)
            let agyPane = PaneState(
                paneId: "%3", sessionName: "work", tmuxWindowId: "@3", currentPath: "/repo",
                agentSession: .init(paneId: "%3", pluginID: "antigravity"),
                claudeSessionID: sidA,
                workspaceIdentity: workspace
            )
            coordinator.windowManager.setPaneStatesForPreview([agyPane])
            let detectedAgy = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "antigravity", processIDs: ["300"], serverID: workspace.serverID)
            let agyBinding = try #require(AgentProcessBinding(paneID: "%3", workspacePane: workspace, detected: detectedAgy, runtimeID: { _ in "rt-agy-1" }))

            // 1. Cached claudeSessionID == sidA while live presence lock switched to sidB (same PID/runtime) -> nil!
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%3", binding: agyBinding) == nil)

            // 2. Missing live presence lock (nil) -> fail closed, never fall back to cached sidA!
            agyLiveSession.setValue(nil)
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%3", binding: agyBinding) == nil)

            // 3. Matching live presence lock sidA -> verified!
            agyLiveSession.setValue(sidA)
            #expect(await coordinator.verifiedAutoTitleConversationID(forPane: "%3", binding: agyBinding) == sidA)

            // 4. Mid-read /new or /resume switches Antigravity presence lock sidA -> sidB (same PID/runtime, stale cache sidA) -> 0 writes!
            let provider = ControlledTitleProvider(title: "Old AGY Title")
            var writes = 0
            let paneInfo = PaneInfo(
                paneId: "%3", target: "work:0.0", sessionName: "work", windowIndex: 0, tmuxWindowId: "@3",
                paneIndex: 0, command: "agy", currentPath: "/repo", width: 80, height: 24, isActive: true,
                windowName: "agy", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: workspace
            )
            let autoCoord = AgentTabAutoTitleCoordinator(
                debounceDelay: .zero,
                followUpIntervals: [],
                isEnabled: { true },
                livePanes: { [paneInfo] },
                readFreshPanes: { [paneInfo] },
                detectFreshAgentPaneIDs: { ["%3"] },
                agentPaneCountInWindow: { _ in 1 },
                currentAgentBinding: { _ in agyBinding },
                verifiedConversationID: { paneID, binding in
                    await coordinator.verifiedAutoTitleConversationID(forPane: paneID, binding: binding)
                },
                liveProcessRuntimeID: { _ in liveRuntime.value },
                manualRenameRevision: { _ in 0 },
                titleProvider: { _ in provider },
                captureInvocation: { _, _ in AgentResumeInvocation(executable: "/agy", arguments: []) },
                applyAutoRename: { _, _, _, _, _, _ in
                    writes += 1
                    return true
                },
                lockExternallyRenamed: { _, _, _ in false }
            )

            let entered = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let enteredReady = Task { @MainActor in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in entered.setValue(c) }
            }
            await provider.pauseNextRead { entered.value?.resume() }
            let syncTask = Task { @MainActor in
                await autoCoord.syncWindowNow(.init(serverID: workspace.serverID, windowID: workspace.windowID))
            }
            await enteredReady.value
            agyLiveSession.setValue(sidB)
            await provider.resumeRead()
            #expect(await syncTask.value == .abortedAfterRead)
            #expect(writes == 0)

            // 5. Preserved normal Antigravity sync when live presence lock stays sidA.
            agyLiveSession.setValue(sidA)
            await provider.setTitle("Live AGY Title")
            #expect(await autoCoord.syncWindowNow(.init(serverID: workspace.serverID, windowID: workspace.windowID)) == .applied("Live AGY Title"))
            #expect(writes == 1)
        }
    }

    @MainActor
    @Test("R3: Fails closed when readFreshPanes is nil, aborts when a 2nd Agent starts in an existing shell split, and atomic pane+window tmux guard rejects broken-out Agent pane")
    func r3FailClosedFreshPanesSplitAgentAndAtomicPaneGuard() async throws {
        let serverID = "10:20"
        let sessionUUID = UUID()
        let windowUUID = UUID()
        let paneUUID = UUID()
        let shellPaneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let key = WorkspaceWindowKey(serverID: serverID, windowID: windowUUID)

        let panes: [PaneInfo] = [
            PaneInfo(
                paneId: "%1", target: "proj:0.0", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 0, command: "codex", currentPath: "/repo", width: 80, height: 24, isActive: true,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: identity
            ),
            PaneInfo(
                paneId: "%2", target: "proj:0.1", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 1, command: "zsh", currentPath: "/repo", width: 80, height: 24, isActive: false,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: shellPaneUUID)
            ),
        ]

        var freshPanesResult: [PaneInfo]?
        var freshDetectedAgents: Set<String>? = ["%1"]
        var writes = 0
        let sid = UUID().uuidString.lowercased()
        let provider = ControlledTitleProvider(title: "Split Guard Title")

        let coordinator = AgentTabAutoTitleCoordinator(
            debounceDelay: .zero,
            followUpIntervals: [],
            isEnabled: { true },
            livePanes: { panes },
            readFreshPanes: { freshPanesResult },
            detectFreshAgentPaneIDs: { freshDetectedAgents },
            // Stale reconciliation cache still thinks only 1 Agent exists in the window!
            agentPaneCountInWindow: { _ in 1 },
            currentAgentBinding: { paneID in
                guard paneID == "%1" else { return nil }
                let detected = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: ["100"], serverID: serverID)
                return AgentProcessBinding(paneID: "%1", workspacePane: identity, detected: detected, runtimeID: { _ in "rt-1" })
            },
            verifiedConversationID: { _, _ in sid },
            liveProcessRuntimeID: { _ in "rt-1" },
            manualRenameRevision: { _ in 0 },
            titleProvider: { _ in provider },
            captureInvocation: { _, _ in AgentResumeInvocation(executable: "/codex", arguments: []) },
            applyAutoRename: { _, _, _, _, _, _ in
                writes += 1
                return true
            },
            lockExternallyRenamed: { _, _, _ in false }
        )

        // 1. readFreshPanes() == nil must fail closed (never fall back to cached livePanes).
        #expect(await coordinator.syncWindowNow(key) == .abortedAfterRead)
        #expect(writes == 0)

        // 2. 2nd Agent starts in existing shell pane %2 mid-read while cached count still says 1 -> fresh scan aborts!
        freshPanesResult = panes
        freshDetectedAgents = ["%1", "%2"]
        #expect(await coordinator.syncWindowNow(key) == .abortedAfterRead)
        #expect(writes == 0)

        // 3. Fresh agent scan returning nil on multi-pane window fails closed!
        freshDetectedAgents = nil
        #expect(await coordinator.syncWindowNow(key) == .abortedAfterRead)
        #expect(writes == 0)

        // 4. Fresh agent scan confirming only %1 succeeds.
        freshDetectedAgents = ["%1"]
        #expect(await coordinator.syncWindowNow(key) == .applied("Split Guard Title"))
        #expect(writes == 1)

        // 5. Real isolated tmux: break-pane moves %1 out of the original window -> atomic pane+window guard rejects with 0 writes to EITHER window!
        try await withIsolatedTmux { tmux, _, run, dir in
            let created = try await tmux.createSession(
                baseName: "r3-guard", width: 100, height: 30, workingDirectory: dir.path,
                firstWindowName: "codex", firstWindowTitleOrigin: .automaticDefault
            )
            // Split a second shell pane in the same window so original window stays alive after break-pane.
            let splitRes = try await run(["split-window", "-d", "-t", created.paneId])
            #expect(splitRes.isSuccess)
            let before = await tmux.refreshPanes()
            let sourcePane = try #require(before.first { $0.paneId == created.paneId })
            let sourceIdentity = try #require(sourcePane.workspaceIdentity)

            // Expected pane count mismatch rejects atomically (window currently has 2 panes, guard expects 1).
            #expect(try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: sourcePane.paneId,
                name: "Wrong Pane Count",
                expectedWindowName: "codex",
                expectedAutoTitle: nil,
                expectedWorkspacePane: sourceIdentity,
                expectedPaneCount: 1
            ) == false)

            // Break sourcePane out to a brand-new window, leaving original window named "codex".
            let breakRes = try await run(["break-pane", "-d", "-s", sourcePane.paneId, "-n", "moved-win"])
            #expect(breakRes.isSuccess)

            let appliedAfterBreak = try await tmux.renameWindowForAutoTitle(
                sourcePaneTarget: sourcePane.paneId,
                name: "Stale Window Title",
                expectedWindowName: "codex",
                expectedAutoTitle: nil,
                expectedWorkspacePane: sourceIdentity,
                expectedPaneCount: 2
            )
            #expect(appliedAfterBreak == false)

            let after = await tmux.refreshPanes()
            #expect(after.allSatisfy { $0.windowName != "Stale Window Title" })
        }
    }

    @MainActor
    @Test("R3 (Round 2): Aborts with zero writes when a 2nd Agent starts in an existing shell split while awaiting the second verifiedConversationID or detectFreshAgentPaneIDs")
    func r3SecondAgentStartedDuringSecondVerifiedConversationCheck() async throws {
        let serverID = "10:20"
        let sessionUUID = UUID()
        let windowUUID = UUID()
        let paneUUID = UUID()
        let shellPaneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let key = WorkspaceWindowKey(serverID: serverID, windowID: windowUUID)

        let panes: [PaneInfo] = [
            PaneInfo(
                paneId: "%1", target: "proj:0.0", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 0, command: "codex", currentPath: "/repo", width: 80, height: 24, isActive: true,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: identity
            ),
            PaneInfo(
                paneId: "%2", target: "proj:0.1", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                paneIndex: 1, command: "zsh", currentPath: "/repo", width: 80, height: 24, isActive: false,
                windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: shellPaneUUID)
            ),
        ]

        let sid = UUID().uuidString.lowercased()
        let provider = ControlledTitleProvider(title: "Late Split Race Title")
        let freshDetectedAgents = LockIsolated<Set<String>>(["%1"])
        let cachedAgentCount = LockIsolated<Int>(1)
        let verifyCallCount = LockIsolated<Int>(0)
        let pauseOnSecondVerify = LockIsolated<Bool>(true)
        let verifyBarrier = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let (verifyEnteredStream, verifyEnteredCont) = AsyncStream<Void>.makeStream()
        let pauseOnDetect = LockIsolated<Bool>(false)
        let detectBarrier = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let (detectEnteredStream, detectEnteredCont) = AsyncStream<Void>.makeStream()
        let writes = LockIsolated<Int>(0)

        let coordinator = AgentTabAutoTitleCoordinator(
            debounceDelay: .zero,
            followUpIntervals: [],
            isEnabled: { true },
            livePanes: { panes },
            readFreshPanes: { panes },
            detectFreshAgentPaneIDs: {
                if pauseOnDetect.value {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        detectBarrier.setValue(c)
                        detectEnteredCont.yield()
                    }
                }
                return freshDetectedAgents.value
            },
            agentPaneCountInWindow: { _ in cachedAgentCount.value },
            currentAgentBinding: { paneID in
                guard paneID == "%1" else { return nil }
                let detected = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: ["100"], serverID: serverID)
                return AgentProcessBinding(paneID: "%1", workspacePane: identity, detected: detected, runtimeID: { _ in "rt-1" })
            },
            verifiedConversationID: { _, _ in
                let call = verifyCallCount.withValue { count -> Int in
                    count += 1
                    return count
                }
                if call == 2, pauseOnSecondVerify.value {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        verifyBarrier.setValue(c)
                        verifyEnteredCont.yield()
                    }
                }
                return sid
            },
            liveProcessRuntimeID: { _ in "rt-1" },
            manualRenameRevision: { _ in 0 },
            titleProvider: { _ in provider },
            captureInvocation: { _, _ in AgentResumeInvocation(executable: "/codex", arguments: []) },
            applyAutoRename: { _, _, _, _, _, _ in
                writes.withValue { $0 += 1 }
                return true
            },
            lockExternallyRenamed: { _, _, _ in false }
        )

        var verifyEnteredIter = verifyEnteredStream.makeAsyncIterator()
        var detectEnteredIter = detectEnteredStream.makeAsyncIterator()

        // Case A: While suspended in the 2nd verifiedConversationID, a 2nd Agent starts in %2 (even before cached count updates).
        let taskA = Task { @MainActor in
            await coordinator.syncWindowNow(key)
        }
        _ = await verifyEnteredIter.next()
        freshDetectedAgents.setValue(["%1", "%2"])
        verifyBarrier.value?.resume()
        verifyBarrier.setValue(nil)
        #expect(await taskA.value == .abortedAfterRead)
        #expect(writes.value == 0)

        // Case B: While suspended in detectFreshAgentPaneIDs, cached reconciliation records a 2nd Agent -> final synchronous guard aborts!
        freshDetectedAgents.setValue(["%1"])
        cachedAgentCount.setValue(1)
        verifyCallCount.setValue(0)
        pauseOnSecondVerify.setValue(false)
        pauseOnDetect.setValue(true)
        let taskB = Task { @MainActor in
            await coordinator.syncWindowNow(key)
        }
        _ = await detectEnteredIter.next()
        cachedAgentCount.setValue(2)
        detectBarrier.value?.resume()
        detectBarrier.setValue(nil)
        #expect(await taskB.value == .abortedAfterRead)
        #expect(writes.value == 0)

        // Case C: Preserved normal 1 Agent + 1 Shell split succeeds when no 2nd Agent starts.
        freshDetectedAgents.setValue(["%1"])
        cachedAgentCount.setValue(1)
        verifyCallCount.setValue(0)
        pauseOnDetect.setValue(false)
        #expect(await coordinator.syncWindowNow(key) == .applied("Late Split Race Title"))
        #expect(writes.value == 1)
    }

    @MainActor
    @Test("R2 (Round 3): Aborts with zero writes when same-PID session switches while awaiting multi-pane detectFreshAgentPaneIDs")
    func r2SessionSwitchDuringMultiPaneDetectScanAborts() async throws {
        let serverID = "10:20"
        let sessionUUID = UUID()
        let windowUUID = UUID()
        let paneUUID = UUID()
        let shellPaneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let key = WorkspaceWindowKey(serverID: serverID, windowID: windowUUID)

        let sidA = UUID().uuidString.lowercased()
        let sidB = UUID().uuidString.lowercased()
        let liveWriter = LockIsolated<String?>(sidA)
        let liveRuntime = LockIsolated<String?>("rt-split-1")

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in liveRuntime.value }
            $0[AgentSessionIdentityClient.self].codexSessionID = { _, _ in liveWriter.value }
        } operation: {
            let appCoordinator = AppCoordinator(settings: AppSettings())
            let initialPaneState = PaneState(
                paneId: "%1", sessionName: "proj", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "codex"),
                claudeSessionID: sidA,
                workspaceIdentity: identity
            )
            appCoordinator.windowManager.setPaneStatesForPreview([initialPaneState])
            let detected = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "codex", processIDs: ["100"], serverID: serverID)
            let binding = try #require(AgentProcessBinding(paneID: "%1", workspacePane: identity, detected: detected, runtimeID: { _ in "rt-split-1" }))

            let panes: [PaneInfo] = [
                PaneInfo(
                    paneId: "%1", target: "proj:0.0", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                    paneIndex: 0, command: "codex", currentPath: "/repo", width: 80, height: 24, isActive: true,
                    windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                    workspaceIdentity: identity
                ),
                PaneInfo(
                    paneId: "%2", target: "proj:0.1", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                    paneIndex: 1, command: "zsh", currentPath: "/repo", width: 80, height: 24, isActive: false,
                    windowName: "codex", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                    workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: shellPaneUUID)
                ),
            ]

            let provider = ControlledTitleProvider(title: "Session A Stale Title")
            let pauseDetect = LockIsolated<Bool>(true)
            let detectBarrier = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let (detectEnteredStream, detectEnteredCont) = AsyncStream<Void>.makeStream()
            let writes = LockIsolated<Int>(0)

            let coordinator = AgentTabAutoTitleCoordinator(
                debounceDelay: .zero,
                followUpIntervals: [],
                isEnabled: { true },
                livePanes: { panes },
                readFreshPanes: { panes },
                detectFreshAgentPaneIDs: {
                    if pauseDetect.value {
                        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                            detectBarrier.setValue(c)
                            detectEnteredCont.yield()
                        }
                    }
                    return ["%1"]
                },
                agentPaneCountInWindow: { _ in 1 },
                currentAgentBinding: { paneID in paneID == "%1" ? binding : nil },
                verifiedConversationID: { paneID, b in
                    await appCoordinator.verifiedAutoTitleConversationID(forPane: paneID, binding: b)
                },
                currentSyncConversationMatches: { paneID, b, expectedID in
                    appCoordinator.matchesCurrentSyncAutoTitleConversationID(
                        forPane: paneID,
                        binding: b,
                        expectedConversationID: expectedID
                    )
                },
                liveProcessRuntimeID: { _ in liveRuntime.value },
                manualRenameRevision: { _ in 0 },
                titleProvider: { _ in provider },
                captureInvocation: { _, _ in AgentResumeInvocation(executable: "/codex", arguments: []) },
                applyAutoRename: { _, _, _, _, _, _ in
                    writes.withValue { $0 += 1 }
                    return true
                },
                lockExternallyRenamed: { _, _, _ in false }
            )

            var detectIter = detectEnteredStream.makeAsyncIterator()
            let syncTask = Task { @MainActor in
                await coordinator.syncWindowNow(key)
            }
            _ = await detectIter.next()

            // While suspended in detectFreshAgentPaneIDs, Host observes same-PID /new switch to sidB!
            let switchedPaneState = PaneState(
                paneId: "%1", sessionName: "proj", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "codex"),
                claudeSessionID: sidB,
                workspaceIdentity: identity
            )
            appCoordinator.windowManager.setPaneStatesForPreview([switchedPaneState])
            liveWriter.setValue(sidB)

            detectBarrier.value?.resume()
            detectBarrier.setValue(nil)

            #expect(await syncTask.value == .abortedAfterRead)
            #expect(writes.value == 0)

            // Preserved normal path: when session stays sidB throughout, split window updates cleanly.
            pauseDetect.setValue(false)
            await provider.setTitle("Session B Fresh Title")
            #expect(await coordinator.syncWindowNow(key) == .applied("Session B Fresh Title"))
            #expect(writes.value == 1)
        }
    }

    @MainActor
    @Test("R2 (Round 4): Antigravity clearing session identity to nil during multi-pane scan aborts with zero writes and recovers cleanly; OpenCode launch-snapshot mismatch and fallback clear abort")
    func r2AntigravityInvalidatedToNilDuringScanAndOpenCodeSyncGuard() async throws {
        let serverID = "10:20"
        let sessionUUID = UUID()
        let windowUUID = UUID()
        let paneUUID = UUID()
        let shellPaneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: paneUUID)
        let key = WorkspaceWindowKey(serverID: serverID, windowID: windowUUID)

        let sidA = UUID().uuidString.lowercased()
        let sidB = UUID().uuidString.lowercased()
        let agyLiveSession = LockIsolated<String?>(sidA)
        let liveRuntime = LockIsolated<String?>("rt-agy-split")
        let ocLaunchState = LockIsolated<OpenCodeActiveSessionState>(.unavailable)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in liveRuntime.value }
            $0[AntigravityProcessSessionClient.self].sessionID = { _, _ in agyLiveSession.value }
            $0[OpenCodeNativeControlClient.self].activeSessionAtLaunch = { _, _ in ocLaunchState.value }
        } operation: {
            let appCoordinator = AppCoordinator(settings: AppSettings())
            let initialAgyState = PaneState(
                paneId: "%1", sessionName: "proj", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "antigravity"),
                claudeSessionID: sidA,
                workspaceIdentity: identity
            )
            appCoordinator.windowManager.setPaneStatesForPreview([initialAgyState])
            let detectedAgy = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "antigravity", processIDs: ["300"], serverID: serverID)
            let agyBinding = try #require(AgentProcessBinding(paneID: "%1", workspacePane: identity, detected: detectedAgy, runtimeID: { _ in "rt-agy-split" }))

            let panes: [PaneInfo] = [
                PaneInfo(
                    paneId: "%1", target: "proj:0.0", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                    paneIndex: 0, command: "agy", currentPath: "/repo", width: 80, height: 24, isActive: true,
                    windowName: "agy", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                    workspaceIdentity: identity
                ),
                PaneInfo(
                    paneId: "%2", target: "proj:0.1", sessionName: "proj", windowIndex: 0, tmuxWindowId: "@1",
                    paneIndex: 1, command: "zsh", currentPath: "/repo", width: 80, height: 24, isActive: false,
                    windowName: "agy", isWindowActive: true, hasManualTitle: false, autoTitle: nil,
                    workspaceIdentity: WorkspacePaneIdentity(serverID: serverID, sessionID: sessionUUID, windowID: windowUUID, paneID: shellPaneUUID)
                ),
            ]

            let provider = ControlledTitleProvider(title: "Stale AGY Session A")
            let pauseDetect = LockIsolated<Bool>(true)
            let detectBarrier = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let (detectEnteredStream, detectEnteredCont) = AsyncStream<Void>.makeStream()
            let writes = LockIsolated<Int>(0)

            let coordinator = AgentTabAutoTitleCoordinator(
                debounceDelay: .zero,
                followUpIntervals: [],
                isEnabled: { true },
                livePanes: { panes },
                readFreshPanes: { panes },
                detectFreshAgentPaneIDs: {
                    if pauseDetect.value {
                        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                            detectBarrier.setValue(c)
                            detectEnteredCont.yield()
                        }
                    }
                    return ["%1"]
                },
                agentPaneCountInWindow: { _ in 1 },
                currentAgentBinding: { paneID in paneID == "%1" ? agyBinding : nil },
                verifiedConversationID: { paneID, b in
                    await appCoordinator.verifiedAutoTitleConversationID(forPane: paneID, binding: b)
                },
                currentSyncConversationMatches: { paneID, b, expectedID in
                    appCoordinator.matchesCurrentSyncAutoTitleConversationID(
                        forPane: paneID,
                        binding: b,
                        expectedConversationID: expectedID
                    )
                },
                liveProcessRuntimeID: { _ in liveRuntime.value },
                manualRenameRevision: { _ in 0 },
                titleProvider: { _ in provider },
                captureInvocation: { _, _ in AgentResumeInvocation(executable: "/agy", arguments: []) },
                applyAutoRename: { _, _, _, _, _, _ in
                    writes.withValue { $0 += 1 }
                    return true
                },
                lockExternallyRenamed: { _, _, _ in false }
            )

            var detectIter = detectEnteredStream.makeAsyncIterator()
            let syncTask = Task { @MainActor in
                await coordinator.syncWindowNow(key)
            }
            _ = await detectIter.next()

            // Simulate /new invalidating Antigravity presence lock so Host clears claudeSessionID to nil
            // while retaining the exact same PID and runtime binding.
            let clearedAgyState = PaneState(
                paneId: "%1", sessionName: "proj", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "antigravity"),
                claudeSessionID: nil,
                workspaceIdentity: identity
            )
            appCoordinator.windowManager.setPaneStatesForPreview([clearedAgyState])
            agyLiveSession.setValue(nil)

            detectBarrier.value?.resume()
            detectBarrier.setValue(nil)

            #expect(await syncTask.value == .abortedAfterRead)
            #expect(writes.value == 0)

            // Once Antigravity recovers verified identity sidB, normal auto-title sync succeeds.
            pauseDetect.setValue(false)
            let recoveredAgyState = PaneState(
                paneId: "%1", sessionName: "proj", tmuxWindowId: "@1", currentPath: "/repo",
                agentSession: .init(paneId: "%1", pluginID: "antigravity"),
                claudeSessionID: sidB,
                workspaceIdentity: identity
            )
            appCoordinator.windowManager.setPaneStatesForPreview([recoveredAgyState])
            agyLiveSession.setValue(sidB)
            await provider.setTitle("Recovered AGY Session B")
            #expect(await coordinator.syncWindowNow(key) == .applied("Recovered AGY Session B"))
            #expect(writes.value == 1)

            // Sibling check: OpenCode sync guard rejects fallback claudeSessionID -> nil and launch snapshot mismatch/unknown.
            let ocStateValid = PaneState(
                paneId: "%4", sessionName: "proj", tmuxWindowId: "@4", currentPath: "/repo",
                agentSession: .init(paneId: "%4", pluginID: "opencode"),
                claudeSessionID: "ses_alpha",
                workspaceIdentity: identity
            )
            let detectedOC = TmuxService.DetectedAgentPane(path: "/repo", pluginID: "opencode", processIDs: ["400"], serverID: serverID)
            let ocBinding = try #require(AgentProcessBinding(paneID: "%4", workspacePane: identity, detected: detectedOC, runtimeID: { _ in "rt-oc-sync" }))

            appCoordinator.windowManager.setPaneStatesForPreview([ocStateValid])
            ocLaunchState.setValue(.unavailable)
            #expect(appCoordinator.matchesCurrentSyncAutoTitleConversationID(forPane: "%4", binding: ocBinding, expectedConversationID: "ses_alpha") == true)

            let ocStateCleared = PaneState(
                paneId: "%4", sessionName: "proj", tmuxWindowId: "@4", currentPath: "/repo",
                agentSession: .init(paneId: "%4", pluginID: "opencode"),
                claudeSessionID: nil,
                workspaceIdentity: identity
            )
            appCoordinator.windowManager.setPaneStatesForPreview([ocStateCleared])
            #expect(appCoordinator.matchesCurrentSyncAutoTitleConversationID(forPane: "%4", binding: ocBinding, expectedConversationID: "ses_alpha") == false)

            appCoordinator.windowManager.setPaneStatesForPreview([ocStateValid])
            ocLaunchState.setValue(.verified("ses_beta"))
            #expect(appCoordinator.matchesCurrentSyncAutoTitleConversationID(forPane: "%4", binding: ocBinding, expectedConversationID: "ses_alpha") == false)
            ocLaunchState.setValue(.unknown)
            #expect(appCoordinator.matchesCurrentSyncAutoTitleConversationID(forPane: "%4", binding: ocBinding, expectedConversationID: "ses_alpha") == false)
            ocLaunchState.setValue(.verified("ses_alpha"))
            #expect(appCoordinator.matchesCurrentSyncAutoTitleConversationID(forPane: "%4", binding: ocBinding, expectedConversationID: "ses_alpha") == true)
        }
    }

    @MainActor
    @Test("R7: PluginRegistry.callCore forwards arbitrary RPC methods to omp's underlying SidecarPluginCore")
    func r7PluginRegistryForwardsOmpSidecarRPC() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("omp-rpc-\(UUID().uuidString)", isDirectory: true)
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sidecarURL = binDir.appendingPathComponent("sidecar")
        let stubScript = """
        #!/usr/bin/env python3
        import json, sys

        def read_msg():
            header = b""
            while b"\\r\\n\\r\\n" not in header:
                ch = sys.stdin.buffer.read(1)
                if not ch:
                    return None
                header += ch
            length = 0
            for line in header.split(b"\\r\\n"):
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":", 1)[1].strip())
            body = sys.stdin.buffer.read(length) if length else b""
            return json.loads(body) if body else None

        def write_msg(msg):
            body = json.dumps(msg).encode("utf-8")
            sys.stdout.buffer.write(b"Content-Length: " + str(len(body)).encode() + b"\\r\\n\\r\\n" + body)
            sys.stdout.buffer.flush()

        while True:
            req = read_msg()
            if req is None:
                break
            rid = req.get("id")
            method = req.get("method")
            if method == "initialize":
                write_msg({"id": rid, "result": {"ok": True}})
            elif method == "customPing":
                write_msg({"id": rid, "result": "pong-from-omp"})
            elif method == "shutdown":
                write_msg({"id": rid, "result": {}})
                break
            else:
                write_msg({"id": rid, "result": {}})
        """
        try stubScript.write(to: sidecarURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sidecarURL.path)

        let manifestJSON = """
        {
          "schema_version": 1,
          "id": "omp",
          "display_name": "OMP",
          "short_name": "omp",
          "version": "0.1.2",
          "runtime": "sidecar",
          "sidecar": {
            "executable": "bin/sidecar",
            "default_config_root": "~/.omp/agent"
          },
          "process_names": ["omp"]
        }
        """
        try manifestJSON.write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let manifest = try PluginManifest.load(fromPluginRoot: dir)

        let registry = PluginRegistry()
        registry.attachPaths(CtrlxPaths(stateRootOverride: dir))
        registry.registerSidecar(manifest: manifest, root: dir, source: .folder)
        await registry.enable(
            "omp",
            host: MockPluginHost(),
            env: .init(pluginRoot: dir, stateDir: dir, appVersion: "test", settings: Data(), marketplaceSource: dir)
        )
        defer { Task { await registry.disable("omp") } }

        let result = await registry.callCore("omp", method: "customPing", json: #"{"echo":true}"#)
        #expect(result == .ok(result: "pong-from-omp"))
    }

    @Test("R8: OmpSessionTitleCache scans incrementally on append and re-reads only bounded header on in-place title rewrites")
    func r8OmpIncrementalAppendAndInPlaceHeaderRewrite() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omp-inc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/--proj--", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        let sid = "omp-large-01"
        let file = sessions.appendingPathComponent("2026_\(sid).jsonl")
        let cache = OmpSessionTitleCache()
        let sessionsRoot = root.appendingPathComponent("sessions").path

        let headerLine1 = #"{"type":"title","v":1,"title":"OMP Header v1","pad":"            "}"#
        let headerLine2 = #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#
        let filler = String(repeating: "z", count: 2_000)
        var lines = [headerLine1, headerLine2]
        for i in 0..<140 {
            lines.append(#"{"type":"message","seq":\#(i),"text":"\#(filler)"}"#)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == "OMP Header v1")
        let afterCold = await cache.metrics()
        #expect(afterCold.bytesRead > 250_000)

        // Append normal turn via same inode -> reads only bounded header + tiny delta.
        let handle = try FileHandle(forUpdating: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"message","seq":999,"text":"hi"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == "OMP Header v1")
        let afterTurn = await cache.metrics()
        #expect(afterTurn.bytesRead - afterCold.bytesRead <= 8_192)

        // In-place rewrite of leading title line (same inode, same file size, bumped mtime) -> picks up v2 with bounded header read!
        let headerLine1v2 = #"{"type":"title","v":1,"title":"OMP Header v2","pad":"            "}"#
        #expect(headerLine1v2.utf8.count == headerLine1.utf8.count)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(headerLine1v2.utf8))
        try handle.synchronize()
        // Ensure mtime advances even on coarse filesystems.
        let futureDate = Date().addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: file.path)
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == "OMP Header v2")
        let afterInPlace = await cache.metrics()
        #expect(afterInPlace.bytesRead - afterTurn.bytesRead <= 8_192)

        // Append session_info override -> returns appended name with bounded header + delta read.
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"session_info","name":"OMP Appended Override"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == "OMP Appended Override")
        let afterOverride = await cache.metrics()
        #expect(afterOverride.bytesRead - afterInPlace.bytesRead <= 8_192)

        // Append explicit clear -> returns nil with bounded header + delta read.
        try handle.write(contentsOf: Data(#"{"type":"session_info","name":""}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == nil)
        let afterClear = await cache.metrics()
        #expect(afterClear.bytesRead - afterOverride.bytesRead <= 8_192)
    }

    @Test("R8 (Round 2): Cold-start >8 MiB OMP sessions never resurrect stale header titles over rename/clear, preserve header-only sessions, and fail closed when safety cap is exceeded")
    func r8OmpColdStartOver8MiBAndSafetyCap() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omp-huge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/--proj--", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let sessionsRoot = root.appendingPathComponent("sessions").path

        let chunkLine = #"{"type":"message","text":""# + String(repeating: "m", count: 32_768) + "\"}\n"
        let fillerData = Data(String(repeating: chunkLine, count: 290).utf8) // ~9.5 MiB (> 8 MiB)
        #expect(fillerData.count > 9 * 1_024 * 1_024)

        func writeHugeOmp(sid: String, prefixLines: [String]) throws -> URL {
            let url = sessions.appendingPathComponent("2026_\(sid).jsonl")
            var data = Data((prefixLines.joined(separator: "\n") + "\n").utf8)
            data.append(fillerData)
            try data.write(to: url, options: .atomic)
            return url
        }

        let renamedSID = "omp-huge-renamed"
        let clearedSID = "omp-huge-cleared"
        let headerOnlySID = "omp-huge-header"

        let renamedURL = try writeHugeOmp(sid: renamedSID, prefixLines: [
            #"{"type":"title","v":1,"title":"Stale Header A","pad":"   "}"#,
            #"{"type":"session","id":"\#(renamedSID)","cwd":"/repo"}"#,
            #"{"type":"session_info","name":"Renamed B Beyond 8MiB"}"#,
        ])
        _ = try writeHugeOmp(sid: clearedSID, prefixLines: [
            #"{"type":"title","v":1,"title":"Stale Header A","pad":"   "}"#,
            #"{"type":"session","id":"\#(clearedSID)","cwd":"/repo"}"#,
            #"{"type":"session_info","name":""}"#,
        ])
        _ = try writeHugeOmp(sid: headerOnlySID, prefixLines: [
            #"{"type":"title","v":1,"title":"Valid Header Only A","pad":"   "}"#,
            #"{"type":"session","id":"\#(headerOnlySID)","cwd":"/repo"}"#,
        ])

        let cache = OmpSessionTitleCache()
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: renamedSID) == "Renamed B Beyond 8MiB")
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: clearedSID) == nil)
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: headerOnlySID) == "Valid Header Only A")

        // Incremental append after >9 MiB cold scan stays bounded (header + delta <= 8 KiB).
        let beforeAppend = await cache.metrics().bytesRead
        let handle = try FileHandle(forUpdating: renamedURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"message","text":"after-cold"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: renamedSID) == "Renamed B Beyond 8MiB")
        #expect(await cache.metrics().bytesRead - beforeAppend <= 8_192)

        // R9: If safety cap stops cold scan before byte 0, OMP MUST fail closed (nil),
        // NEVER resurrecting Stale Header A, cache the exhausted stamp so unchanged sweeps
        // read 0 bytes, scan normal appends incrementally, and recover on new session_info.
        let cappedCache = OmpSessionTitleCache(maxColdReverseScanBytes: 64 * 1_024)
        #expect(await cappedCache.title(sessionsDirectory: sessionsRoot, sessionID: renamedSID) == nil)
        #expect(await cappedCache.title(sessionsDirectory: sessionsRoot, sessionID: clearedSID) == nil)
        let afterCap = await cappedCache.metrics()
        #expect(await cappedCache.title(sessionsDirectory: sessionsRoot, sessionID: renamedSID) == nil)
        #expect(await cappedCache.metrics() == afterCap)

        // Appending a normal turn reads only bounded header + delta and still NEVER resurrects Stale Header A.
        let capHandle = try FileHandle(forUpdating: renamedURL)
        try capHandle.seekToEnd()
        try capHandle.write(contentsOf: Data(#"{"type":"message","text":"still-over-cap"}"#.utf8 + [0x0A]))
        try capHandle.synchronize()
        #expect(await cappedCache.title(sessionsDirectory: sessionsRoot, sessionID: renamedSID) == nil)
        let afterNormalAppend = await cappedCache.metrics()
        #expect(afterNormalAppend.bytesRead - afterCap.bytesRead <= 8_192)

        // Appending a new session_info immediately recovers the live title incrementally!
        try capHandle.write(contentsOf: Data(#"{"type":"session_info","name":"OMP Live After Cap"}"#.utf8 + [0x0A]))
        try capHandle.synchronize()
        try capHandle.close()
        #expect(await cappedCache.title(sessionsDirectory: sessionsRoot, sessionID: renamedSID) == "OMP Live After Cap")
        #expect(await cappedCache.metrics().bytesRead - afterNormalAppend.bytesRead <= 8_192)
    }

    @Test("R8 (Round 3): OMP transient incremental read failure returns nil without poisoning cache and recovers latest title without another append")
    func r8OmpTransientIncrementalReadFailureRecoversWithoutAnotherAppend() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omp-rec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions/--proj--", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let sessionsRoot = root.appendingPathComponent("sessions").path

        let sid = "omp-recover-01"
        let file = sessions.appendingPathComponent("2026_\(sid).jsonl")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let filler = String(repeating: "o", count: 2_000)
        var lines = [
            #"{"type":"title","v":1,"title":"OMP Title A","pad":"   "}"#,
            #"{"type":"session","id":"\#(sid)","cwd":"/repo"}"#,
        ]
        for i in 0..<140 {
            lines.append(#"{"type":"message","seq":\#(i),"text":"\#(filler)"}"#)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        let cache = OmpSessionTitleCache()
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == "OMP Title A")

        // Append session_info rename B, then make file unreadable before polling.
        let handle = try FileHandle(forUpdating: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"session_info","name":"OMP Renamed B"}"#.utf8 + [0x0A]))
        try handle.synchronize()
        try handle.close()

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let beforeFailed = await cache.metrics().bytesRead
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == nil)

        // Restore read permissions with NO further append -> immediately reads B via incremental path!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(await cache.title(sessionsDirectory: sessionsRoot, sessionID: sid) == "OMP Renamed B")
        #expect(await cache.metrics().bytesRead - beforeFailed <= 8_192)
    }
}
