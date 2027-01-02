import CtrlxServerWorkflowsTestSupport
import AntigravityPluginCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct AgentLaunchFolderTrustTests {
    private let agyCore = AntigravityPluginCore(sidecar: EchoPluginCore())
    private let codexCore = CodexPluginCore()
    private let standaloneAgyArgs = ["--no-server", "--settings", #"{"agentViewOnStart":false,"altScreenMode":"always","showFeedbackSurvey":false}"#]

    private func agyMenu(
        directory: String? = nil,
        width: Int = 100,
        height: Int = 30,
        cursorX: Int? = nil,
        inCopyMode: Bool = false,
        selectedYes: Bool = true,
        selectedNo: Bool = false
    ) -> AgentWorkflowTerminalCapture {
        var lines: [String] = []
        if let directory {
            lines += ["Accessing workspace:", "", directory, ""]
        }
        lines += [
            "Do you trust the contents of this project?",
            "",
            "Antigravity CLI requires permission to read, edit, and execute files here.",
            "",
            selectedYes ? "> Yes, I trust this folder" : "  Yes, I trust this folder",
            selectedNo ? "> No, exit" : "  No, exit",
            "",
            "  ↑/↓ Navigate · enter Confirm",
        ]
        if directory != nil {
            lines.append(String(repeating: " ", count: max(2, width - 20)) + "Gemini 4 Neon · high")
        }
        let body = lines.joined(separator: "\n") + String(repeating: "\n", count: height)
        return .init(
            ansi: body,
            width: width,
            height: height,
            cursorX: cursorX ?? width,
            cursorY: 12,
            cursorVisible: false,
            bracketedPaste: true,
            inCopyMode: inCopyMode,
            foregroundCommand: "agy"
        )
    }

    private func codexMenu(_ directory: String, width: Int = 212, height: Int = 20, inCopyMode: Bool = false) -> AgentWorkflowTerminalCapture {
        let ansi = """
        Folder access
        \(directory)
        Trust this folder? Codex can read, edit, and run files here, subject to your permission settings.
        Folder settings can run code automatically, even without a model request. Continue
        only if you trust these files. Your trust decision will be saved.
        › 1. Trust and continue
        2. Back to Agent Command Center
        enter continue · esc back · ⌃c quit
        """ + String(repeating: "\n", count: height)
        return .init(
            ansi: ansi,
            width: width,
            height: height,
            cursorX: 0,
            cursorY: 0,
            cursorVisible: false,
            bracketedPaste: true,
            inCopyMode: inCopyMode,
            foregroundCommand: "codex"
        )
    }

    @Test("Home directory itself is always excluded under any path alias while project subdirectories qualify")
    func excludesHomeDirectoryAndAllowsSubdirectory() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let resolver = RoomDirectoryResolver.shared
        #expect(await resolver.folderTrustIdentity(home) == nil)
        #expect(await resolver.folderTrustIdentity(home + "/") == nil)
        #expect(await resolver.folderTrustIdentity(home + "/.") == nil)
        #expect(await resolver.folderTrustIdentity("/") == nil)

        let project = URL(fileURLWithPath: "/tmp/cx-trust-dir-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: project) }
        let id = await resolver.folderTrustIdentity(project.path)
        #expect(id != nil)
        // Symlink to home must also be rejected via O_NOFOLLOW.
        let homeLink = project.appendingPathComponent("home-link")
        try FileManager.default.createSymbolicLink(at: homeLink, withDestinationURL: URL(fileURLWithPath: home))
        #expect(await resolver.folderTrustIdentity(homeLink.path) == nil)
    }

    @Test("Deferred-wrap cursorX == width is accepted for agy startup menu but remains rejected by composer inspection")
    func deferredWrapCursorAppliesOnlyToPromptSnapshot() throws {
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let project = "/Users/dev/project"
        let binding = try #require(AgentProcessBinding(
            paneID: "%1",
            workspacePane: workspace,
            detected: .init(path: project, pluginID: "antigravity", processIDs: ["42"]),
            runtimeID: { _ in "rt-1" }
        ))
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "antigravity", processID: 42, processRuntimeID: "rt-1",
            workspacePane: workspace, paneID: "%1", conversationID: "",
            displayName: "agy", workingDirectory: project, capabilities: agyCore.workflowCapabilities, readiness: .unavailable
        )
        let deferred = agyMenu(directory: project, width: 100, height: 30, cursorX: 100)
        #expect(AgentPromptAction.Snapshot(binding: binding, directory: project, terminal: deferred).matches(original, resuming: false))
        // Beyond width is still rejected.
        let outOfRange = agyMenu(directory: project, width: 100, height: 30, cursorX: 101)
        #expect(!AgentPromptAction.Snapshot(binding: binding, directory: project, terminal: outOfRange).matches(original, resuming: false))
        // Composer inspection still requires cursorX < width.
        let rule = String(repeating: "─", count: 100)
        let composerCapture = AgentWorkflowTerminalCapture(
            ansi: "\(rule)\n> \n\(rule)\n? for shortcuts" + String(repeating: "\n", count: 12),
            width: 100, height: 12, cursorX: 100, cursorY: 1, cursorVisible: true, bracketedPaste: true, inCopyMode: false, foregroundCommand: "agy"
        )
        #expect(AgentWorkflowComposerInspection.inspect(composerCapture, composer: agyCore.workflowComposer).readiness == .unavailable)
    }

    @Test(arguments: [
        "agy-fresh-header", "agy-fresh-headerless", "agy-fork", "agy-role-resume-no-prev",
        "codex-fresh", "codex-fork", "codex-role-resume-no-prev",
        "shell-cd-changed-dir", "replaced-dir", "shared-dir", "unarmed",
    ])
    func launchMonitorHandlesAntigravityAndCodexWithStrictDirectoryBinding(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-launch-trust-\(UUID())")
        let project = root.appendingPathComponent("project")
        let otherDir = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let isCodex = scenario.hasPrefix("codex-")
        let pluginID = isCodex ? "codex" : "antigravity"
        let provider: any AgentPromptProviding = isCodex ? codexCore : agyCore
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let conversationID = UUID().uuidString
        let mode: AgentFolderTrustLaunchMode = switch scenario {
        case "agy-fork",
             "codex-fork": .fork(conversationID: conversationID)
        case "agy-role-resume-no-prev",
             "codex-role-resume-no-prev": .resume(conversationID: conversationID)
        default: .fresh
        }
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: pluginID,
                mode: mode,
                directory: project.path,
                workspace: workspace,
                paneID: "%1"
            )
        }
        try #require(trust != nil)

        let binding = try #require(AgentProcessBinding(
            paneID: "%1",
            workspacePane: workspace,
            detected: .init(path: project.path, pluginID: pluginID, processIDs: ["88"]),
            runtimeID: { _ in "new-rt" }
        ))
        let invocation: AgentResumeInvocation = switch scenario {
        case "agy-fork",
             "agy-role-resume-no-prev":
            .init(executable: "/bin/agy", arguments: standaloneAgyArgs + ["--conversation", conversationID], version: "1.6.4", processVersion: "1.6.4")
        case "codex-fresh":
            .init(executable: "/bin/codex", arguments: ["--dangerously-bypass-hook-trust", "--no-daemon", "-c", "model=gpt-5.4"])
        case "codex-fork":
            .init(executable: "/bin/codex", arguments: ["fork", conversationID, "-C", project.path, "--no-daemon"])
        case "codex-role-resume-no-prev":
            .init(executable: "/bin/codex", arguments: ["resume", conversationID, "-C", project.path, "--no-daemon"])
        default:
            .init(executable: "/bin/agy", arguments: standaloneAgyArgs, version: "1.6.4", processVersion: "1.6.4")
        }

        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let writes = LockIsolated(0), captures = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in invocation }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(5),
                provider: { _ in provider },
                capture: { _ in
                    captures.withValue { $0 += 1 }
                    if captures.value == 2 {
                        if scenario == "replaced-dir" {
                            let moved = root.appendingPathComponent("moved")
                            try FileManager.default.moveItem(at: project, to: moved)
                            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
                        }
                        if scenario == "shared-dir" {
                            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: project.path)
                        }
                    }
                    let reportedDir = scenario == "shell-cd-changed-dir" ? otherDir.path : "/private" + project.path
                    let terminal: AgentWorkflowTerminalCapture = if isCodex {
                        codexMenu(project.path)
                    } else if scenario == "agy-fresh-headerless" {
                        agyMenu(directory: nil, cursorX: 100)
                    } else {
                        agyMenu(directory: project.path, cursorX: 100)
                    }
                    return .init(binding: binding, directory: reportedDir, terminal: terminal)
                },
                validate: { _ in },
                send: { action, _, inputClaim, checkWrite in
                    #expect(action == .trustFolder)
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { error in Issue.record("Unexpected failure: \(error)") }
            )
            // Note: previousRuntime is nil even for role-recovery `.resume` in a fresh pane (D2).
            monitor.start(
                workspace: workspace,
                directory: project.path,
                claim: claim,
                previousRuntime: nil,
                pluginID: pluginID,
                folderTrust: scenario == "unarmed" ? nil : trust
            )
            await monitor.wait(paneID: "%1")
            await monitor.shutdown()
        }

        let shouldConfirm = [
            "agy-fresh-header", "agy-fresh-headerless", "agy-fork", "agy-role-resume-no-prev",
            "codex-fresh", "codex-fork", "codex-role-resume-no-prev",
        ].contains(scenario)
        #expect(writes.value == (shouldConfirm ? 1 : 0))
    }

    @Test(arguments: ["changed-screen", "copy-mode", "resize", "changed-during-authorize", "process-replaced", "capture-unavailable"])
    func recheckMismatchPermanentlyRevokesTrustEvenWhenMenuReappears(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-revoke-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "antigravity", processIDs: ["55"]),
            runtimeID: { _ in "rt-a" }
        ))
        let replacedBinding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "antigravity", processIDs: ["56"]),
            runtimeID: { _ in "rt-b" }
        ))
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "antigravity", mode: .fresh, directory: root.path, workspace: workspace, paneID: "%1"
            )
        }
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let reads = LockIsolated(0), writes = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs, version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(5),
                provider: { _ in agyCore },
                capture: { _ in
                    let n = reads.withValue { $0 += 1
                        return $0
                    }
                    let normal = agyMenu(directory: root.path, width: 100)
                    switch (scenario, n) {
                    case ("changed-screen", 2):
                        return .init(binding: binding, directory: root.path, terminal: agyMenu(directory: "/other", width: 100))
                    case ("copy-mode", 2):
                        return .init(binding: binding, directory: root.path, terminal: agyMenu(directory: root.path, width: 100, inCopyMode: true))
                    case ("resize", 2):
                        return .init(binding: binding, directory: root.path, terminal: agyMenu(directory: root.path, width: 120))
                    case ("changed-during-authorize", 3):
                        // Screen changed AFTER authorizeFolder ran and BEFORE final send.
                        return .init(binding: binding, directory: root.path, terminal: agyMenu(directory: "/other", width: 100))
                    case ("process-replaced", 2):
                        return .init(binding: replacedBinding, directory: root.path, terminal: normal)
                    case ("capture-unavailable", 2):
                        throw AgentWorkflowInspectionUnavailable()
                    default:
                        return .init(binding: binding, directory: root.path, terminal: normal)
                    }
                },
                validate: { _ in },
                send: { _, _, inputClaim, checkWrite in
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { error in Issue.record("Unexpected failure: \(error)") }
            )
            monitor.start(workspace: workspace, directory: root.path, claim: claim, pluginID: "antigravity", folderTrust: trust)
            await monitor.wait(paneID: "%1")
            await monitor.shutdown()
        }
        #expect(writes.value == 0)
    }

    @Test(arguments: ["revoked-before-poll", "expired-lease", "revoked-at-send"])
    func callerLeaseExpiryAndRevocationStopFolderTrustImmediately(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-lease-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: root.path, pluginID: "antigravity", processIDs: ["70"]),
            runtimeID: { _ in "rt-lease" }
        ))
        let lease = AgentPromptFolderTrustLease(
            deadline: scenario == "expired-lease"
                ? ContinuousClock.now.advanced(by: .milliseconds(-10))
                : ContinuousClock.now.advanced(by: .seconds(10))
        )
        if scenario == "revoked-before-poll" {
            lease.revoke()
        }
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "antigravity", mode: .fresh, directory: root.path, workspace: workspace, paneID: "%1", lease: lease
            )
        }
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let writes = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs, version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(5),
                provider: { _ in agyCore },
                capture: { _ in
                    .init(binding: binding, directory: root.path, terminal: agyMenu(directory: root.path))
                },
                validate: { _ in },
                send: { _, _, inputClaim, checkWrite in
                    if scenario == "revoked-at-send" {
                        lease.revoke()
                    }
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { error in Issue.record("Unexpected failure: \(error)") }
            )
            monitor.start(workspace: workspace, directory: root.path, claim: claim, pluginID: "antigravity", folderTrust: trust)
            await monitor.wait(paneID: "%1")
            await monitor.shutdown()
        }
        #expect(writes.value == 0)
    }

    @Test("Handoff timeout revokes its folder trust lease before surfacing awaitingDelivery")
    func handoffTimeoutRevokesFolderTrustLease() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-handoff-lease-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AgentHandoffStore(directory: root.appendingPathComponent("handoff"))
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let sourceConversation = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: root.path,
            agentSession: .init(paneId: "%1", pluginID: "codex"), claudeSessionID: sourceConversation, workspaceIdentity: workspace
        )))
        let identity = AgentSessionIdentity(source: source, processID: "101", runtimeID: "src-rt")
        let capturedLease = LockIsolated<AgentPromptFolderTrustLease?>(nil)
        let delivered = LockIsolated(0)

        let targetCore = StubHandoffExporter(pluginID: "antigravity", conversationID: sourceConversation)
        let service = AgentHandoffService(
            store: store,
            inspectSource: { _, _, _ in
                .init(identity: identity, exporter: StubHandoffExporter(pluginID: "codex", conversationID: sourceConversation), invocation: nil, displayName: "Codex", unavailableReason: nil)
            },
            targetPlugins: {
                [.init(pluginID: "antigravity", displayName: "Antigravity", core: targetCore, providers: [], defaultProviderID: nil)]
            },
            launchTarget: { _, _, _, _, _ in
                .init(paneID: "%2", workspacePane: nil)
            },
            launchTargetWithLease: { _, _, _, _, _, lease in
                capturedLease.setValue(lease)
                #expect(lease?.isValid == true)
                return .init(paneID: "%2", workspacePane: workspace)
            },
            paneExists: { _, _ in true },
            discoverTarget: { _, _, _ in
                // Target remains unavailable (e.g. stuck on manual prompt).
                .init(instance: nil, issue: "Waiting for trust prompt")
            },
            sendMessage: { _, _ in
                delivered.withValue { $0 += 1 }
                return nil
            },
            lookupMessage: { _ in nil },
            authorizeReader: { _, _ in false },
            readinessTimeout: .milliseconds(300),
            readinessPollInterval: .milliseconds(20)
        )
        try await service.start()
        let request = ForkAgentSession(
            requestID: UUID(),
            source: source,
            targetPluginID: "antigravity"
        )
        let paneID = try await withDependencies {
            $0[RoomDirectoryClient.self].resolve = { $0 }
        } operation: {
            try await service.execute(request, expectedWorkspacePane: workspace)
        }
        #expect(paneID == "%2")
        let record = try #require(try await store.record(forRequestID: request.requestID))
        await service.waitForDelivery(record.id)
        let final = try #require(try await store.record(id: record.id))
        #expect(final.stage == .awaitingDelivery)
        #expect(capturedLease.value?.isValid == false)
        #expect(delivered.value == 0)
        await service.shutdown()
    }

    @Test(arguments: ["valid-codex", "valid-agy", "orbie-disabled", "bot-disabled", "wrong-revision", "wrong-message", "replaced-folder", "shared-folder"])
    func orbiterAutoResumeRequiresDedicatedAuthorizationAndNeverDegrades(scenario: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let project = f.root.appendingPathComponent("orbiter-proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        let pluginID = scenario == "valid-agy" ? "antigravity" : "codex"
        let pane = try f.create(UUID(), pluginID: pluginID, title: "Watcher", directory: project.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        var message = AgentMessage(instance: original, text: "Check status", botRevision: 3, now: Date(timeIntervalSince1970: 199))
        message.status = .failed
        message.completedAt = Date(timeIntervalSince1970: 200)
        message.nativeEvent = .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/turn.jsonl", text: "")
        message.issue = pluginID == "antigravity"
            ? "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."
            : "Your access token could not be refreshed. Please log out and sign in again."
        message.recovery = .init(retryMessageID: UUID(), phase: .restarting)
        let messages = await f.interaction.store
        try await messages.insert(message)

        let orbieStore = OrbieStore(paths: f.paths, hostID: f.hostID)
        var orbieRecord = OrbieRecord(hostID: f.hostID)
        orbieRecord.enabled = scenario != "orbie-disabled"
        try await orbieStore.save(orbieRecord)

        let orbiterStore = OrbiterStore(paths: f.paths, hostID: f.hostID)
        var bot = OrbiterBot()
        bot.name = "Watcher"
        bot.directory = project.path
        bot.engine = pluginID
        bot.instructions = "Watch"
        bot.revision = scenario == "wrong-revision" ? 4 : 3
        bot.state = scenario == "bot-disabled" ? .disabled : .active
        let record = OrbiterRecord(
            bot: bot,
            agentID: original.agentID,
            creation: .init(id: UUID(), title: "Watcher", directory: project.path, pluginID: pluginID, providerID: nil, forkSource: nil),
            binding: original,
            pane: pane,
            messageIDs: scenario == "wrong-message" ? [message.id, UUID()] : [message.id]
        )
        try await orbiterStore.save(.init(hostID: f.hostID, agents: [record]))

        let pinned = try #require(await RoomDirectoryClient.liveValue.folderTrustIdentity(project.path))
        let attemptsFile = f.paths.orbieStateRoot.appendingPathComponent("automatic-resume.json")
        let attempt: [String: Any] = [
            "agentID": ["hostID": original.hostID.uuidString, "paneID": pane.paneID.uuidString],
            "pluginID": pluginID,
            "conversationID": original.conversationID,
            "messageID": message.id.uuidString,
            "notStarted": false,
            "originalProcessRuntimeID": original.processRuntimeID,
            "workingDirectory": project.path,
        ]
        try FileManager.default.createDirectory(at: f.paths.orbieStateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: [attempt]).write(to: attemptsFile)

        if scenario == "replaced-folder" {
            let moved = f.root.appendingPathComponent("orbiter-moved")
            try FileManager.default.moveItem(at: project, to: moved)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        }
        if scenario == "shared-folder" {
            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: project.path)
        }

        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed-orbiter"
        let resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: pane,
            detected: .init(path: project.path, pluginID: pluginID, processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        let recovery = AgentMessageAutoResume(file: attemptsFile, store: messages, orbiePaths: f.paths, eligible: { _ in true }, restart: { _, _, _ in }, onFailure: { _ in })
        let authorized = try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            try await recovery.claimOrbiterFolderTrust(
                for: message,
                process: process,
                orbie: orbieStore,
                orbiters: orbiterStore,
                pinnedFolder: pinned
            )
        }
        let expected = scenario == "valid-codex" || scenario == "valid-agy"
        #expect(authorized == expected)
        if expected {
            // One-shot budget is consumed before dispatch.
            let second = try await withDependencies {
                $0[RoomDirectoryClient.self] = .liveValue
            } operation: {
                try await recovery.claimOrbiterFolderTrust(
                    for: message,
                    process: process,
                    orbie: orbieStore,
                    orbiters: orbiterStore,
                    pinnedFolder: pinned
                )
            }
            #expect(!second)
        }
        try await f.cleanup()
    }

    @Test(arguments: [
        "valid", "missing-proof", "missing-launch-token", "manual-restart-no-env-token",
        "wrong-env-token", "wrong-runtime", "active-conversation", "wrong-argv",
    ])
    func antigravityOrbieStartupTrustRequiresCompleteProof(scenario: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let role = OrbieStore(paths: f.paths, hostID: f.hostID)
        let directory = try await role.prepareDirectory()
        let creation = UUID()
        let pane = try f.create(creation, pluginID: "antigravity", title: "Orbie", directory: directory)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let retryID = UUID()
        var message = AgentMessage(instance: original, text: "Do not replay", now: Date(timeIntervalSince1970: 199))
        message.status = .failed
        message.completedAt = Date(timeIntervalSince1970: 200)
        message.nativeEvent = .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/turn.db", text: "")
        message.issue = "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."
        message.recovery = .init(retryMessageID: retryID, phase: .restarting)
        let messages = await f.interaction.store
        try await messages.insert(message)

        f.observations[0].processID += 1
        let resumedPID = f.observations[0].processID
        f.observations[0].processRuntimeID = "\(getuid()):\(resumedPID):208:123456"
        f.observations[0].conversationID = scenario == "active-conversation" ? original.conversationID : ""
        let resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        var record = OrbieRecord(hostID: f.hostID)
        record.creation = .init(id: creation, pluginID: "antigravity", providerID: nil, directory: directory, pane: pane)
        record.enabled = true
        record.messageIDs = [message.id]
        record.binding = resumed
        try await role.save(record)

        let attemptsFile = f.paths.orbieStateRoot.appendingPathComponent("automatic-resume.json")
        var attempt: [String: Any] = [
            "agentID": ["hostID": original.hostID.uuidString, "paneID": pane.paneID.uuidString],
            "pluginID": "antigravity",
            "conversationID": original.conversationID,
            "messageID": message.id.uuidString,
            "notStarted": false,
        ]
        if scenario != "missing-proof" {
            let paths = [f.paths.ctrlxRoot.path, f.paths.orbieDirectory.deletingLastPathComponent().path, directory]
            var pinned: [String: [String: Any]] = [:]
            for path in paths {
                let id = try #require(await RoomDirectoryClient.liveValue.folderTrustIdentity(path))
                pinned[path] = ["device": id.device, "inode": id.inode]
            }
            attempt["originalProcessRuntimeID"] = original.processRuntimeID
            attempt["workingDirectory"] = directory
            attempt["folderIdentities"] = pinned
            if scenario != "missing-launch-token" {
                attempt["launchToken"] = retryID.uuidString
            }
        }
        try FileManager.default.createDirectory(at: f.paths.orbieStateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: [attempt]).write(to: attemptsFile)

        let processEnv: [String: String] = switch scenario {
        case "manual-restart-no-env-token": [:]
        case "wrong-env-token": [AgentMessageAutoResume.launchTokenEnvKey: UUID().uuidString]
        default: [AgentMessageAutoResume.launchTokenEnvKey: retryID.uuidString]
        }

        let host = AgentMessageAutoResume(file: attemptsFile, store: messages, orbiePaths: f.paths, eligible: { _ in true }, restart: { _, _, _ in
            Issue.record("Host startup must never restart Orbie")
        }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in processEnv }
        } operation: {
            await host.prepareStartupFolderTrust(orbie: role)
        }
        try await messages.interruptAutomaticResumes()
        let candidate = await host.takeStartupFolderTrust()
        if ["missing-proof", "missing-launch-token", "manual-restart-no-env-token", "wrong-env-token"].contains(scenario) {
            #expect(candidate == nil)
            try await f.cleanup()
            return
        }
        let startup = try #require(candidate)
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: pane,
            detected: .init(path: directory, pluginID: "antigravity", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        let sends = LockIsolated(0)
        let gate = f.gate, claim = gate.claim(paneID: original.paneID)
        let interaction = try #require(f.interaction)
        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in processEnv }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in
                scenario == "wrong-runtime" ? "other-runtime" : resumed.processRuntimeID
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                let args = scenario == "wrong-argv"
                    ? ["--settings", #"{"altScreenMode":"always"}"#, "--conversation", original.conversationID]
                    : standaloneAgyArgs + ["--conversation", original.conversationID]
                return .init(executable: "/bin/agy", arguments: args, version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            _ = try await AgentPromptAction.handleIfPresent(
                original: original,
                provider: agyCore,
                pending: [.trustFolder],
                authorizeFolder: {
                    try await host.claimFolderTrust(for: startup.message, process: $0, orbie: role, startup: startup)
                },
                verifyFolder: {
                    try await host.verifyFolderTrust(for: startup.message, process: $0, orbie: role, startup: startup)
                },
                gate: gate,
                claim: claim,
                validate: {
                    try await startup.validate(gate: gate, claim: claim, messages: interaction)
                },
                capture: {
                    .init(binding: process, directory: directory, terminal: agyMenu(directory: directory))
                },
                send: { action, _, inputClaim, _ in
                    #expect(action == .trustFolder)
                    try gate.perform(inputClaim) { sends.withValue { $0 += 1 } }
                }
            )
        }
        #expect(sends.value == (scenario == "valid" ? 1 : 0))
        try await f.cleanup()
    }

    @Test("Workflow automatic Exit and Resume authorizes Antigravity folder trust with pinned directory identity")
    func workflowAutoResumeAuthorizesAntigravityFolderTrust() async throws {
        let f = try await AgentInteractionTestSupport()
        let project = f.root.appendingPathComponent("agy-workflow")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let pane = try f.create(UUID(), pluginID: "antigravity", title: "Dev", directory: project.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: original.paneID, sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: original.paneID, pluginID: "antigravity"),
            claudeSessionID: original.conversationID, workspaceIdentity: pane
        )))
        let callID = UUID()
        let delivery = AgentWorkflowDelivery(runID: UUID(), round: 1, invocationID: callID, toAgentID: original.id, sources: [], input: .init(text: "Task"))
        var call = AgentWorkflowInvocation(id: callID, nodeID: UUID(), round: 1, delivery: delivery, createdAt: Date())
        call.instance = original
        call.status = .failed
        call.nativeTurnID = "step-1"
        call.issue = "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."

        let authorize = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await AgentWorkflowAutoResume.folderAuthorization(for: call, original: original, source: source)
        }
        try #require(authorize != nil)

        f.observations[0].processID += 1
        f.observations[0].processRuntimeID = "resumed-agy"
        let resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: pane,
            detected: .init(path: project.path, pluginID: "antigravity", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        let gate = f.gate, claim = gate.claim(paneID: original.paneID)
        let sends = LockIsolated(0)
        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs + ["--conversation", original.conversationID], version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            let action = try await AgentPromptAction.handleIfPresent(
                original: original,
                provider: agyCore,
                pending: [.trustFolder],
                authorizeFolder: authorize,
                gate: gate,
                claim: claim,
                validate: { },
                capture: {
                    .init(binding: process, directory: project.path, terminal: agyMenu(directory: project.path))
                },
                send: { action, _, inputClaim, _ in
                    #expect(action == .trustFolder)
                    try gate.perform(inputClaim) { sends.withValue { $0 += 1 } }
                }
            )
            #expect(action == .trustFolder)
        }
        #expect(sends.value == 1)
        try await f.cleanup()
    }

    @Test("Unsupported plugins remain manual and Antigravity qualifies for manual and Orbie resume trust")
    func pluginEligibilityAndAntigravityManualResume() async throws {
        let f = try await AgentInteractionTestSupport()
        let project = f.root.appendingPathComponent("manual-agy")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())

        // Unsupported plugins (traex, claude-code) never obtain folder trust.
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            for pluginID in ["traex", "claude-code", "opencode"] {
                let launch = await OrbieResumeFolderTrust.prepareLaunch(
                    pluginID: pluginID, mode: .fresh, directory: project.path, workspace: workspace, paneID: "%1"
                )
                #expect(launch == nil)
            }
        }

        // Antigravity ordinary manual Exit and Resume pins the project and excludes home.
        let conversationID = UUID().uuidString
        let source = try #require(AgentForkSource(pane: PaneState(
            paneId: "%1", sessionName: "Work", tmuxWindowId: "@0", currentPath: project.path,
            agentSession: .init(paneId: "%1", pluginID: "antigravity"),
            claudeSessionID: conversationID, workspaceIdentity: workspace
        )))
        let proof = AgentSessionIdentity(source: source, processID: "42", runtimeID: "old-rt")
        let manualTrust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareManualResume(proof, hostID: f.hostID)
        }
        let prepared = try #require(manualTrust)
        #expect(prepared.mode == .resume(conversationID: conversationID))
        let newBinding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: project.path, pluginID: "antigravity", processIDs: ["43"]),
            runtimeID: { _ in "new-rt" }
        ))
        let authorized = try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            try await prepared.authorize(newBinding)
        }
        #expect(authorized)

        // Home directory manual Exit and Resume returns nil.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let homeSource = try #require(AgentForkSource(pane: PaneState(
            paneId: "%2", sessionName: "Home", tmuxWindowId: "@1", currentPath: home,
            agentSession: .init(paneId: "%2", pluginID: "antigravity"),
            claudeSessionID: conversationID, workspaceIdentity: workspace
        )))
        let homeTrust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareManualResume(.init(source: homeSource, processID: "44", runtimeID: "home-rt"), hostID: f.hostID)
        }
        #expect(homeTrust == nil)
        try await f.cleanup()
    }

    @Test("TmuxService launch paths bind authoritative directory and arm folder trust only for eligible new Agent launches")
    func tmuxLaunchEntryPointsRespectPromptLaunchContract() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-tmux-launch-\(UUID())")
        let project = root.appendingPathComponent("proj")
        let fallbackDir = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let binary = try #require(TmuxBinaryLocator.liveValue.find())
        let socket = root.appendingPathComponent("tmux.sock").path
        let runner = ProcessRunner.liveValue
        func tmux(_ args: [String]) async throws {
            let result = try await runner.run(binary, ["-S", socket, "-f", "/dev/null"] + args, nil, 5)
            try #require(result.isSuccess, Comment(rawValue: result.stderrString))
        }

        try await withDependencies {
            $0.continuousClock = ContinuousClock()
            $0[ProcessRunner.self] = .liveValue
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            let service = TmuxService(tmuxPath: binary, socketPath: socket)
            service.zdotDirOverride = root.path
            service.workflowInputGate = AgentWorkflowInputGate()
            let launches = LockIsolated<[(directory: String, pluginID: String?, armed: Bool)]>([])
            service.preparePromptFolderTrust = { context, workspace, paneID in
                await OrbieResumeFolderTrust.prepareLaunch(
                    pluginID: context.pluginID, mode: context.mode, directory: context.directory,
                    workspace: workspace, paneID: paneID, lease: context.trustLease
                )
            }
            service.onAgentPromptLaunch = { _, directory, _, _, pluginID, folderTrust in
                launches.withValue { $0.append((directory, pluginID, folderTrust != nil)) }
            }
            do {
                // 1. Plain shell session: no runCommand -> no launch watch.
                let plain = try await service.createSession(baseName: "plain", width: 100, height: 30, workingDirectory: project.path)
                #expect(launches.value.isEmpty)

                // 2. Reused existing session: does NOT arm a launch watch even when promptLaunch is supplied.
                let reused = try await service.createSession(
                    baseName: plain.sessionName, width: 100, height: 30, workingDirectory: project.path,
                    runCommand: "true", reuseIfExists: true,
                    promptLaunch: .init(pluginID: "antigravity", mode: .fresh, directory: project.path)
                )
                #expect(!reused.created)
                #expect(launches.value.isEmpty)

                // 3. New Agent window for antigravity: binds authoritative promptLaunch.directory even if pane starts elsewhere.
                _ = try await service.newWindow(
                    sessionName: plain.sessionName, workingDirectory: fallbackDir.path,
                    runCommand: "true",
                    promptLaunch: .init(pluginID: "antigravity", mode: .fresh, directory: project.path)
                )
                #expect(launches.value.count == 1)
                #expect(launches.value.last?.directory == project.path)
                #expect(launches.value.last?.pluginID == "antigravity")
                #expect(launches.value.last?.armed == true)

                // 4. Unsupported plugin (traex): watch fires for generic prompts but folderTrust is NOT armed.
                _ = try await service.newWindow(
                    sessionName: plain.sessionName, workingDirectory: project.path,
                    runCommand: "true",
                    promptLaunch: .init(pluginID: "traex", mode: .fresh, directory: project.path)
                )
                #expect(launches.value.count == 2)
                #expect(launches.value.last?.pluginID == "traex")
                #expect(launches.value.last?.armed == false)
            } catch {
                _ = try? await tmux(["kill-server"])
                throw error
            }
            _ = try? await tmux(["kill-server"])
        }
    }

    @Test(
        "R1: Pausing, ending, or deleting a Workflow synchronously revokes provisioning folder-trust write authorization even without watcher delivery",
        arguments: ["pause", "pause-at-perform", "end", "end-and-delete", "active"]
    )
    func workflowPauseOrEndRevokesTrustLeaseImmediately(actionKind: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-wf-lease-\(UUID())")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let roleID = UUID()
        let now = Date()
        let node = AgentWorkflowNode(name: "Step", agentInstanceID: roleID, input: .init(text: "Work"))
        var definition = AgentWorkflowDefinition(
            name: "Lease check",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            initialInput: .init(text: "Test")
        )
        definition.participants = [.init(agentInstanceID: roleID, name: "Dev")]
        definition.usesRoles = true
        definition.setLaunchSpec(.init(pluginID: "antigravity", destination: .newRoom, workingDirectory: project.path), for: roleID)
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("workflows.json"), hostID: hostID)
        let saved = try await store.saveDefinition(definition, expectedRevision: nil)
        let run = try await store.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let creationID = UUID()
        let updatedRun = try await store.update(runID: run.id) {
            _ = try $0.beginProvisioningRole(roleID: roleID, creationID: creationID, pluginID: "antigravity", workingDirectory: project.path, now: now)
        }
        let expectedControlRevision = updatedRun.controlRevision ?? 0

        let verifyBeforeLaunch: @Sendable () async throws -> Void = {
            let latest = try await store.snapshot().runs.first(where: { $0.id == run.id })
            guard
                let latest,
                latest.status == .running,
                (latest.controlRevision ?? 0) == expectedControlRevision,
                latest.provisionedRoles?[roleID]?.creationID == creationID else {
                throw CancellationError()
            }
        }
        let writeAuthorization = try await store.authorizeProvisioningFolderTrust(
            runID: run.id,
            roleID: roleID,
            creationID: creationID,
            expectedControlRevision: expectedControlRevision,
            now: now
        )
        // Intentionally omit any async `store.changes()` watcher to prove synchronous Store revocation.
        let lease = AgentPromptFolderTrustLease(
            deadline: ContinuousClock.now.advanced(by: .seconds(45)),
            verify: verifyBeforeLaunch,
            writeAuthorization: writeAuthorization
        )

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: project.path, pluginID: "antigravity", processIDs: ["81"]),
            runtimeID: { _ in "rt-wf" }
        ))
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "antigravity", mode: .fresh, directory: project.path, workspace: workspace, paneID: "%1", lease: lease
            )
        }
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let writes = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs, version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: hostID, gate: gate, timeout: .milliseconds(300), pollInterval: .milliseconds(5),
                provider: { _ in agyCore },
                capture: { _ in
                    .init(binding: binding, directory: project.path, terminal: agyMenu(directory: project.path))
                },
                validate: { _ in },
                send: { _, _, inputClaim, authorization, checkWrite in
                    // Commit Pause / End / End+Delete right inside `send` AFTER all async checks completed
                    // and with no watcher consuming `store.changes()`.
                    switch actionKind {
                    case "pause":
                        _ = try await store.update(runID: run.id) {
                            $0.pause(reason: "Operator paused", operatorInitiated: true)
                        }
                    case "pause-at-perform":
                        try checkWrite()
                        _ = try await store.update(runID: run.id) {
                            $0.pause(reason: "Operator paused right before launch", operatorInitiated: true)
                        }
                    case "end":
                        _ = try await store.update(runID: run.id) {
                            $0.end()
                        }
                    case "end-and-delete":
                        let ended = try await store.update(runID: run.id) {
                            $0.end()
                        }
                        try await store.deleteRun(id: run.id, expectedRevision: ended.revision)
                    default:
                        break
                    }
                    try gate.perform(inputClaim) {
                        if actionKind != "pause-at-perform" {
                            try checkWrite()
                        }
                        if let authorization {
                            try authorization.perform {
                                writes.withValue { $0 += 1 }
                            }
                        } else {
                            writes.withValue { $0 += 1 }
                        }
                    }
                },
                onFailure: { error in Issue.record("Unexpected failure: \(error)") }
            )
            monitor.start(workspace: workspace, directory: project.path, claim: claim, pluginID: "antigravity", folderTrust: trust)
            await monitor.wait(paneID: "%1")
            await monitor.shutdown()
        }
        #expect(!lease.isValid)
        #expect(writes.value == (actionKind == "active" ? 1 : 0))
    }

    @Test("R2: Directory mutation during the final (3rd) capture blocks folder trust confirmation", arguments: ["chmod-0777", "writable-acl", "replaced-inode", "symlink"])
    func thirdCaptureDirectoryMutationBlocksConfirmation(mutation: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-third-cap-\(UUID())")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: project.path, pluginID: "antigravity", processIDs: ["91"]),
            runtimeID: { _ in "rt-3rd" }
        ))
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: "antigravity", mode: .fresh, directory: project.path, workspace: workspace, paneID: "%1"
            )
        }
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let reads = LockIsolated(0), writes = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs, version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(300), pollInterval: .milliseconds(5),
                provider: { _ in agyCore },
                capture: { _ in
                    let n = reads.withValue { $0 += 1
                        return $0
                    }
                    if n == 3 {
                        switch mutation {
                        case "chmod-0777":
                            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: project.path)
                        case "writable-acl":
                            let result = try await withDependencies {
                                $0.continuousClock = ContinuousClock()
                            } operation: {
                                try await ProcessRunner.liveValue.run("/bin/chmod", ["+a", "everyone allow add_file,add_subdirectory", project.path], nil, 5)
                            }
                            try #require(result.isSuccess)
                        case "replaced-inode":
                            let moved = root.appendingPathComponent("moved")
                            try FileManager.default.moveItem(at: project, to: moved)
                            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
                        case "symlink":
                            let moved = root.appendingPathComponent("moved")
                            try FileManager.default.moveItem(at: project, to: moved)
                            try FileManager.default.createSymbolicLink(at: project, withDestinationURL: moved)
                        default:
                            break
                        }
                    }
                    return .init(binding: binding, directory: project.path, terminal: agyMenu(directory: project.path))
                },
                validate: { _ in },
                send: { _, _, inputClaim, checkWrite in
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { error in Issue.record("Unexpected failure: \(error)") }
            )
            monitor.start(workspace: workspace, directory: project.path, claim: claim, pluginID: "antigravity", folderTrust: trust)
            await monitor.wait(paneID: "%1")
            await monitor.shutdown()
        }
        #expect(reads.value >= 3)
        #expect(writes.value == 0)
    }

    @Test("R3: Persisted revocation after zero-send mismatch blocks re-arming across Host restart")
    func revokedAntigravityOrbieTrustStaysDisabledAfterRestart() async throws {
        let f = try await AgentInteractionTestSupport()
        let role = OrbieStore(paths: f.paths, hostID: f.hostID)
        let directory = try await role.prepareDirectory()
        let creation = UUID()
        let pane = try f.create(creation, pluginID: "antigravity", title: "Orbie", directory: directory)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let retryID = UUID()
        var message = AgentMessage(instance: original, text: "Check", now: Date(timeIntervalSince1970: 199))
        message.status = .failed
        message.completedAt = Date(timeIntervalSince1970: 200)
        message.nativeEvent = .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/turn.db", text: "")
        message.issue = "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."
        message.recovery = .init(retryMessageID: retryID, phase: .failed, detail: AgentMessageAutoResume.startupTimeout)
        let messages = await f.interaction.store
        try await messages.insert(message)

        f.observations[0].processID += 1
        let resumedPID = f.observations[0].processID
        f.observations[0].processRuntimeID = "\(getuid()):\(resumedPID):208:123456"
        f.observations[0].conversationID = ""
        let resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        var record = OrbieRecord(hostID: f.hostID)
        record.creation = .init(id: creation, pluginID: "antigravity", providerID: nil, directory: directory, pane: pane)
        record.enabled = true
        record.messageIDs = [message.id]
        record.binding = resumed
        try await role.save(record)

        let paths = [f.paths.ctrlxRoot.path, f.paths.orbieDirectory.deletingLastPathComponent().path, directory]
        var pinned: [String: [String: Any]] = [:]
        for path in paths {
            let id = try #require(await RoomDirectoryClient.liveValue.folderTrustIdentity(path))
            pinned[path] = ["device": id.device, "inode": id.inode]
        }
        let attemptsFile = f.paths.orbieStateRoot.appendingPathComponent("automatic-resume.json")
        let attempt: [String: Any] = [
            "agentID": ["hostID": original.hostID.uuidString, "paneID": pane.paneID.uuidString],
            "pluginID": "antigravity",
            "conversationID": original.conversationID,
            "messageID": message.id.uuidString,
            "notStarted": false,
            "originalProcessRuntimeID": original.processRuntimeID,
            "workingDirectory": directory,
            "folderIdentities": pinned,
            "launchToken": retryID.uuidString,
        ]
        try FileManager.default.createDirectory(at: f.paths.orbieStateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: [attempt]).write(to: attemptsFile)

        let recovery = AgentMessageAutoResume(file: attemptsFile, store: messages, orbiePaths: f.paths, eligible: { _ in true }, restart: { _, _, _ in }, onFailure: { _ in })
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: pane,
            detected: .init(path: directory, pluginID: "antigravity", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        let reads = LockIsolated(0), sends = LockIsolated(0)
        let promptGuard = AgentResumePromptGuard(onRevoke: { action in
            if action == .trustFolder {
                await recovery.revokeFolderTrust(for: message)
            }
        })
        let claim = f.gate.claim(paneID: resumed.paneID)
        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs + ["--conversation", original.conversationID], version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            _ = try await promptGuard.handleIfPresent(
                original: original, provider: agyCore, pending: [.trustFolder],
                authorizeFolder: { _ in true },
                gate: f.gate, claim: claim, validate: { },
                capture: {
                    let n = reads.withValue { $0 += 1
                        return $0
                    }
                    // Resize on second capture triggers zero-send permanent revocation.
                    let width = n == 2 ? 120 : 100
                    return .init(binding: process, directory: directory, terminal: agyMenu(directory: directory, width: width))
                },
                send: { _, _, inputClaim, _ in
                    try f.gate.perform(inputClaim) { sends.withValue { $0 += 1 } }
                }
            )
        }
        #expect(sends.value == 0)

        // Simulate Host restart: reloading the ledger must NOT re-arm startup folder trust.
        let nextHost = AgentMessageAutoResume(file: attemptsFile, store: messages, orbiePaths: f.paths, eligible: { _ in true }, restart: { _, _, _ in }, onFailure: { _ in })
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [AgentMessageAutoResume.launchTokenEnvKey: retryID.uuidString] }
        } operation: {
            await nextHost.prepareStartupFolderTrust(orbie: role)
        }
        #expect(await nextHost.takeStartupFolderTrust() == nil)
        try await f.cleanup()
    }

    @Test("R5: Concurrent automatic recovery across two Agents preserves both attempt ledger entries")
    func concurrentAutoResumePreservesOtherAgentAttemptLedger() async throws {
        let f = try await AgentInteractionTestSupport()
        let role = OrbieStore(paths: f.paths, hostID: f.hostID)
        let orbieDir = try await role.prepareDirectory()
        let otherDir = f.root.appendingPathComponent("other-agent")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        _ = try f.create(UUID(), pluginID: "antigravity", title: "Orbie", directory: orbieDir)
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbiter", directory: otherDir.path)
        let instances = try await f.catalog.snapshot(refresh: true)
        try #require(instances.count == 2)

        func makeFailedMessage(_ instance: AgentWorkflowInstance) -> AgentMessage {
            var m = AgentMessage(instance: instance, text: "Hello", now: Date(timeIntervalSince1970: 199))
            m.status = .failed
            m.completedAt = Date(timeIntervalSince1970: 200)
            m.nativeEvent = .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/turn.db", text: "")
            m.issue = instance.pluginID == "antigravity"
                ? "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."
                : "Your access token could not be refreshed. Please log out and sign in again."
            return m
        }
        let msgA = makeFailedMessage(instances[0])
        let msgB = makeFailedMessage(instances[1])
        let messages = await f.interaction.store
        try await messages.insert(msgA)
        try await messages.insert(msgB)

        let attemptsFile = f.paths.orbieStateRoot.appendingPathComponent("automatic-resume.json")
        let (pausedStream, pausedCont) = AsyncStream.makeStream(of: Void.self)
        let (resumeStream, resumeCont) = AsyncStream.makeStream(of: Void.self)
        let pausedOnce = LockIsolated(false)
        let recovery = AgentMessageAutoResume(
            file: attemptsFile, store: messages, orbiePaths: f.paths,
            eligible: { _ in true },
            restart: { _, _, _ in },
            onFailure: { _ in }
        )

        await withDependencies {
            $0[RoomDirectoryClient.self].folderTrustIdentity = { path in
                if
                    path == orbieDir, pausedOnce.withValue({ let was = $0
                        $0 = true
                        return !was }) {
                    pausedCont.yield()
                    pausedCont.finish()
                    for await _ in resumeStream {
                        break
                    }
                }
                return await RoomDirectoryClient.liveValue.folderTrustIdentity(path)
            }
        } operation: {
            let taskA = Task { await recovery.completed(msgA) }
            // Wait until Agent A is suspended inside async directory pinning.
            for await _ in pausedStream {
                break
            }
            // Agent B finishes and saves its attempt while Agent A is suspended.
            await recovery.completed(msgB)
            // Resume Agent A so it reloads, merges, and saves without overwriting Agent B.
            resumeCont.yield()
            resumeCont.finish()
            await taskA.value
        }

        let data = try Data(contentsOf: attemptsFile)
        let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let savedMessageIDs = Set(saved.compactMap { $0["messageID"] as? String })
        #expect(savedMessageIDs.contains(msgA.id.uuidString))
        #expect(savedMessageIDs.contains(msgB.id.uuidString))
        try await f.cleanup()
    }

    @Test("R6: Automatic resume waitForReady enforces deadline before and during startup prompt handling")
    func autoResumeWaitForReadyEnforcesDeadlineBeforeDispatch() async throws {
        let f = try await AgentInteractionTestSupport()
        let project = f.root.appendingPathComponent("deadline-proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        _ = try f.create(UUID(), pluginID: "antigravity", title: "Orbie", directory: project.path)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)

        // 1. Deadline already elapsed before handleStartup runs -> handleStartup is never called.
        let calls = LockIsolated(0)
        do {
            _ = try await AgentMessageAutoResume.waitForReady(
                original,
                deadline: ContinuousClock.now.advanced(by: .milliseconds(-10)),
                validate: { },
                startupPrompts: [.trustFolder],
                handleStartup: { _ in
                    calls.withValue { $0 += 1 }
                    return .trustFolder
                },
                snapshot: { [] },
                inspect: { $0 }
            )
            Issue.record("Expected startupTimeout error")
        } catch let error as AgentRestartError {
            #expect(error.localizedDescription == AgentMessageAutoResume.startupTimeout)
        }
        #expect(calls.value == 0)

        // 2. Deadline expires while capturing inside handleStartup -> pre-send checkWrite blocks dispatch.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(30))
        let writes = LockIsolated(0)
        let process = try #require(AgentProcessBinding(
            paneID: original.paneID, workspacePane: original.workspacePane,
            detected: .init(path: project.path, pluginID: "antigravity", processIDs: ["202"]),
            runtimeID: { _ in "resumed-late" }
        ))
        let claim = f.gate.claim(paneID: original.paneID)
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs + ["--conversation", original.conversationID], version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            do {
                _ = try await AgentMessageAutoResume.waitForReady(
                    original,
                    deadline: deadline,
                    validate: { },
                    startupPrompts: [.trustFolder],
                    handleStartup: { pending in
                        try await AgentPromptAction.handleIfPresent(
                            original: original, provider: agyCore, pending: pending,
                            folderTrustMode: .resume(conversationID: original.conversationID),
                            authorizeFolder: { _ in true },
                            gate: f.gate, claim: claim,
                            validate: {
                                guard ContinuousClock.now < deadline else {
                                    throw AgentRestartError(AgentMessageAutoResume.startupTimeout)
                                }
                            },
                            capture: {
                                try await Task.sleep(for: .milliseconds(50))
                                return .init(binding: process, directory: project.path, terminal: agyMenu(directory: project.path))
                            },
                            send: { _, _, inputClaim, _ in
                                guard ContinuousClock.now < deadline else {
                                    throw AgentRestartError(AgentMessageAutoResume.startupTimeout)
                                }
                                try f.gate.perform(inputClaim) { writes.withValue { $0 += 1 } }
                            }
                        )
                    },
                    snapshot: { [] },
                    inspect: { $0 }
                )
                Issue.record("Expected startupTimeout error")
            } catch let error as AgentRestartError {
                #expect(error.localizedDescription == AgentMessageAutoResume.startupTimeout)
            }
        }
        #expect(writes.value == 0)
        try await f.cleanup()
    }

    @Test(
        "R3: Human preemption during invocation inspection or input-gate queueing persists revocation across Host restarts",
        arguments: ["during-invocation", "while-queued"]
    )
    func humanPreemptionDuringInvocationOrQueueingPersistsRevocationAcrossRestarts(stage: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let role = OrbieStore(paths: f.paths, hostID: f.hostID)
        let directory = try await role.prepareDirectory()
        let creation = UUID()
        let pane = try f.create(creation, pluginID: "antigravity", title: "Orbie", directory: directory)
        let original = try #require(try await f.catalog.snapshot(refresh: true).first)
        let retryID = UUID()
        var message = AgentMessage(instance: original, text: "Check", now: Date(timeIntervalSince1970: 199))
        message.status = .failed
        message.completedAt = Date(timeIntervalSince1970: 200)
        message.nativeEvent = .init(kind: .submitted, nativeTurnID: UUID().uuidString, transcriptPath: "/turn.db", text: "")
        message.issue = "UNAUTHENTICATED (code 401): Authentication expired. Please log back in."
        message.recovery = .init(retryMessageID: retryID, phase: .failed, detail: AgentMessageAutoResume.startupTimeout)
        let messages = await f.interaction.store
        try await messages.insert(message)

        f.observations[0].processID += 1
        let resumedPID = f.observations[0].processID
        f.observations[0].processRuntimeID = "\(getuid()):\(resumedPID):208:123456"
        f.observations[0].conversationID = ""
        let resumed = try #require(try await f.catalog.snapshot(refresh: true).first)
        var record = OrbieRecord(hostID: f.hostID)
        record.creation = .init(id: creation, pluginID: "antigravity", providerID: nil, directory: directory, pane: pane)
        record.enabled = true
        record.messageIDs = [message.id]
        record.binding = resumed
        try await role.save(record)

        let paths = [f.paths.ctrlxRoot.path, f.paths.orbieDirectory.deletingLastPathComponent().path, directory]
        var pinned: [String: [String: Any]] = [:]
        for path in paths {
            let id = try #require(await RoomDirectoryClient.liveValue.folderTrustIdentity(path))
            pinned[path] = ["device": id.device, "inode": id.inode]
        }
        let attemptsFile = f.paths.orbieStateRoot.appendingPathComponent("automatic-resume.json")
        let attempt: [String: Any] = [
            "agentID": ["hostID": original.hostID.uuidString, "paneID": pane.paneID.uuidString],
            "pluginID": "antigravity",
            "conversationID": original.conversationID,
            "messageID": message.id.uuidString,
            "notStarted": false,
            "originalProcessRuntimeID": original.processRuntimeID,
            "workingDirectory": directory,
            "folderIdentities": pinned,
            "launchToken": retryID.uuidString,
        ]
        try FileManager.default.createDirectory(at: f.paths.orbieStateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: [attempt]).write(to: attemptsFile)

        // First Host boot: startup folder trust is armed, then preempted by human input before `gate.workflow` runs its closure.
        let firstBoot = AgentMessageAutoResume(file: attemptsFile, store: messages, orbiePaths: f.paths, eligible: { _ in true }, restart: { _, _, _ in }, onFailure: { _ in })
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [AgentMessageAutoResume.launchTokenEnvKey: retryID.uuidString] }
        } operation: {
            await firstBoot.prepareStartupFolderTrust(orbie: role)
        }
        let startup = try #require(await firstBoot.takeStartupFolderTrust())
        let process = try #require(AgentProcessBinding(
            paneID: resumed.paneID, workspacePane: pane,
            detected: .init(path: directory, pluginID: "antigravity", processIDs: [String(resumed.processID)]),
            runtimeID: { _ in resumed.processRuntimeID }
        ))
        let gate = f.gate
        let claim = gate.claim(paneID: resumed.paneID)
        let sends = LockIsolated(0)
        let blockerTask = LockIsolated<Task<Void, Error>?>(nil)
        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                if stage == "during-invocation" {
                    // Human input arrives while reading process arguments, before entering `gate.workflow`.
                    _ = gate.admitEdit(paneID: resumed.paneID)
                } else {
                    // Hold the pane queue briefly and inject human input while `gate.workflow` is queued.
                    blockerTask.setValue(Task {
                        try await gate.human(paneID: resumed.paneID, editsInput: true) {
                            try await Task.sleep(for: .milliseconds(30))
                        }
                    })
                    try await Task.sleep(for: .milliseconds(5))
                }
                return .init(executable: "/bin/agy", arguments: standaloneAgyArgs + ["--conversation", original.conversationID], version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            do {
                _ = try await AgentPromptAction.handleIfPresent(
                    original: original,
                    provider: agyCore,
                    pending: [.trustFolder],
                    authorizeFolder: {
                        try await firstBoot.claimFolderTrust(for: startup.message, process: $0, orbie: role, startup: startup)
                    },
                    verifyFolder: {
                        try await firstBoot.verifyFolderTrust(for: startup.message, process: $0, orbie: role, startup: startup)
                    },
                    onRevoke: { action in
                        if action == .trustFolder {
                            await firstBoot.revokeFolderTrust(for: startup.message)
                        }
                    },
                    gate: gate,
                    claim: claim,
                    validate: { },
                    capture: {
                        .init(binding: process, directory: directory, terminal: agyMenu(directory: directory))
                    },
                    send: { _, _, inputClaim, _ in
                        try gate.perform(inputClaim) { sends.withValue { $0 += 1 } }
                    }
                )
                Issue.record("Expected human-input claim rejection")
            } catch is AgentWorkflowError {
                // Expected claim invalidation.
            }
        }
        try await blockerTask.value?.value
        #expect(sends.value == 0)

        // Second Host boot: persisted revocation must prevent re-arming startup folder trust.
        let secondBoot = AgentMessageAutoResume(file: attemptsFile, store: messages, orbiePaths: f.paths, eligible: { _ in true }, restart: { _, _, _ in }, onFailure: { _ in })
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].environment = { _, _ in [AgentMessageAutoResume.launchTokenEnvKey: retryID.uuidString] }
        } operation: {
            await secondBoot.prepareStartupFolderTrust(orbie: role)
        }
        #expect(await secondBoot.takeStartupFolderTrust() == nil)
        try await f.cleanup()
    }

    @Test("R9: Menu change during async verifyFolder blocks confirmation with zero writes and revokes folder trust")
    func menuChangeDuringAsyncVerifyFolderBlocksConfirmation() async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-r9-verify-\(UUID())")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let binding = try #require(AgentProcessBinding(
            paneID: "%1", workspacePane: workspace,
            detected: .init(path: project.path, pluginID: "antigravity", processIDs: ["99"]),
            runtimeID: { _ in "rt-r9" }
        ))
        let original = AgentWorkflowInstance(
            hostID: UUID(), pluginID: "antigravity", processID: 99, processRuntimeID: "rt-r9",
            workspacePane: workspace, paneID: "%1", conversationID: "",
            displayName: "Agy", workingDirectory: project.path, capabilities: nil, readiness: .unavailable
        )
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%1")
        let menuChanged = LockIsolated(false)
        let revoked = LockIsolated(false)
        let writes = LockIsolated(0)
        try await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/agy", arguments: standaloneAgyArgs, version: "1.6.4", processVersion: "1.6.4")
            }
        } operation: {
            let handled = try await AgentPromptAction.handleIfPresent(
                original: original,
                provider: agyCore,
                pending: [.trustFolder],
                resuming: false,
                folderTrustMode: .fresh,
                authorizeFolder: { _ in true },
                verifyFolder: { _ in
                    // Screen text switches to `> No, exit` with identical cursor/size/alt-screen/command
                    // while async `verifyFolder` is awaiting.
                    menuChanged.setValue(true)
                    return true
                },
                onRevoke: { action in
                    if action == .trustFolder {
                        revoked.setValue(true)
                    }
                },
                gate: gate,
                claim: claim,
                validate: { },
                capture: {
                    let terminal = menuChanged.value
                        ? agyMenu(directory: project.path, selectedYes: false, selectedNo: true)
                        : agyMenu(directory: project.path, selectedYes: true, selectedNo: false)
                    return .init(binding: binding, directory: project.path, terminal: terminal)
                },
                send: { _, _, inputClaim, _ in
                    try gate.perform(inputClaim) { writes.withValue { $0 += 1 } }
                }
            )
            #expect(handled == nil)
        }
        #expect(revoked.value)
        #expect(writes.value == 0)
    }

    @Test("Live Fork prompt launch uses .resume when a forked session was pre-created (e.g. Codex cross-account) and preserves it across preparation transforms")
    func forkPromptLaunchContextDistinguishesCrossAccountCreatedSessionFromNativeFork() throws {
        let sourceID = UUID().uuidString
        let newID = UUID().uuidString
        let project = "/Users/dev/project"

        let created = AgentForkCreatedSession(
            pluginID: "codex",
            targetAccountLabel: "acct-2",
            targetConfigRoot: "/Users/dev/.codex-2",
            targetUsesDefaultRoot: false,
            sessionID: newID,
            projectPath: project,
            recoveryCommand: "codex resume \(newID)"
        )
        let crossAccountLaunch = AgentForkLaunch(
            command: LaunchCommand(
                command: "/opt/homebrew/bin/codex",
                args: ["resume", newID, "-C", project, "-c", #"model_provider="openai""#, "--dangerously-bypass-hook-trust"]
            ),
            unsetEnvironment: ["OPENAI_API_KEY"],
            createdSession: created,
            expectedConversationID: newID
        )
        let crossPrep = RoomLaunchPreparation(workingDirectory: project, fork: crossAccountLaunch)
        #expect(crossPrep.hasCreatedSession)
        let crossContext = try #require(AppCoordinator.forkPromptLaunch(
            pluginID: "codex",
            preparation: crossPrep,
            agentLaunchPresent: true
        ))
        #expect(crossContext.pluginID == "codex")
        #expect(crossContext.directory == project)
        #expect(crossContext.mode == .resume(conversationID: newID))

        let withExtraEnv = crossPrep.addingLaunchEnvironment(["CTRLX_TEST": "1"])
        #expect(withExtraEnv.hasCreatedSession)
        #expect(AppCoordinator.forkPromptLaunch(
            pluginID: "codex",
            preparation: withExtraEnv,
            agentLaunchPresent: true
        )?.mode == .resume(conversationID: newID))

        #if os(macOS)
            let vaultArgs = VaultLaunchSpec.buildProxyArguments(
                pluginID: "codex",
                providerID: "custom-api",
                expectURL: "https://api.example.com",
                envKey: "CUSTOM_KEY",
                baseURLEnvKey: nil,
                unsetKeys: ["OPENAI_API_KEY"],
                targetCommand: "/opt/homebrew/bin/codex",
                targetArguments: ["resume", newID, "-C", project]
            )
            let vaultForkLaunch = AgentForkLaunch(
                command: LaunchCommand(command: "/Applications/CtrlX.app/Contents/Helpers/CtrlXVault", args: vaultArgs),
                createdSession: created,
                expectedConversationID: newID
            )
            let vaultPrep = RoomLaunchPreparation(workingDirectory: project, fork: vaultForkLaunch)
                .withVaultStatusFile("/tmp/ctrlx-vault-status.json")
            #expect(vaultPrep.hasCreatedSession)
            #expect(AppCoordinator.forkPromptLaunch(
                pluginID: "codex",
                preparation: vaultPrep,
                agentLaunchPresent: true
            )?.mode == .resume(conversationID: newID))
        #endif

        let sameAccountLaunch = AgentForkLaunch(
            command: LaunchCommand(
                command: "/opt/homebrew/bin/codex",
                args: ["fork", sourceID, "-C", project, "--dangerously-bypass-hook-trust"]
            ),
            expectedConversationID: sourceID
        )
        let samePrep = RoomLaunchPreparation(workingDirectory: project, fork: sameAccountLaunch)
        #expect(!samePrep.hasCreatedSession)
        let sameContext = try #require(AppCoordinator.forkPromptLaunch(
            pluginID: "codex",
            preparation: samePrep,
            agentLaunchPresent: true
        ))
        #expect(sameContext.mode == .fork(conversationID: sourceID))

        let agyCreated = AgentForkCreatedSession(
            pluginID: "antigravity",
            targetAccountLabel: "acct-2",
            targetConfigRoot: "/Users/dev/.gemini-2",
            targetUsesDefaultRoot: false,
            sessionID: newID,
            projectPath: project,
            recoveryCommand: "agy --conversation \(newID)"
        )
        let agyForkPrep = RoomLaunchPreparation(
            workingDirectory: project,
            fork: AgentForkLaunch(
                command: LaunchCommand(command: "/bin/agy", args: standaloneAgyArgs + ["--conversation", newID]),
                createdSession: agyCreated,
                expectedConversationID: newID
            )
        )
        let agyContext = try #require(AppCoordinator.forkPromptLaunch(
            pluginID: "antigravity",
            preparation: agyForkPrep,
            agentLaunchPresent: true
        ))
        #expect(agyContext.mode == .resume(conversationID: newID))
        #expect(agyCore.isFolderTrustLaunch(
            .init(executable: "/bin/agy", arguments: standaloneAgyArgs + ["--conversation", newID], version: "1.6.4", processVersion: "1.6.4"),
            mode: agyContext.mode,
            directory: project
        ))

        // Missing launch command or expected conversation ID never arms folder trust.
        #expect(AppCoordinator.forkPromptLaunch(
            pluginID: "codex",
            preparation: crossPrep,
            agentLaunchPresent: false
        ) == nil)
        let missingIDPrep = RoomLaunchPreparation(
            workingDirectory: project,
            fork: AgentForkLaunch(command: LaunchCommand(command: "/opt/homebrew/bin/codex", args: []))
        )
        #expect(AppCoordinator.forkPromptLaunch(
            pluginID: "codex",
            preparation: missingIDPrep,
            agentLaunchPresent: true
        ) == nil)
    }

    @Test(arguments: [
        "cross-account-resume",
        "same-account-fork",
        "cross-account-mismatched-session",
        "cross-account-unexpected-fork-subcommand",
    ])
    func codexForkMonitorAutoConfirmsCrossAccountResumeAndSameAccountFork(scenario: String) async throws {
        let root = URL(fileURLWithPath: "/tmp/cx-codex-fork-trust-\(UUID())")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceID = UUID().uuidString
        let forkedID = UUID().uuidString
        let otherID = UUID().uuidString
        let isSameAccount = scenario == "same-account-fork"

        let forkLaunch = if isSameAccount {
            AgentForkLaunch(
                command: LaunchCommand(
                    command: "/opt/homebrew/bin/codex",
                    args: ["fork", sourceID, "-C", project.path, "--dangerously-bypass-hook-trust", "--no-daemon"]
                ),
                expectedConversationID: sourceID
            )
        } else {
            AgentForkLaunch(
                command: LaunchCommand(
                    command: "/opt/homebrew/bin/codex",
                    args: [
                        "resume", forkedID, "-C", project.path,
                        "-c", #"model_provider="openai""#,
                        "-c", #"model="gpt-6.3-astra""#,
                        "-c", #"model_reasoning_effort="max""#,
                        "--dangerously-bypass-hook-trust",
                        "-c", #"otel.exporter.otlp-http.endpoint="http://127.0.0.1:24318/v1/logs""#,
                        "-c", #"otel.exporter.otlp-http.protocol="json""#,
                        "-c", #"otel.metrics_exporter="none""#,
                        "-c", "otel.log_user_prompt=false",
                    ]
                ),
                createdSession: .init(
                    pluginID: "codex",
                    targetAccountLabel: "acct-2",
                    targetConfigRoot: "/Users/dev/.codex-2",
                    targetUsesDefaultRoot: false,
                    sessionID: forkedID,
                    projectPath: project.path,
                    recoveryCommand: "codex resume \(forkedID)"
                ),
                expectedConversationID: forkedID
            )
        }

        let preparation = RoomLaunchPreparation(workingDirectory: project.path, fork: forkLaunch)
        let promptContext = try #require(AppCoordinator.forkPromptLaunch(
            pluginID: "codex",
            preparation: preparation,
            agentLaunchPresent: true
        ))

        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let trust = await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
        } operation: {
            await OrbieResumeFolderTrust.prepareLaunch(
                pluginID: promptContext.pluginID,
                mode: promptContext.mode,
                directory: promptContext.directory,
                workspace: workspace,
                paneID: "%72"
            )
        }
        try #require(trust != nil)

        let actualArgs: [String] = switch scenario {
        case "cross-account-resume":
            forkLaunch.command.args
        case "same-account-fork":
            forkLaunch.command.args
        case "cross-account-mismatched-session":
            ["resume", otherID, "-C", project.path, "--dangerously-bypass-hook-trust"]
        case "cross-account-unexpected-fork-subcommand":
            ["fork", forkedID, "-C", project.path, "--dangerously-bypass-hook-trust"]
        default:
            []
        }

        let binding = try #require(AgentProcessBinding(
            paneID: "%72",
            workspacePane: workspace,
            detected: .init(path: project.path, pluginID: "codex", processIDs: ["92892"]),
            runtimeID: { _ in "fork-rt" }
        ))
        let gate = AgentWorkflowInputGate(), claim = gate.claim(paneID: "%72")
        let writes = LockIsolated(0)
        await withDependencies {
            $0[RoomDirectoryClient.self] = .liveValue
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/opt/homebrew/bin/codex", arguments: actualArgs)
            }
        } operation: {
            let monitor = AgentPromptMonitor(
                hostID: UUID(), gate: gate, timeout: .milliseconds(250), pollInterval: .milliseconds(5),
                provider: { _ in codexCore },
                capture: { _ in
                    .init(binding: binding, directory: "/private" + project.path, terminal: codexMenu(project.path))
                },
                validate: { _ in },
                send: { action, _, inputClaim, checkWrite in
                    #expect(action == .trustFolder)
                    try gate.perform(inputClaim) {
                        try checkWrite()
                        writes.withValue { $0 += 1 }
                    }
                },
                onFailure: { error in Issue.record("Unexpected failure: \(error)") }
            )
            monitor.start(
                workspace: workspace,
                directory: promptContext.directory,
                claim: claim,
                previousRuntime: nil,
                pluginID: promptContext.pluginID,
                folderTrust: trust
            )
            await monitor.wait(paneID: "%72")
            await monitor.shutdown()
        }

        let shouldConfirm = scenario == "cross-account-resume" || scenario == "same-account-fork"
        #expect(writes.value == (shouldConfirm ? 1 : 0))
    }
}

private actor StubHandoffExporter: AgentContextExporting, AgentWorkflowProviding {
    let pluginID: String
    let conversationID: String

    init(pluginID: String, conversationID: String) {
        self.pluginID = pluginID
        self.conversationID = conversationID
    }

    func exportHandoffHistory(sessionID _: String, projectPath _: String, invocation _: AgentResumeInvocation?, afterCursor _: String?) async throws -> AgentHandoffExport {
        AgentHandoffExport(
            pluginID: pluginID,
            conversationID: conversationID,
            items: [
                .init(id: "u1", sequence: 1, kind: .userMessage, role: .user, text: "Implement feature", timestamp: Date(timeIntervalSince1970: 100)),
                .init(id: "a1", sequence: 2, kind: .assistantMessage, role: .assistant, text: "Done", timestamp: Date(timeIntervalSince1970: 101)),
            ],
            evidence: AgentHandoffFileEvidence(path: "/fixture/rollout.jsonl", byteCount: 256, modifiedAt: Date(timeIntervalSince1970: 101), contentSHA256: "abc123")
        )
    }

    nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: [])
    }

    nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(prompt: "> ")
    }

    nonisolated func workflowTranscript(conversationID _: String, nativeTurnID _: String, prompt _: String, candidate _: String) -> any AgentWorkflowTranscriptParser {
        fatalError("Not used")
    }

    func initialize(_: PluginEnv, host _: any PluginHost) async throws { }
    func handleIngress(_: IngressFrame) async -> PluginEvent? {
        nil
    }

    func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }
    func refreshProjects() async { }
    func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
        LaunchCommand(command: pluginID, args: [])
    }

    func install(configRoot _: String?) async throws -> InstallResult {
        .alreadyInstalled
    }

    func uninstall(configRoot _: String?) async throws { }
    func installStatus(configRoot _: String?) async -> PluginInstallStatus {
        .notInstalled
    }

    func applySettings(_: Data) async -> SettingsResult {
        .applied
    }

    func shutdown() async { }
}
