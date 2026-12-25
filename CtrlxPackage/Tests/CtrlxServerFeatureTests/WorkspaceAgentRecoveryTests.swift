import AntigravityPluginCore
import CodexPluginCore
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
#if os(macOS)
    import CtrlxVaultProtocol
#endif
import Dependencies
import Foundation
import OpenCodePluginCore
import PiPluginCore
import Synchronization
import Testing
@testable import CtrlxServerFeature

@MainActor
struct WorkspaceAgentRecoveryTests {
    @Test("HK's Antigravity snapshot automatically resumes across patch updates without replaying input", arguments: ["1.5.30", "1.5.28"])
    func antigravityPatchUpdate(current: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let fixture = Fixture(agentCore: core)
        let id = UUID().uuidString
        let invocation = AgentResumeInvocation(
            executable: "/fixture/agy",
            arguments: ["--model", "gemini-4-neon-low", "--effort", "xhigh", "--conversation", id, "Do not replay"],
            configurationRoots: ["ANTIGRAVITY_GEMINI_DIR": "/fixture/gemini"], providerID: "cli", version: "1.5.29", processVersion: "1.5.29"
        )
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = try await core.recoveryDescriptor(sessionID: id, projectPath: "/project", invocation: invocation)
        fixture.version = current
        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { root, actual in
                #expect(root == "/fixture/gemini" && actual == id)
            }
            $0[ProcessRunner.self].run = { executable, arguments, environment, _ in
                #expect(executable == "/fixture/agy" && arguments == ["--version"])
                #expect(environment?["ANTIGRAVITY_GEMINI_DIR"] == "/fixture/gemini")
                return .init(exitCode: 0, stdout: Data(current.utf8), stderr: Data())
            }
        } operation: {
            _ = try await fixture.run(.automatic)
            #expect(fixture.launches.count == 1 && fixture.launches.first?.kind == .resume)
            let command = try #require(fixture.commands.first ?? nil)
            #expect(command.command.args.suffix(6) == ["--model", "gemini-4-neon-low", "--effort", "xhigh", "--conversation", id])
            #expect(!command.command.args.contains("Do not replay"))
            try fixture.identify()
            #expect(try await fixture.run(.reconcile).isEmpty)
            #expect(try await fixture.run(.automatic).isEmpty)
            #expect(fixture.launches.count == 1)
        }
    }

    @Test("Periodic reconciliation retains the real rejection cause until an explicit retry")
    func retainsResumeFailure() async throws {
        let fixture = Fixture()
        fixture.version = "unsupported-version"
        let recovery = fixture.recovery
        let failure = try #require(try await fixture.run(.automatic, using: recovery).first)
        #expect(failure.reason.contains("CLI changed"))
        for _ in 0..<2 {
            let reconciled = try #require(try await fixture.run(.reconcile, using: recovery).first)
            #expect(reconciled.reason == failure.reason)
            #expect(reconciled.canResume && reconciled.blocksInput)
            #expect(fixture.launches.isEmpty)
        }
        fixture.version = "verified-fixture"
        _ = try await fixture.run(.automatic, using: recovery)
        #expect(fixture.launches.count == 1)
        try fixture.identify()
        #expect(try await fixture.run(.reconcile, using: recovery).isEmpty)
    }

    @Test("A new recovery journal cannot inherit an earlier attempt's error")
    func failureBelongsToAttempt() async throws {
        let fixture = Fixture()
        fixture.version = "unsupported-version"
        let recovery = fixture.recovery
        _ = try await fixture.run(.automatic, using: recovery)
        fixture.snapshot.recovery?.id = UUID()
        let failure = try #require(try await fixture.run(.reconcile, using: recovery).first)
        #expect(failure.reason == "Conversation is saved. Choose Resume to reopen it.")
        #expect(fixture.launches.isEmpty)
    }

    @Test("A transient capture failure retains explicit Resume, without silently launching stale state")
    func retainedCaptureFailure() async throws {
        let fixture = Fixture()
        fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = "Identity unavailable at capture"
        let original = fixture.pane.agent
        let failure = try #require(try await fixture.run(.automatic).first)
        #expect(failure.canResume && failure.canUseShell && fixture.launches.isEmpty)
        #expect(fixture.pane.agent == original)
        _ = try await fixture.run(.resume(fixture.pane.id))
        #expect(fixture.launches.count == 1)
        #expect(fixture.commands.first??.command.args == ["resume", original?.sessionID ?? ""])
    }

    @Test("Missing saved identity explains manual history recovery instead of promising a live process", arguments: ["Waiting for verified Agent process identity.", "The Agent CLI was updated or removed while this session was running. Restart the Agent and resume this conversation."])
    func missingDescriptor(reason: String) async throws {
        let fixture = Fixture()
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = nil
        fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = reason
        let failure = try #require(try await fixture.run(.automatic).first)
        #expect(!failure.canResume && failure.canUseShell && fixture.launches.isEmpty)
        #expect(failure.reason.hasPrefix("No verified conversation was saved"))
        #expect(failure.reason.contains("Last capture:"))
    }

    @Test("A separately saved identity offers durable manual Resume, including linked windows")
    func savedIdentityRecovery() async throws {
        let fixture = Fixture()
        let saved = try fixture.loseDescriptor()
        var linked = fixture.snapshot.sessions[0]
        linked.id = UUID()
        linked.runtimeID = "$2"
        linked.name = "linked"
        linked.windows[0].index = 7
        fixture.snapshot.sessions.append(linked)
        fixture.recoverySource = { sessions, window, pane in
            #expect(sessions == Set(fixture.snapshot.sessions.map(\.id)))
            #expect(window == linked.windows[0].id && pane == saved.workspaceIdentity?.paneID)
            return saved
        }
        let failure = try #require(try await fixture.run(.automatic).first)
        #expect(failure.canResume && failure.canUseShell && failure.blocksInput)
        #expect(failure.reason.contains("startup options and Provider selection were not saved"))
        #expect(fixture.launches.isEmpty)
        #expect(fixture.pane.agent?.sessionID == saved.sessionID)
        #expect(fixture.pane.agent?.executable == nil && fixture.pane.agent?.arguments == [])
        try fixture.snapshot.validate()
        // Reload the persisted descriptor and prove it never gains automatic permission.
        fixture.snapshot = try JSONDecoder().decode(WorkspaceRecoverySnapshot.self, from: JSONEncoder().encode(fixture.durable))
        fixture.recoverySource = { _, _, _ in
            Issue.record("A recovered descriptor must not rediscover a different history root")
            return nil
        }
        for intent in [WorkspaceAgentRecoveryIntent.automatic, .reconcile] {
            #expect(try await fixture.run(intent).first?.reason == failure.reason)
            #expect(fixture.launches.isEmpty)
        }
        _ = try await fixture.run(.resume(fixture.pane.id))
        #expect(fixture.launches.count == 1)
        #expect(fixture.commands.first??.command.args == ["resume", saved.sessionID])
        try fixture.identify()
        #expect(try await fixture.run(.reconcile).isEmpty)
    }

    @Test("Missing native history remains retryable and periodic reconciliation does not rescan it")
    func missingSavedHistory() async throws {
        let fixture = Fixture()
        let saved = try fixture.loseDescriptor()
        var lookups = 0
        fixture.recoverySource = { _, _, _ in lookups += 1
            return saved
        }
        await fixture.core.setHistoryAvailable(false)
        let recovery = fixture.recovery
        let (updated, failures) = try await recovery.recover(fixture.snapshot, result: fixture.result, intent: .automatic, save: { $0 })
        let failure = try #require(failures.first)
        #expect(!failure.canResume && failure.canUseShell && failure.canRetry)
        #expect(failure.reason == "History unavailable")
        #expect(updated.sessions[0].windows[0].panes[0].agent == nil && fixture.launches.isEmpty)
        let (_, reconciled) = try await recovery.recover(updated, result: fixture.result, intent: .reconcile, save: { $0 })
        #expect(reconciled.first?.reason == failure.reason)
        #expect(lookups == 1)
        await fixture.core.setHistoryAvailable(true)
        let (_, retried) = try await recovery.recover(updated, result: fixture.result, intent: .automatic, save: { $0 })
        #expect(retried.first?.canResume == true)
        #expect(lookups == 2 && fixture.launches.isEmpty)
    }

    @Test("Failed persistence never exposes or launches a reconstructed descriptor")
    func savedIdentityWriteFailure() async throws {
        let fixture = Fixture()
        let saved = try fixture.loseDescriptor()
        fixture.recoverySource = { _, _, _ in saved }
        fixture.failSave = true
        let failure = try #require(try await fixture.run(.resume(fixture.pane.id)).first)
        #expect(failure.reason == "Disk full" && !failure.canResume)
        #expect(fixture.pane.agent == nil && fixture.durable.sessions[0].windows[0].panes[0].agent == nil)
        #expect(fixture.launches.isEmpty)
    }

    @Test("Live panes, plain shells and explicit Use Shell never resurrect a saved identity", arguments: ["live", "shell", "use-shell", "existing-descriptor"])
    func skipSavedIdentity(scenario: String) async throws {
        let fixture = Fixture()
        if scenario != "existing-descriptor" {
            _ = try fixture.loseDescriptor()
        }
        if scenario == "live" {
            fixture.state.isDead = false
        }
        if scenario == "shell" {
            fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = nil
        }
        fixture.recoverySource = { _, _, _ in
            Issue.record("This pane must not consult saved identities")
            return nil
        }
        _ = try await fixture.run(scenario == "use-shell" ? .useShell(fixture.pane.id) : .automatic)
        if scenario == "live" {
            #expect(fixture.launches.isEmpty)
        }
        if scenario == "shell" || scenario == "use-shell" {
            #expect(fixture.commands.count == 1 && fixture.commands[0] == nil)
        }
    }

    @Test("A terminal started during history lookup is kept without recording or launching stale recovery")
    func changedDuringHistoryLookup() async throws {
        let fixture = Fixture()
        let saved = try fixture.loseDescriptor()
        fixture.recoverySource = { _, _, _ in
            fixture.state.isDead = false
            return saved
        }
        let failure = try #require(try await fixture.run(.automatic).first)
        #expect(!failure.canResume && !failure.blocksInput)
        #expect(failure.reason.contains("terminal changed"))
        #expect(fixture.pane.agent == nil && fixture.launches.isEmpty)
    }

    @Test("Automatic recovery reevaluates old warnings against the selected launch executable")
    func rechecksCurrentExecutable() async throws {
        let fixture = Fixture(verified: false)
        await fixture.core.useCurrentVersionPolicy()
        var checked: [String] = []
        let recovery = WorkspaceAgentRecovery(
            core: { _ in fixture.core }, mode: { .layoutAndAgents }, refresh: { },
            version: { executable in checked.append(executable)
                return "current-verified"
            }, directoryExists: { _ in true }, inspect: { _ in fixture.state },
            launch: { _, _, record, _ in fixture.launches.append(record) }
        )
        _ = try await recovery.recover(fixture.snapshot, result: fixture.result, intent: .automatic, save: { $0 })
        #expect(checked == ["/replacement/agent"])
        #expect(fixture.launches.count == 1)
    }

    @Test("Visible split and detached panes resume before hidden tabs; focused pane goes first")
    func visibleLaunchOrder() async throws {
        let fixture = Fixture()
        var source = fixture.snapshot
        func window(_ index: Int, panes: Int) -> WorkspaceRecoveryWindow {
            var window = source.sessions[0].windows[0]
            window.id = UUID()
            window.index = index
            window.runtimeID = "@\(index)"
            window.panes = (0..<panes).map { offset in
                var pane = fixture.pane
                pane.id = UUID()
                pane.runtimeID = "%\(index * 10 + offset)"
                return pane
            }
            window.selectedPaneID = window.panes.last?.id
            let leaves = window.panes.map { WorkspaceRecoveryLayout.pane($0.id, width: 50, height: 30) }
            window.layout = leaves.count == 1 ? leaves[0] : .horizontal(leaves, width: 101, height: 30)
            return window
        }
        let hidden = window(0, panes: 1)
        let left = window(1, panes: 2)
        let right = window(2, panes: 1)
        let detached = window(3, panes: 1)
        var background = source.sessions[0]
        background.id = UUID()
        background.name = "background"
        background.runtimeID = "$2"
        background.windows = [detached]
        background.selectedWindowID = detached.id
        var selected = source.sessions[0]
        selected.windows = [hidden, left, right]
        selected.selectedWindowID = left.id
        source.sessions = [background, selected]
        source.scenes = [
            .init(id: UUID(), isMain: true, sessions: [
                .init(
                    sessionID: selected.id,
                    sessionName: selected.name,
                    layout: .init(rightSide: [.window(index: 2)], selectedLeft: .window(index: 1), selectedRight: .window(index: 2)),
                    windowIDs: [0: hidden.id, 1: left.id, 2: right.id],
                    ownedWindowIDs: [hidden.id, left.id, right.id],
                    focusedRight: true
                ),
            ], selectedSessionID: selected.id),
            .init(id: UUID(), isMain: false, sessions: [
                .init(
                    sessionID: background.id,
                    sessionName: background.name,
                    layout: .init(selectedLeft: .window(index: 3)),
                    windowIDs: [3: detached.id],
                    ownedWindowIDs: [detached.id],
                    focusedRight: false
                ),
            ], selectedSessionID: background.id),
        ]
        let panes = source.sessions.flatMap(\.windows).flatMap(\.panes)
        source.recovery?.pendingAgentPaneIDs = Set(panes.map(\.id))
        try source.validate()
        let result = WorkspaceTmuxRestoreResult(state: .init(serverID: "new", sessions: source.sessions), failures: [], createdPaneIDs: [])
        var launched: [UUID] = []
        let recovery = WorkspaceAgentRecovery(
            core: { _ in fixture.core }, mode: { .layoutAndAgents }, refresh: { }, version: { _ in "verified-fixture" },
            directoryExists: { _ in true },
            inspect: { runtime in
                let pane = try #require(panes.first { $0.runtimeID == runtime })
                return .init(identity: pane.id, isDead: true, isPlaceholder: true)
            },
            launch: { _, pane, _, _ in launched.append(pane.id) }
        )
        _ = try await recovery.recover(source, result: result, intent: .automatic, save: { $0 })
        #expect(launched == [right.panes[0].id, left.panes[1].id, left.panes[0].id, detached.panes[0].id, hidden.panes[0].id])

        // A Viewer scene cannot prioritize a coincidentally equal local identity.
        source.scenes = [source.scenes[0]]
        source.scenes[0].selectedHostID = "remote-host"
        #expect(WorkspaceAgentRecovery.orderedTargets(in: source).map { $0.2.id } == panes.map(\.id))
    }

    private actor Core: AgentSessionResuming {
        var currentVersionPolicy = false
        var historyAvailable = true
        func setHistoryAvailable(_ available: Bool) {
            historyAvailable = available
        }

        func useCurrentVersionPolicy() {
            currentVersionPolicy = true
        }

        func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
            if currentVersionPolicy {
                return currentVersion == "current-verified" ? nil : "Unsupported current version"
            }
            if let reason = descriptor.automaticResumeUnavailableReason {
                return reason
            }
            return currentVersion == descriptor.cliVersion ? nil : "The Agent CLI changed or is unavailable. Choose Resume to reopen it explicitly."
        }

        func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) throws -> AgentResumeDescriptor {
            #expect(invocation == nil)
            guard historyAvailable else { throw WorkspaceRecoveryError("History unavailable") }
            return AgentResumeDescriptor(pluginID: "codex", sessionID: sessionID, projectPath: projectPath, configurationRoot: "/fixture/config", usesDefaultConfiguration: false)
        }

        func commandForResume(_ descriptor: AgentResumeDescriptor) -> AgentForkLaunch {
            AgentForkLaunch(command: LaunchCommand(command: currentVersionPolicy ? "/replacement/agent" : "/fixture/agent", args: ["resume", descriptor.sessionID]))
        }

        func initialize(_ env: PluginEnv, host: any PluginHost) { }
        func handleIngress(_ frame: IngressFrame) -> PluginEvent? {
            nil
        }

        func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) { }
        func refreshProjects() { }
        func commandForLaunch(projectPath: String) -> LaunchCommand? {
            nil
        }

        func install(configRoot: String?) throws -> InstallResult {
            throw WorkspaceRecoveryError("Not used")
        }

        func uninstall(configRoot: String?) { }
        func installStatus(configRoot: String?) -> PluginInstallStatus {
            .notInstalled
        }

        func applySettings(_ raw: Data) -> SettingsResult {
            .applied
        }

        func shutdown() { }
    }

    @MainActor
    final private class Fixture {
        var snapshot = WorkspaceRecoveryStoreTests.snapshot()
        var mode = WorkspaceRecoveryMode.layoutAndAgents
        var enabled = true
        var failSave = false
        var uncertainLaunch = false
        var directoryAvailable = true
        var version: String? = "verified-fixture"
        var launches: [WorkspaceRecoveryAgentLaunch] = []
        var commands: [AgentForkLaunch?] = []
        var state: WorkspaceRecoveryAgentPane
        var durable: WorkspaceRecoverySnapshot
        let core = Core()
        let agentCore: (any AgentSessionResuming)?
        var recoverySource: (Set<UUID>, UUID, UUID) async throws -> AgentForkSource? = { _, _, _ in nil }

        init(verified: Bool = true, agentCore: (any AgentSessionResuming)? = nil) {
            self.agentCore = agentCore
            let paneID = snapshot.sessions[0].windows[0].panes[0].id
            snapshot.sessions[0].windows[0].panes[0].agent = AgentResumeDescriptor(
                pluginID: "codex", sessionID: UUID().uuidString, projectPath: "/tmp", configurationRoot: "/fixture/config", usesDefaultConfiguration: false,
                executable: "/fixture/agent", cliVersion: "verified-fixture",
                automaticResumeUnavailableReason: verified ? nil : "Unverified CLI version"
            )
            snapshot.recovery = .init(bootID: "new-boot", pendingAgentPaneIDs: [paneID])
            self.state = .init(identity: paneID, isDead: true, isPlaceholder: true)
            self.durable = snapshot
        }

        var pane: WorkspaceRecoveryPane {
            snapshot.sessions[0].windows[0].panes[0]
        }

        var result: WorkspaceTmuxRestoreResult {
            .init(state: .init(serverID: "new-server", sessions: snapshot.sessions), failures: [], createdPaneIDs: [])
        }

        var recovery: WorkspaceAgentRecovery {
            WorkspaceAgentRecovery(core: { _ in self.enabled ? self.agentCore ?? self.core : nil }, mode: { self.mode }, refresh: { }, version: { _ in self.version }, directoryExists: { _ in self.directoryAvailable }, inspect: { _ in self.state }, recoverySource: recoverySource, launch: { runtime, pane, record, command in
                #expect(self.durable.recovery?.agentLaunches[pane.id] == record, "A launch must already be durable")
                #expect(record.runtimePaneID == runtime)
                self.launches.append(record)
                self.commands.append(command)
                self.state.isDead = false
                self.state.launchID = record.id
                if self.uncertainLaunch {
                    throw WorkspaceRecoveryError("Connection lost after launch")
                }
            })
        }

        func run(_ intent: WorkspaceAgentRecoveryIntent, using recovery: WorkspaceAgentRecovery? = nil) async throws -> [WorkspaceRecoveryFailure] {
            let (updated, failures) = try await (recovery ?? self.recovery).recover(snapshot, result: result, intent: intent) { proposed in
                if self.failSave {
                    throw WorkspaceRecoveryError("Disk full")
                }
                self.durable = proposed
                return proposed
            }
            snapshot = updated
            return failures
        }

        func identify() throws {
            let agent = try #require(pane.agent)
            state.source = try #require(AgentForkSource(pane: PaneState(paneId: pane.runtimeID, sessionName: "project", tmuxWindowId: "@1", currentPath: agent.projectPath, agentSession: .init(paneId: pane.runtimeID, pluginID: agent.pluginID), claudeSessionID: agent.sessionID)))
        }

        func loseDescriptor() throws -> AgentForkSource {
            let session = snapshot.sessions[0]
            let window = session.windows[0]
            var state = PaneState(paneId: "%old", sessionName: "old-name", tmuxWindowId: "@old", currentPath: pane.directory, agentSession: .init(paneId: "%old", pluginID: "codex"), claudeSessionID: pane.agent?.sessionID)
            state.workspaceIdentity = .init(serverID: "old-server", sessionID: session.id, windowID: window.id, paneID: pane.id)
            let saved = try #require(AgentForkSource(pane: state))
            snapshot.sessions[0].windows[0].panes[0].agent = nil
            snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = "The old CLI was removed."
            durable = snapshot
            return saved
        }
    }

    @Test("Accepted or uncertain launch is reconciled without ever starting a second process", arguments: [false, true])
    func uncertainLaunch(uncertain: Bool) async throws {
        let fixture = Fixture()
        fixture.uncertainLaunch = uncertain
        #expect(try await fixture.run(.automatic).count == 1)
        #expect(fixture.launches.count == 1)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs == [fixture.pane.id])
        #expect(try await fixture.run(.automatic).count == 1)
        #expect(fixture.launches.count == 1)
        try fixture.identify()
        #expect(try await fixture.run(.reconcile).isEmpty)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
        #expect(fixture.launches.count == 1)
    }

    @Test("Missing directories retain their path and retry action during reconciliation", arguments: [false, true])
    func missingDirectory(asShell: Bool) async throws {
        let fixture = Fixture()
        if asShell {
            fixture.snapshot.sessions[0].windows[0].panes[0].agent = nil
        }
        fixture.directoryAvailable = false
        let source = fixture.snapshot
        for intent in [WorkspaceAgentRecoveryIntent.automatic, .reconcile, .automatic] {
            let failure = try #require(try await fixture.run(intent).first)
            #expect(failure.reason == "The original working directory is unavailable: \(fixture.pane.directory)")
            #expect(failure.blocksInput)
            #expect(failure.canRetry == asShell)
            #expect(failure.canResume == !asShell)
            #expect(fixture.launches.isEmpty)
            #expect(fixture.snapshot == source)
        }
        fixture.directoryAvailable = true
        _ = try await fixture.run(.automatic)
        #expect(fixture.launches.count == 1)
        #expect(fixture.launches.first?.kind == (asShell ? .shell : .resume))
    }

    @Test("Ordinary shell retry works without an Agent plugin and does not duplicate an uncertain launch", arguments: [false, true])
    func plainShell(uncertain: Bool) async throws {
        let fixture = Fixture()
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = nil
        fixture.mode = .layoutOnly
        fixture.enabled = false
        fixture.uncertainLaunch = uncertain
        let waiting = try #require(try await fixture.run(.reconcile).first)
        #expect(waiting.canRetry && waiting.blocksInput)
        #expect(!waiting.canResume && !waiting.canUseShell)
        #expect(fixture.launches.isEmpty)
        let failures = try await fixture.run(.automatic)
        #expect(failures.isEmpty == !uncertain)
        #expect(fixture.commands.count == 1 && fixture.commands[0] == nil)
        #expect(fixture.launches.first?.kind == .shell)
        #expect(try await fixture.run(.reconcile).isEmpty)
        #expect(try await fixture.run(.automatic).isEmpty)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
        #expect(fixture.launches.count == 1)
    }

    @Test("A manually started process in a pending shell is preserved, even while its old directory is missing")
    func keepManualShell() async throws {
        let fixture = Fixture()
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = nil
        fixture.state.isDead = false
        fixture.directoryAvailable = false
        let failure = try #require(try await fixture.run(.automatic).first)
        #expect(failure.keepCurrentTerminal && failure.canUseShell)
        #expect(!failure.blocksInput && !failure.canRetry)
        #expect(fixture.launches.isEmpty)
        #expect(try await fixture.run(.useShell(fixture.pane.id)).isEmpty)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
        #expect(try await fixture.run(.automatic).isEmpty)
        #expect(fixture.launches.isEmpty)
    }

    @Test("Linked sessions share one Agent recovery target and one pending result")
    func linkedAgent() async throws {
        let fixture = Fixture()
        var linked = fixture.snapshot.sessions[0]
        linked.id = UUID()
        linked.runtimeID = "$2"
        linked.name = "linked"
        linked.windows[0].index = 7
        fixture.snapshot.sessions.append(linked)
        try fixture.snapshot.validate()
        #expect(WorkspaceAgentRecovery.orderedTargets(in: fixture.snapshot).count == 1)
        #expect(try await fixture.run(.automatic).count == 1)
        #expect(fixture.launches.count == 1)
        try fixture.identify()
        #expect(try await fixture.run(.reconcile).isEmpty)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
        #expect(fixture.launches.count == 1)
        try fixture.snapshot.validate()
    }

    @Test("Disk failure prevents launch and retains the original pending conversation")
    func journalFailure() async throws {
        let fixture = Fixture()
        fixture.failSave = true
        #expect(try await fixture.run(.automatic).first?.reason == "Disk full")
        #expect(fixture.launches.isEmpty)
        #expect(fixture.durable.recovery?.agentLaunches.isEmpty == true)
        #expect(fixture.durable.recovery?.pendingAgentPaneIDs == [fixture.pane.id])
    }

    @Test("Unknown CLI versions and layout-only mode require an explicit Resume", arguments: [false, true])
    func manualOnly(layoutOnly: Bool) async throws {
        let fixture = Fixture(verified: layoutOnly)
        if layoutOnly {
            fixture.mode = .layoutOnly
        }
        let failures = try await fixture.run(.automatic)
        #expect(failures.first?.canResume == true && failures.first?.blocksInput == true)
        #expect(fixture.launches.isEmpty)
        _ = try await fixture.run(.resume(fixture.pane.id))
        #expect(fixture.launches.count == 1)
    }

    @Test("A disabled plugin is not enabled by explicit resume; shell remains available")
    func disabledPlugin() async throws {
        let fixture = Fixture()
        fixture.enabled = false
        let failure = try #require(try await fixture.run(.resume(fixture.pane.id)).first)
        #expect(failure.reason.contains("disabled") && !failure.canResume && failure.canUseShell)
        #expect(fixture.launches.isEmpty)
        #expect(try await fixture.run(.useShell(fixture.pane.id)).isEmpty)
        #expect(fixture.launches.count == 1 && fixture.launches[0].kind == .shell)
        #expect(fixture.commands.count == 1 && fixture.commands[0] == nil)
        #expect(fixture.pane.agent == nil && fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
    }

    @Test("A dead previously launched process requires explicit retry")
    func deadPreviousLaunch() async throws {
        let fixture = Fixture()
        _ = try await fixture.run(.automatic)
        fixture.state.isDead = true
        #expect(try await fixture.run(.automatic).first?.reason.contains("previous resume ended") == true)
        #expect(fixture.launches.count == 1)
        _ = try await fixture.run(.resume(fixture.pane.id))
        #expect(fixture.launches.count == 2)
        #expect(fixture.launches[0].id != fixture.launches[1].id)
    }

    @Test("Keeping an unverified live terminal clears recovery without killing or restarting it")
    func keepLiveTerminal() async throws {
        let fixture = Fixture()
        fixture.state.isDead = false
        let failure = try #require(try await fixture.run(.automatic).first)
        #expect(failure.keepCurrentTerminal && !failure.blocksInput && !failure.canResume)
        #expect(try await fixture.run(.useShell(fixture.pane.id)).isEmpty)
        #expect(fixture.launches.isEmpty)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
    }

    @Test("App upgrade reconnects live panes despite an unfinished recovery journal", arguments: [false, true])
    func upgradeWithSurvivingTmux(previouslyRecovered: Bool) async throws {
        let fixture = Fixture()
        fixture.state.isDead = false
        fixture.state.isPlaceholder = previouslyRecovered
        fixture.state.launchID = previouslyRecovered ? UUID() : nil
        let original = fixture.snapshot
        let disk = WorkspaceRecoveryStore.inMemory(original)
        let live = WorkspaceTmuxState(serverID: original.serverID, sessions: original.sessions)
        let restores = Mutex(0)
        let controller = WorkspaceRecoveryController(
            store: disk,
            tmux: .init(capture: { live }, restore: { _ in
                restores.withLock { $0 += 1 }
                return .init(state: live, failures: [], createdPaneIDs: [])
            }),
            system: .init(bootID: { original.bootID }, directoryExists: { _ in true }, pathExists: { _ in true }), mode: { .layoutAndAgents },
            captureExtras: { $0 }, present: { _, _ in },
            resumeAgents: { source, result, intent, save in
                try await fixture.recovery.recover(source, result: result, intent: intent, save: save)
            }
        )
        await controller.start(periodic: false)
        #expect(controller.phase == .ready && controller.failures.isEmpty && controller.error == nil)
        #expect(restores.withLock { $0 } == 0 && fixture.launches.isEmpty)
        let saved = try #require(try await disk.load())
        #expect(saved.recovery == nil)
        #expect(saved.sessions == original.sessions)
        #expect(saved.bootID == original.bootID && saved.serverID == original.serverID)
        await controller.retry()
        #expect(controller.phase == .ready && restores.withLock { $0 } == 0 && fixture.launches.isEmpty)
        await controller.stop()
    }

    @Test("Bulk keep confirms only selected live terminals and never restarts a stopped one")
    func keepSelectedTerminals() async throws {
        let fixture = Fixture()
        _ = try await fixture.run(.automatic)
        #expect(try await fixture.run(.keepTerminals([UUID()])).count == 1)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs == [fixture.pane.id])
        fixture.state.isDead = true
        #expect(try await fixture.run(.keepTerminals([fixture.pane.id])).count == 1)
        #expect(fixture.launches.count == 1)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs == [fixture.pane.id])
        fixture.state.isDead = false
        #expect(try await fixture.run(.keepTerminals([fixture.pane.id])).isEmpty)
        #expect(fixture.snapshot.recovery?.pendingAgentPaneIDs.isEmpty == true)
        #expect(fixture.pane.agent == nil && fixture.launches.count == 1)
    }

    @Test("Changed or unowned pane identities are never launched", arguments: [false, true])
    func changedPane(identityChanged: Bool) async throws {
        let fixture = Fixture()
        if identityChanged {
            fixture.state.identity = UUID()
        } else {
            fixture.state.isPlaceholder = false
        }
        #expect(try await fixture.run(.resume(fixture.pane.id)).count == 1)
        #expect(try await fixture.run(.useShell(fixture.pane.id)).count == 1)
        #expect(fixture.launches.isEmpty)
    }

    @Test("An upgraded or unavailable executable requires explicit Resume", arguments: [nil, "upgraded"] as [String?])
    func changedVersion(version: String?) async throws {
        let fixture = Fixture()
        fixture.version = version
        #expect(try await fixture.run(.automatic).first?.reason.contains("CLI changed") == true)
        #expect(fixture.launches.isEmpty)
        _ = try await fixture.run(.resume(fixture.pane.id))
        #expect(fixture.launches.count == 1)
    }

    @Test("Automatic resume checks the unwrapped CLI executable instead of native Chat or Vault wrappers", arguments: [false, true])
    func unwrappedVersionCheckForWrappedResumeCommand(wrappedWithVault: Bool) async throws {
        let sessionID = UUID().uuidString
        let core = CodexPluginCore()
        let fixture = Fixture(agentCore: core)
        try await withDependencies {
            $0[AgentForkHistoryClient.self].root = { _, roots, _ in try #require(roots.first) }
            $0[AgentResumeExecutableClient.self].resolve = { executable, _ in try #require(executable) }
        } operation: {
            let invocation = AgentResumeInvocation(
                executable: "/opt/homebrew/bin/codex",
                arguments: [],
                configurationRoots: ["CODEX_HOME": "/fixture/codex"],
                // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                version: "codex-cli 0.180.0"
            )
            fixture.snapshot.sessions[0].windows[0].panes[0].agent = try await core.recoveryDescriptor(
                sessionID: sessionID,
                projectPath: "/project",
                invocation: invocation
            )
            let wrappedCore: any AgentSessionResuming = wrappedWithVault ? VaultWrappedResumeCore(base: core) : core
            var inspectedExecutables: [String] = []
            var launchedCommands: [LaunchCommand] = []
            let recovery = WorkspaceAgentRecovery(
                core: { _ in wrappedCore },
                mode: { .layoutAndAgents },
                refresh: { },
                version: { executable in
                    inspectedExecutables.append(executable)
                    // swiftlint:disable:next custom_no_number_decimals - Keep all components of the version fixture.
                    return executable == "/opt/homebrew/bin/codex" ? "codex-cli 0.180.0" : "Python 3.9.6"
                },
                directoryExists: { _ in true },
                inspect: { _ in fixture.state },
                launch: { _, _, _, command in
                    if let command {
                        launchedCommands.append(command.command)
                    }
                }
            )
            let failures = try await fixture.run(.automatic, using: recovery)
            #expect(inspectedExecutables == ["/opt/homebrew/bin/codex"])
            #expect(failures.count == 1)
            #expect(failures[0].reason == "Agent is starting; waiting to verify the original conversation.")
            #expect(launchedCommands.count == 1)
            #expect(launchedCommands[0].command == (wrappedWithVault ? "/fixture/CtrlXVault" : "/usr/bin/python3"))
        }
    }

    private actor VaultWrappedResumeCore: AgentSessionResuming {
        let base: CodexPluginCore

        init(base: CodexPluginCore) {
            self.base = base
        }

        func automaticResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, currentVersion: String?) async -> String? {
            await base.automaticResumeUnavailableReason(descriptor, currentVersion: currentVersion)
        }

        func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
            try await base.recoveryDescriptor(sessionID: sessionID, projectPath: projectPath, invocation: invocation)
        }

        func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
            let inner = try await base.commandForResume(descriptor)
            #if os(macOS)
                let args = VaultLaunchSpec.buildProxyArguments(
                    pluginID: CodexPluginCore.pluginID,
                    providerID: "custom:vault",
                    expectURL: "https://api.example.com",
                    envKey: "OPENAI_API_KEY",
                    baseURLEnvKey: nil,
                    unsetKeys: [],
                    targetCommand: inner.command.command,
                    targetArguments: inner.command.args
                )
                return AgentForkLaunch(
                    command: LaunchCommand(
                        command: "/fixture/CtrlXVault",
                        args: args,
                        env: inner.command.env,
                        unsetEnvironment: inner.command.unsetEnvironment
                    ),
                    unsetEnvironment: inner.unsetEnvironment
                )
            #else
                return inner
            #endif
        }

        func initialize(_ env: PluginEnv, host: any PluginHost) async throws {
            try await base.initialize(env, host: host)
        }

        func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
            await base.handleIngress(frame)
        }

        func deliverResponse(sessionID: String, requestID: String, _ response: AgentResponse) async {
            await base.deliverResponse(sessionID: sessionID, requestID: requestID, response)
        }

        func refreshProjects() async {
            await base.refreshProjects()
        }

        func commandForLaunch(projectPath: String) -> LaunchCommand? {
            nil
        }

        func install(configRoot: String?) throws -> InstallResult {
            throw WorkspaceRecoveryError("Not used")
        }

        func uninstall(configRoot: String?) { }
        func installStatus(configRoot: String?) -> PluginInstallStatus {
            .notInstalled
        }

        func applySettings(_ raw: Data) -> SettingsResult {
            .applied
        }

        func shutdown() { }
    }

    @Test("Unverified Antigravity standalone session recovers via explicit manual Resume without auto-launching")
    func antigravityUnverifiedStandaloneManualResume() async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let fixture = Fixture(agentCore: core)
        let id = UUID().uuidString
        let session = fixture.snapshot.sessions[0]
        let window = session.windows[0]
        var state = PaneState(paneId: "%old", sessionName: "old", tmuxWindowId: "@old", currentPath: fixture.pane.directory, agentSession: .init(paneId: "%old", pluginID: "antigravity"), claudeSessionID: id)
        state.workspaceIdentity = .init(serverID: "old-server", sessionID: session.id, windowID: window.id, paneID: fixture.pane.id)
        let saved = try #require(AgentForkSource(pane: state))
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = nil
        fixture.snapshot.sessions[0].windows[0].panes[0].agentIdentity = .init(source: saved, processID: "123", runtimeID: "old")
        fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = "The source Antigravity launch was not verified as a standalone conversation. Resume this session in its original terminal."
        fixture.durable = fixture.snapshot
        fixture.recoverySource = { _, _, _ in saved }

        try await withDependencies {
            $0[AntigravitySessionClient.self].verify = { _, actual in #expect(actual == id) }
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data("1.6.1".utf8), stderr: Data()) }
        } operation: {
            let autoFailure = try #require(try await fixture.run(.automatic).first)
            #expect(autoFailure.canResume && autoFailure.canUseShell && fixture.launches.isEmpty)
            #expect(fixture.pane.agent?.sessionID == id)

            let manual = try #require(try await fixture.run(.resume(fixture.pane.id)).first)
            #expect(manual.reason.contains("waiting to verify"))
            #expect(fixture.launches.count == 1 && fixture.launches.first?.kind == .resume)
            let launched = try #require(fixture.commands.first ?? nil)
            #expect(launched.command.args.contains("--no-server"))
            #expect(launched.command.args.suffix(2) == ["--conversation", id])
            let settingsJSON = try #require(launched.command.args.first { $0.hasPrefix("{") })
            #expect(settingsJSON.contains(#""agentViewOnStart":false"#))
            #expect(settingsJSON.contains(#""altScreenMode":"always""#))
            #expect(settingsJSON.contains(#""showFeedbackSurvey":false"#))
        }
    }

    @Test("Security-blocked Antigravity snapshots never bypass refusals through history reconstruction or reconciliation", arguments: ["recorded-block", "legacy-app-data", "legacy-subcommand", "legacy-unmanaged-key", "env-unmanaged-key", "unknown-provider-nil-exec"])
    func antigravitySecurityRefusalsSurviveHistoryReconstructionAndReconciliation(scenario: String) async throws {
        let core = AntigravityPluginCore(sidecar: EchoPluginCore())
        let fixture = Fixture(agentCore: core)
        let id = UUID().uuidString
        let session = fixture.snapshot.sessions[0]
        let window = session.windows[0]
        var state = PaneState(paneId: "%old", sessionName: "old", tmuxWindowId: "@old", currentPath: fixture.pane.directory, agentSession: .init(paneId: "%old", pluginID: "antigravity"), claudeSessionID: id)
        state.workspaceIdentity = .init(serverID: "old-server", sessionID: session.id, windowID: window.id, paneID: fixture.pane.id)
        let saved = try #require(AgentForkSource(pane: state))
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = nil
        switch scenario {
        case "recorded-block":
            fixture.snapshot.sessions[0].windows[0].panes[0].manualResumeBlockedReason = "Custom Antigravity app-data directories must be resumed in the terminal."
            fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = fixture.snapshot.sessions[0].windows[0].panes[0].manualResumeBlockedReason
        case "legacy-app-data":
            fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = "Custom Antigravity app-data directories must be resumed in the terminal."
        case "legacy-subcommand":
            fixture.snapshot.sessions[0].windows[0].panes[0].unavailableAgentReason = "A native subcommand must be restored in its own terminal: server"
        case "env-unmanaged-key":
            fixture.snapshot.sessions[0].windows[0].panes[0].agent = try await core.recoveryDescriptor(
                sessionID: id,
                projectPath: fixture.pane.directory,
                invocation: .init(executable: "/fixture/agy", arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false}"#], version: "1.6.0", processVersion: "1.6.0", hasGeminiAPIKey: true)
            )
        case "unknown-provider-nil-exec":
            fixture.snapshot.sessions[0].windows[0].panes[0].agent = AgentResumeDescriptor(
                pluginID: "antigravity",
                sessionID: id,
                projectPath: fixture.pane.directory,
                configurationRoot: "/fixture/.gemini",
                usesDefaultConfiguration: false,
                executable: nil,
                arguments: ["--no-server", "--settings", #"{"agentViewOnStart":false}"#],
                automaticResumeUnavailableReason: nil,
                providerID: "unknown-provider"
            )
        default:
            fixture.snapshot.sessions[0].windows[0].panes[0].agent = try await core.recoveryDescriptor(
                sessionID: id,
                projectPath: fixture.pane.directory,
                invocation: .init(executable: "/fixture/agy", arguments: ["--settings", #"{"modelProvider":"gemini"}"#], version: "1.5.32", processVersion: "1.5.32")
            )
        }
        fixture.durable = fixture.snapshot
        fixture.recoverySource = { _, _, _ in saved }
        let recovery = fixture.recovery
        for intent in [WorkspaceAgentRecoveryIntent.automatic, .reconcile, .resume(fixture.pane.id), .reconcile] {
            let failure = try #require(try await fixture.run(intent, using: recovery).first)
            #expect(!failure.canResume && !failure.canRetry && failure.canUseShell && failure.blocksInput)
            #expect(!failure.reason.contains("Choose Resume"))
            #expect(failure.reason.contains("Use Shell"))
            #expect(fixture.launches.isEmpty)
        }
    }

    @Test("Pi and OpenCode unverified descriptors hide Resume and guide to Use Shell", arguments: ["pi", "opencode"])
    func piAndOpenCodeUnverifiedDescriptorsHideManualResume(plugin: String) async throws {
        let core: any AgentSessionResuming = plugin == "pi"
            ? PiPluginCore(sidecar: EchoPluginCore())
            : OpenCodePluginCore(sidecar: EchoPluginCore())
        let fixture = Fixture(agentCore: core)
        let id = plugin == "pi" ? UUID().uuidString : "ses_abc123"
        fixture.snapshot.sessions[0].windows[0].panes[0].agent = AgentResumeDescriptor(
            pluginID: plugin,
            sessionID: id,
            projectPath: "/tmp",
            configurationRoot: "/fixture/\(plugin)",
            usesDefaultConfiguration: false,
            executable: "/fixture/\(plugin)",
            automaticResumeUnavailableReason: plugin == "pi"
                ? "Reload the CtrlX pi extension to confirm this session's startup options."
                : "The OpenCode startup configuration has not been recorded."
        )
        fixture.durable = fixture.snapshot
        for intent in [WorkspaceAgentRecoveryIntent.automatic, .reconcile, .resume(fixture.pane.id)] {
            let failure = try #require(try await fixture.run(intent).first)
            #expect(!failure.canResume && !failure.canRetry && failure.canUseShell && failure.blocksInput)
            #expect(!failure.reason.contains("Choose Resume"))
            #expect(failure.reason.contains("Use Shell") && failure.reason.contains(id))
            #expect(fixture.launches.isEmpty)
        }
    }
}
