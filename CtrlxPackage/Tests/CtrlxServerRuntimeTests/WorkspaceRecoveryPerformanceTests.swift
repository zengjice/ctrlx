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
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

private struct NoopPluginHost: PluginHost {
    func emit(_: PluginEvent) async { }
    func emit(_: PluginEvent, origin _: PluginEventOrigin?) async { }
    func setProjects(_: [AgentProject]) async { }
    func sendText(sessionID _: String, _: String) async { }
    func sendKeys(sessionID _: String, _: [PluginTmuxKey]) async { }
    func log(_: LogLine) async { }
    func agentPanesIfAvailable() async -> [String]? {
        nil
    }

    func eventOrigin(paneID _: String) async -> PluginEventOrigin? {
        nil
    }
}

@MainActor
@Suite("Workspace recovery backoff and role-list cache")
struct WorkspaceRecoveryPerformanceTests {
    private func makePaneState(
        sessionID: String = UUID().uuidString.lowercased(),
        workspace: WorkspacePaneIdentity? = nil
    ) -> PaneState {
        PaneState(
            paneId: "%1",
            sessionName: "work",
            tmuxWindowId: "@1",
            currentPath: "/repo",
            agentSession: AgentSession(paneId: "%1", pluginID: "codex", state: .idle),
            claudeSessionID: sessionID,
            workspaceIdentity: workspace
        )
    }

    private func makeSource(
        sessionID: String = UUID().uuidString.lowercased(),
        workspace: WorkspacePaneIdentity? = nil
    ) throws -> AgentForkSource {
        try #require(AgentForkSource(pane: makePaneState(sessionID: sessionID, workspace: workspace)))
    }

    @Test("RecoveryDescriptorRetryBackoff follows 2 -> 4 -> 8 -> 16 -> 30s schedule and resets on identity/runtime/clear/prune")
    func backoffScheduleAndResetSemantics() throws {
        var backoff = RecoveryDescriptorRetryBackoff()
        let paneA = UUID()
        let paneB = UUID()
        let sourceA = try makeSource()
        let sourceChanged = try makeSource()
        var now = ContinuousClock.now

        let expectedSeconds = [2, 4, 8, 16, 30, 30]
        for (index, seconds) in expectedSeconds.enumerated() {
            let entry = backoff.recordFailure(
                paneID: paneA,
                source: sourceA,
                runtimeID: "r1",
                error: "missing-\(index)",
                now: now
            )
            #expect(entry.failureCount == index + 1)
            #expect(backoff.activeFailure(paneID: paneA, source: sourceA, runtimeID: "r1", now: now) != nil)
            #expect(
                backoff.activeFailure(
                    paneID: paneA,
                    source: sourceA,
                    runtimeID: "r1",
                    now: now.advanced(by: .seconds(seconds) - .milliseconds(1))
                ) != nil
            )
            #expect(
                backoff.activeFailure(
                    paneID: paneA,
                    source: sourceA,
                    runtimeID: "r1",
                    now: now.advanced(by: .seconds(seconds))
                ) == nil
            )
            now = now.advanced(by: .seconds(seconds))
        }

        // Identity or runtimeID change bypasses prior backoff and resets count to 1.
        #expect(backoff.activeFailure(paneID: paneA, source: sourceChanged, runtimeID: "r1", now: now.advanced(by: .seconds(-10))) == nil)
        #expect(backoff.activeFailure(paneID: paneA, source: sourceA, runtimeID: "r2", now: now.advanced(by: .seconds(-10))) == nil)
        let resetEntry = backoff.recordFailure(paneID: paneA, source: sourceA, runtimeID: "r2", error: "new-proc", now: now)
        #expect(resetEntry.failureCount == 1)

        // Pane pruning and explicit clear remove entries.
        _ = backoff.recordFailure(paneID: paneB, source: sourceA, runtimeID: "r1", error: "other", now: now)
        backoff.retainOnly(paneIDs: [paneA])
        #expect(backoff.entry(for: paneB) == nil)
        #expect(backoff.entry(for: paneA) != nil)
        backoff.clear(paneID: paneA)
        #expect(backoff.entry(for: paneA) == nil)
    }

    @Test("captureAgentRecovery backs off non-blocking descriptor failures, bypasses backoff on final capture, and never backs off identity failures")
    func captureAgentRecoveryBackoffAndBypass() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-recovery-backoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let sessionID = UUID().uuidString.lowercased()
        let workspace = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneState = makePaneState(sessionID: sessionID, workspace: workspace)
        let source = try makeSource(sessionID: sessionID, workspace: workspace)
        let identity = AgentSessionIdentity(source: source, processID: "4242", runtimeID: "rt-1")
        let historyAttempts = LockIsolated(0)
        let historyAvailable = LockIsolated(false)
        let identityMatches = LockIsolated(true)
        let currentRuntime = LockIsolated("rt-1")
        let blockManualResume = LockIsolated(false)

        let sep = String(PaneInfo.fieldSeparator)
        let paneRow = [
            "%1", "work", "0", "0", "codex", "/repo", "80", "24", "1", "", "", "dev", "1",
            "", "", "", "@1", workspace.serverID, workspace.sessionID.uuidString,
            workspace.windowID.uuidString, workspace.paneID.uuidString, "$1", "0",
        ].joined(separator: sep)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[ProcessRunner.self].run = { executable, args, _, _ in
                if executable == "/bin/ps" {
                    return ProcessResult(exitCode: 0, stdout: Data("100 1 zsh\n4242 100 codex\n".utf8), stderr: Data())
                }
                if args.last?.contains("#{pane_pid}") == true {
                    return ProcessResult(exitCode: 0, stdout: Data("%1\(sep)100\(sep)/repo\n".utf8), stderr: Data())
                }
                if args.contains("list-panes") {
                    return ProcessResult(exitCode: 0, stdout: Data((paneRow + "\n").utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            $0[AgentSessionIdentityClient.self].load = { _ in
                identityMatches.value ? identity : nil
            }
            $0[AgentSessionIdentityClient.self].runtimeID = { _ in
                currentRuntime.value
            }
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                if blockManualResume.value {
                    throw AgentResumeConfigurationError("Custom startup configuration blocks manual resume.", blocksManualResume: true)
                }
                return AgentResumeInvocation(executable: "/usr/local/bin/codex", arguments: [])
            }
            $0[AgentForkHistoryClient.self].root = { _, _, _ in
                historyAttempts.withValue { $0 += 1 }
                if historyAvailable.value {
                    return fixture.path
                }
                throw AgentForkError("History not yet written", reason: .historyMissing)
            }
        } operation: {
            var now = ContinuousClock.now
            let settings = AppSettings()
            settings.tmuxPath = "/bin/sh"
            let coordinator = AppCoordinator(settings: settings)
            coordinator.workspaceAgentDiscoveryComplete = true
            coordinator.recoveryClockNow = { now }

            let registry = PluginRegistry()
            try await registry.enable(
                "codex",
                host: NoopPluginHost(),
                env: .init(
                    pluginRoot: fixture,
                    stateDir: fixture,
                    appVersion: "test",
                    settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)),
                    marketplaceSource: fixture
                )
            )
            coordinator.pluginRegistry = registry
            coordinator.windowManager.setPaneStatesForPreview([paneState])

            let snapshot = WorkspaceRecoverySnapshot(
                hostID: UUID(),
                bootID: "boot-1",
                serverID: workspace.serverID,
                sessions: [
                    WorkspaceRecoverySession(
                        id: workspace.sessionID,
                        runtimeID: "$1",
                        name: "work",
                        windows: [
                            WorkspaceRecoveryWindow(
                                id: workspace.windowID,
                                runtimeID: "@1",
                                index: 0,
                                name: "dev",
                                selectedPaneID: workspace.paneID,
                                layout: .pane(workspace.paneID, width: 80, height: 24),
                                panes: [
                                    WorkspaceRecoveryPane(
                                        id: workspace.paneID,
                                        runtimeID: "%1",
                                        directory: "/repo"
                                    ),
                                ]
                            ),
                        ]
                    ),
                ]
            )

            // 1. Identity verification failure must NOT record backoff.
            identityMatches.setValue(false)
            _ = try await coordinator.captureAgentRecovery(snapshot)
            #expect(historyAttempts.value == 0)
            #expect(coordinator.recoveryDescriptorRetryBackoff.entry(for: workspace.paneID) == nil)

            // 2. Identity passes -> first history miss attempts once and arms 2s backoff.
            identityMatches.setValue(true)
            let first = try await coordinator.captureAgentRecovery(snapshot)
            #expect(historyAttempts.value == 1)
            #expect(first.sessions[0].windows[0].panes[0].unavailableAgentReason?.contains("History not yet written") == true)
            #expect(coordinator.recoveryDescriptorRetryBackoff.entry(for: workspace.paneID)?.failureCount == 1)

            // 3. Within 2s backoff window, periodic capture skips recoveryDescriptor completely.
            now = now.advanced(by: .seconds(1))
            let skipped = try await coordinator.captureAgentRecovery(snapshot)
            #expect(historyAttempts.value == 1)
            #expect(skipped.sessions[0].windows[0].panes[0].unavailableAgentReason?.contains("History not yet written") == true)

            // 4. After 2s window elapses, retries and escalates backoff to 4s.
            now = now.advanced(by: .seconds(1))
            _ = try await coordinator.captureAgentRecovery(snapshot)
            #expect(historyAttempts.value == 2)
            #expect(coordinator.recoveryDescriptorRetryBackoff.entry(for: workspace.paneID)?.failureCount == 2)

            // 5. Within 4s window, bypassBackoff: true (shutdown / pre-close) ignores backoff and succeeds.
            now = now.advanced(by: .seconds(1))
            historyAvailable.setValue(true)
            let bypassed = try await coordinator.captureAgentRecovery(snapshot, bypassBackoff: true, pruneMissingPanes: false)
            #expect(historyAttempts.value == 3)
            #expect(bypassed.sessions[0].windows[0].panes[0].agent?.sessionID == sessionID)
            #expect(coordinator.recoveryDescriptorRetryBackoff.entry(for: workspace.paneID) == nil)

            // 6. Cached successful descriptor takes priority over any stale failure record and serves without re-fetching.
            _ = coordinator.recoveryDescriptorRetryBackoff.recordFailure(
                paneID: workspace.paneID,
                source: source,
                runtimeID: "rt-1",
                error: "stale-error",
                now: now
            )
            let cachedResult = try await coordinator.captureAgentRecovery(snapshot)
            #expect(historyAttempts.value == 3)
            #expect(cachedResult.sessions[0].windows[0].panes[0].agent?.sessionID == sessionID)
            #expect(cachedResult.sessions[0].windows[0].panes[0].unavailableAgentReason == nil)
            #expect(coordinator.recoveryDescriptorRetryBackoff.entry(for: workspace.paneID) == nil)

            // 7. Manual-resume-blocking configuration error preserves manualResumeBlockedReason and does not arm backoff.
            coordinator.recoveryAgentDescriptors.removeValue(forKey: workspace.paneID)
            blockManualResume.setValue(true)
            let blocked = try await coordinator.captureAgentRecovery(snapshot)
            #expect(blocked.sessions[0].windows[0].panes[0].agent == nil)
            #expect(blocked.sessions[0].windows[0].panes[0].manualResumeBlockedReason?.contains("blocks manual resume") == true)
            #expect(coordinator.recoveryDescriptorRetryBackoff.entry(for: workspace.paneID) == nil)
        }
    }

    @Test("RecoveryRoleListCache caches unchanged Orbie/Orbiter files and reloads on mutation, host switch, or invalid JSON")
    func roleListCacheBehavior() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-role-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let paths = CtrlxPaths(stateRootOverride: fixture.appendingPathComponent("state", isDirectory: true))
        let hostA = UUID()
        let hostB = UUID()
        let orbiePane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let orbiterPaneID = UUID()

        var orbieRecord = OrbieRecord(hostID: hostA)
        orbieRecord.creation = .init(
            id: UUID(),
            pluginID: "codex",
            providerID: nil,
            directory: fixture.path,
            pane: orbiePane
        )
        try await OrbieStore(paths: paths, hostID: hostA).save(orbieRecord)

        let orbiterAgentID = AgentID(hostID: hostA, paneID: orbiterPaneID)
        var orbiterIndex = OrbiterIndex(hostID: hostA)
        orbiterIndex.agents = [OrbiterRecord(agentID: orbiterAgentID)]
        try await OrbiterStore(paths: paths, hostID: hostA).save(orbiterIndex)

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()

            let first = try await coordinator.recoveryRoleAgentIDs(paths: paths, hostID: hostA)
            #expect(first == [AgentID(hostID: hostA, paneID: orbiePane.paneID), orbiterAgentID])
            #expect(coordinator.recoveryRoleListCache.diskLoadCount == 1)

            // Unchanged files hit stat cache with zero additional disk loads.
            let second = try await coordinator.recoveryRoleAgentIDs(paths: paths, hostID: hostA)
            #expect(second == first)
            #expect(coordinator.recoveryRoleListCache.diskLoadCount == 1)

            // Updating orbiters.json invalidates cache and reloads cleanly.
            let secondOrbiterID = AgentID(hostID: hostA, paneID: UUID())
            orbiterIndex.agents.append(OrbiterRecord(agentID: secondOrbiterID))
            try await OrbiterStore(paths: paths, hostID: hostA).save(orbiterIndex)

            let third = try await coordinator.recoveryRoleAgentIDs(paths: paths, hostID: hostA)
            #expect(third.contains(secondOrbiterID))
            #expect(coordinator.recoveryRoleListCache.diskLoadCount == 2)

            // Different hostID misses cache and preserves Store host-mismatch validation error.
            await #expect(throws: Error.self) {
                _ = try await coordinator.recoveryRoleAgentIDs(paths: paths, hostID: hostB)
            }
            #expect(coordinator.recoveryRoleListCache.diskLoadCount == 3)

            // Corrupt file throws error and does not return stale cached roles.
            try Data("{invalid json".utf8).write(to: paths.orbiterIndex, options: .atomic)
            await #expect(throws: Error.self) {
                _ = try await coordinator.recoveryRoleAgentIDs(paths: paths, hostID: hostA)
            }
            #expect(coordinator.recoveryRoleListCache.diskLoadCount == 4)
        }
    }
}
