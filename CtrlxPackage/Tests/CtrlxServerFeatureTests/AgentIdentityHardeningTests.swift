#if os(macOS)
    @testable import CtrlxCore
    import ConcurrencyExtras
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation
    import Testing
    @testable import AntigravityPluginCore
    @testable import CtrlxServerCore
    @testable import CtrlxServerWorkflows
    @testable import CtrlxServerRuntime
    @testable import CtrlxServerFeature
    @testable import OpenCodePluginCore

    private actor IdentityTestSidecarCore: PluginCore {
        private var pausedPanes: Set<String> = []
        private var enteredContinuations: [String: CheckedContinuation<Void, Never>] = [:]
        private var releaseContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
        private var enteredPanes: Set<String> = []

        func pauseIngress(forPane paneID: String) {
            pausedPanes.insert(paneID)
        }

        func waitUntilIngressEntered(paneID: String) async {
            if enteredPanes.contains(paneID) {
                return
            }
            await withCheckedContinuation { continuation in
                enteredContinuations[paneID] = continuation
            }
        }

        func releaseIngress(forPane paneID: String) {
            pausedPanes.remove(paneID)
            for continuation in releaseContinuations.removeValue(forKey: paneID) ?? [] {
                continuation.resume()
            }
        }

        func initialize(_: PluginEnv, host _: any PluginHost) async throws { }

        func handleIngress(_ frame: IngressFrame) async -> PluginEvent? {
            if let pane = frame.tmuxPane, pausedPanes.remove(pane) != nil {
                enteredPanes.insert(pane)
                enteredContinuations.removeValue(forKey: pane)?.resume()
                await withCheckedContinuation { continuation in
                    releaseContinuations[pane, default: []].append(continuation)
                }
            }
            return nil
        }

        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) async { }

        func refreshProjects() async { }

        func commandForLaunch(projectPath _: String) async -> LaunchCommand? {
            nil
        }

        func install(configRoot _: String?) async throws -> InstallResult {
            .installed(message: "ok")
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

    @MainActor
    @Suite("Agent Identity Hardening")
    struct AgentIdentityHardeningTests {
        private func makeWindowManager(panes: [PaneState], preferences: PreferencesService? = nil) -> MirrorWindowManager {
            withDependencies {
                $0[PreferencesService.self] = preferences ?? .inMemory()
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let control = TmuxControlClientManager()
                let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: control)
                let manager = MirrorWindowManager(
                    settings: AppSettings(),
                    tmuxService: tmux,
                    paneStreamManager: streams,
                    editorSessionManager: EditorSessionManager()
                )
                manager.setPaneStatesForPreview(panes)
                return manager
            }
        }

        private func makePane(
            paneId: String,
            sessionName: String = "work",
            windowId: String = "@1",
            pluginID: String? = "claude-code",
            runtimeID: String? = "101:100",
            claudeSessionID: String? = nil,
            controlConversationID: String? = nil,
            workspace: WorkspacePaneIdentity? = nil
        ) -> PaneState {
            let identity = workspace ?? WorkspacePaneIdentity(
                serverID: "server-1",
                sessionID: UUID(),
                windowID: UUID(),
                paneID: UUID()
            )
            let session = pluginID.map {
                AgentSession(paneId: paneId, pluginID: $0, detectedProjectPath: "/repo", state: .idle, processRuntimeID: runtimeID)
            }
            let controlTarget: AgentSessionControlTarget? = if let pluginID, let runtimeID, let controlConversationID {
                AgentSessionControlTarget(
                    workspacePane: identity,
                    pluginID: pluginID,
                    runtimeID: runtimeID,
                    conversationID: controlConversationID
                )
            } else {
                nil
            }
            return PaneState(
                paneId: paneId,
                sessionName: sessionName,
                tmuxWindowId: windowId,
                currentPath: "/repo",
                agentSession: session,
                agentControlTarget: controlTarget,
                claudeSessionID: claudeSessionID,
                workspaceIdentity: identity
            )
        }

        // MARK: - 1. Multi-tab claudeSessionID ambiguity protection

        @Test("resolvePaneId and paneId reject ambiguous multi-pane claudeSessionID and recover once unique")
        func ambiguousClaudeSessionIDRefusesArbitraryStamp() {
            let sharedSession = "session-shared"
            let paneA = makePane(paneId: "%1", claudeSessionID: sharedSession)
            let paneB = makePane(paneId: "%2", claudeSessionID: sharedSession)
            let manager = makeWindowManager(panes: [paneA, paneB])

            guard case .missing = manager.resolvePaneId(forClaudeSessionID: "") else {
                Issue.record("Expected .missing for empty sessionID")
                return
            }
            guard case .missing = manager.resolvePaneId(forClaudeSessionID: "missing") else {
                Issue.record("Expected .missing for unknown sessionID")
                return
            }
            guard case .ambiguous = manager.resolvePaneId(forClaudeSessionID: sharedSession) else {
                Issue.record("Expected .ambiguous when two panes share claudeSessionID")
                return
            }
            #expect(manager.paneId(forClaudeSessionID: sharedSession) == nil)
            #expect(manager.applyTelemetry(.init(tokensUsed: 99), forClaudeSessionID: sharedSession) == nil)
            #expect(manager.applyPermissionMode("plan", trigger: "shift_tab", forClaudeSessionID: sharedSession) == nil)
            #expect(manager.paneStates["%1"]?.telemetry == nil)
            #expect(manager.paneStates["%2"]?.telemetry == nil)
            #expect(manager.paneStates["%1"]?.permissionMode == nil)
            #expect(manager.paneStates["%2"]?.permissionMode == nil)

            // Ending one duplicate restores unambiguous routing to the surviving pane.
            #expect(manager.endAgentSession(forPane: "%2"))
            guard case .found("%1") = manager.resolvePaneId(forClaudeSessionID: sharedSession) else {
                Issue.record("Expected .found(\"%1\") once duplicate ended")
                return
            }
            #expect(manager.paneId(forClaudeSessionID: sharedSession) == "%1")
            #expect(manager.applyTelemetry(.init(tokensUsed: 99), forClaudeSessionID: sharedSession) == "%1")
            #expect(manager.applyPermissionMode("plan", trigger: "shift_tab", forClaudeSessionID: sharedSession) == "%1")
            #expect(manager.paneStates["%1"]?.telemetry?.tokensUsed == 99)
            #expect(manager.paneStates["%1"]?.permissionMode == "plan")
        }

        // MARK: - 2. AgentModelStatusBar dual-track guard

        @Test("AgentModelStatusBar.matchesExpectedInstance checks pluginID, pre-first-turn control threads, and conflicts")
        func modelStatusBarExpectedInstanceGuard() {
            let host = UUID()
            let paneIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let movedIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: paneIdentity.sessionID, windowID: UUID(), paneID: paneIdentity.paneID)

            let expectedPreFirstTurn = AgentWorkflowInstance(
                hostID: host,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: paneIdentity,
                paneID: "%1",
                conversationID: "",
                displayName: "dev",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .ready
            )

            // Pre-first-turn Codex: durable claudeSessionID is nil, native control thread already exists.
            let preFirstTurnPane = makePane(
                paneId: "%1",
                pluginID: "codex",
                runtimeID: "101:1",
                claudeSessionID: nil,
                controlConversationID: "thread-native-1",
                workspace: movedIdentity
            )
            #expect(preFirstTurnPane.verifiedControlConversationID == "thread-native-1")
            #expect(preFirstTurnPane.effectiveControlConversationID == "thread-native-1")
            #expect(AgentModelStatusBar.matchesExpectedInstance(preFirstTurnPane, expected: expectedPreFirstTurn))

            // Different pluginID must be rejected even if runtime/pane match.
            let wrongPluginPane = makePane(
                paneId: "%1",
                pluginID: "claude-code",
                runtimeID: "101:1",
                claudeSessionID: nil,
                controlConversationID: nil,
                workspace: paneIdentity
            )
            #expect(!AgentModelStatusBar.matchesExpectedInstance(wrongPluginPane, expected: expectedPreFirstTurn))

            // Active conversation: matching durable or verified control target succeeds; conflicting pair fails closed.
            let expectedConvA = AgentWorkflowInstance(
                hostID: host,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: paneIdentity,
                paneID: "%1",
                conversationID: "conv-A",
                displayName: "dev",
                workingDirectory: "/repo",
                capabilities: nil,
                readiness: .ready
            )
            let conflictingPane = makePane(
                paneId: "%1",
                pluginID: "codex",
                runtimeID: "101:1",
                claudeSessionID: "conv-A",
                controlConversationID: "conv-B",
                workspace: paneIdentity
            )
            #expect(!AgentModelStatusBar.matchesExpectedInstance(conflictingPane, expected: expectedConvA))

            let matchingPane = makePane(
                paneId: "%1",
                pluginID: "codex",
                runtimeID: "101:1",
                claudeSessionID: "conv-A",
                controlConversationID: "conv-A",
                workspace: movedIdentity
            )
            #expect(AgentModelStatusBar.matchesExpectedInstance(matchingPane, expected: expectedConvA))
        }

        // MARK: - 3. Cross-window movement decoupling (Workflow / Orbie / DisplayCache)

        @Test("Moving an Agent pane to another window preserves Workflow approval, start, replay, Orbie discovery, and display cache")
        func crossWindowMovePreservesIdentityWithoutWeakeningGuards() async throws {
            let host = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let originalPane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let movedPane = WorkspacePaneIdentity(serverID: "srv", sessionID: originalPane.sessionID, windowID: UUID(), paneID: originalPane.paneID)
            let instanceID = UUID()

            let original = AgentWorkflowInstance(
                id: instanceID,
                hostID: host,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: originalPane,
                paneID: "%1",
                conversationID: "conv-A",
                displayName: "Dev",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let moved = AgentWorkflowInstance(
                id: instanceID,
                hostID: host,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: movedPane,
                paneID: "%1",
                conversationID: "conv-A",
                displayName: "Dev",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let switchedConversation = AgentWorkflowInstance(
                id: instanceID,
                hostID: host,
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: movedPane,
                paneID: "%1",
                conversationID: "conv-B",
                displayName: "Dev",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )

            // 1. AgentWorkflowApproval.matches
            let approval = AgentWorkflowApproval(actionID: UUID(), target: original, expiresAt: now.addingTimeInterval(60))
            #expect(approval.matches(moved))
            #expect(!approval.matches(switchedConversation))

            // 2. OrbieDiscoveredAgent.matches
            let discovered = OrbieDiscoveredAgent(instance: original, associated: false)
            #expect(discovered.matches(moved))
            #expect(!discovered.matches(switchedConversation))

            // 3. AgentWorkflowStore.start & existingStart replay across window move
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("identity-hardening-wf-\(UUID())")
            defer { try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("workflows.json"), hostID: host)
            let initialObs = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: originalPane,
                paneID: "%1",
                conversationID: "conv-A",
                displayName: "Dev",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let reconciled = try await store.reconcile([initialObs])
            let savedInstance = try #require(reconciled.first)
            let node = AgentWorkflowNode(name: "Dev", agentInstanceID: savedInstance.id)
            var definition = AgentWorkflowDefinition(
                name: "Move Test",
                hostID: host,
                nodes: [node],
                edges: [],
                entryNodeID: node.id
            )
            definition.participants = [.init(agentInstanceID: savedInstance.id, name: "Dev")]
            definition.usesRoles = true
            definition.agentTargets = [savedInstance.id: savedInstance.target]
            let def = try await store.saveDefinition(definition, expectedRevision: nil)
            // Pane moves to another window before start executes.
            let movedObs = AgentWorkflowObservation(
                pluginID: "codex",
                processID: 101,
                processRuntimeID: "101:1",
                workspacePane: movedPane,
                paneID: "%1",
                conversationID: "conv-A",
                displayName: "Dev",
                workingDirectory: "/repo",
                capabilities: .init(maximumInputBytes: 100_000),
                readiness: .ready
            )
            let afterMove = try await store.reconcile([movedObs])
            let movedInstance = try #require(afterMove.first)
            let requestID = UUID()
            let run = try await store.start(
                definitionID: def.id,
                expectedRevision: def.revision,
                requestID: requestID,
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(60),
                roleBindings: [savedInstance.id: savedInstance.target],
                expectedInstances: [savedInstance.id: savedInstance],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            // Idempotent replay with updated moved windowID succeeds.
            let replay = try await store.start(
                definitionID: def.id,
                expectedRevision: def.revision,
                requestID: requestID,
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(60),
                roleBindings: [savedInstance.id: movedInstance.target],
                expectedInstances: [savedInstance.id: movedInstance],
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
            #expect(replay == run)
            // Replay with changed conversation is still rejected.
            var badMoved = movedInstance
            badMoved.conversationID = "conv-B"
            await #expect(throws: AgentWorkflowError.self) {
                try await store.start(
                    definitionID: def.id,
                    expectedRevision: def.revision,
                    requestID: requestID,
                    now: now,
                    authorizationExpiresAt: now.addingTimeInterval(60),
                    roleBindings: [savedInstance.id: movedInstance.target],
                    expectedInstances: [savedInstance.id: badMoved],
                    startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                )
            }

            // 4. AgentModelDisplayCache preserves across window move, invalidates on server/runtime/plugin/conversation change.
            let cache = AgentModelDisplayCache()
            let snapshot = AgentModelSnapshot(runtimeID: "101:1", models: [], selection: .init(model: "gpt-5.4", effort: "high"), unavailableReason: nil)
            let keyBefore = AgentModelDisplayCache.Key(hostID: "local", pane: originalPane, pluginID: "codex", runtimeID: "101:1", conversationID: "conv-A")
            let keyMoved = AgentModelDisplayCache.Key(hostID: "local", pane: movedPane, pluginID: "codex", runtimeID: "101:1", conversationID: "conv-A")
            cache.store(snapshot, for: keyBefore)
            #expect(cache.entry(for: keyMoved)?.snapshot == snapshot)
            cache.prune(hostID: "local", identities: [movedPane])
            #expect(cache.entry(for: keyMoved)?.snapshot == snapshot)

            var newServer = movedPane
            newServer.serverID = "srv-2"
            #expect(cache.entry(for: .init(hostID: "local", pane: newServer, pluginID: "codex", runtimeID: "101:1", conversationID: "conv-A")) == nil)
            cache.prune(hostID: "local", identities: [newServer])
            #expect(cache.entry(for: keyMoved) == nil)
        }

        // MARK: - 4. Host and Plugin per-pane cache pruning (including R01 regressions)

        @Test("updatePaneStates emits explicit closedPaneIDs and preserves newly hooked minimal panes")
        func mirrorWindowManagerPrunesClosedPanesWithoutDroppingMinimalHookState() async {
            let liveWin = UUID(), closedWin = UUID()
            let liveIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: liveWin, paneID: UUID())
            let closedIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: liveIdentity.sessionID, windowID: closedWin, paneID: UUID())

            let manager = makeWindowManager(panes: [
                makePane(paneId: "%1", sessionName: "work", windowId: "@1", workspace: liveIdentity),
                makePane(paneId: "%2", sessionName: "work", windowId: "@2", workspace: closedIdentity),
                // Newly hooked pane awaiting its first tmux refresh (`sessionName` is empty).
                PaneState(paneId: "%3", sessionName: "", agentSession: .init(paneId: "%3", pluginID: "opencode")),
            ])
            manager.recordVerifiedWriter(paneID: "%1", runtimeID: "101:1", sessionID: "s-live")
            manager.recordVerifiedWriter(paneID: "%2", runtimeID: "202:1", sessionID: "s-closed")

            let pruned = LockIsolated<([ClosedPanePruneTarget], Set<UUID>)?>(nil)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                manager.onClosedPanesPruned = { closedPanes, prunedWindows in
                    pruned.setValue((closedPanes, prunedWindows))
                    continuation.resume()
                }
                let survivingInfo = PaneInfo(
                    paneId: "%1",
                    target: "work:0.0",
                    sessionName: "work",
                    windowIndex: 0,
                    tmuxWindowId: "@1",
                    paneIndex: 0,
                    command: "zsh",
                    currentPath: "/repo",
                    width: 80,
                    height: 24,
                    isActive: true,
                    windowLayout: "",
                    windowName: "dev",
                    isWindowActive: true,
                    workspaceIdentity: liveIdentity
                )
                _ = manager.updatePaneStates(from: [survivingInfo])
            }

            #expect(manager.verifiedWriterSessionID(forPane: "%1", runtimeID: "101:1") == "s-live")
            #expect(manager.verifiedWriterSessionID(forPane: "%2", runtimeID: "202:1") == nil)
            #expect(manager.paneStates["%3"] != nil)
            let callback = pruned.value
            #expect(callback?.0.map(\.paneID) == ["%2"])
            #expect(callback?.1 == Set([closedWin]))
        }

        @Test("R01: Closing %2 preserves concurrently starting %3 during sidecar translation, pre-callback dispatch, and %2 rebind")
        func closingOldPanePreservesConcurrentNewPaneAndReboundPane() async throws {
            let liveWin = UUID(), closedWin = UUID()
            let liveIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: liveWin, paneID: UUID())
            let closedIdentity = WorkspacePaneIdentity(serverID: "srv", sessionID: liveIdentity.sessionID, windowID: closedWin, paneID: UUID())

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = .previewValue
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
            } operation: {
                let settings = AppSettings()
                settings.tmuxPath = "/bin/sh"
                let coordinator = AppCoordinator(settings: settings)
                coordinator.windowManager.setPaneStatesForPreview([
                    makePane(paneId: "%1", workspace: liveIdentity),
                ])

                coordinator.openCodeControlRuntimeByPane = ["%1": "101:1", "%2": "202:1", "%3": "303:1"]
                coordinator.agentModelCatalogs = [
                    "%1": .init(runtimeID: "101:1", models: [], pluginID: "codex"),
                    "%2": .init(runtimeID: "202:1", models: [], pluginID: "codex"),
                    "%3": .init(runtimeID: "303:1", models: [], pluginID: "opencode"),
                ]
                coordinator.skippedCodexHookReviews = ["%1": "101:1", "%2": "202:1"]
                coordinator.windowRenameRevisions = [liveWin: 1, closedWin: 2]
                coordinator.windowRenameTitles = [liveWin: "Live", closedWin: "Closed"]
                let displaySnapshot = AgentModelSnapshot(runtimeID: "101:1", models: [], selection: nil, unavailableReason: nil)
                let liveKey = AgentModelDisplayCache.Key(hostID: "local", pane: liveIdentity, pluginID: "codex")
                let closedKey = AgentModelDisplayCache.Key(hostID: "local", pane: closedIdentity, pluginID: "codex")
                coordinator.agentModelDisplayCache.store(displaySnapshot, for: liveKey)
                coordinator.agentModelDisplayCache.store(displaySnapshot, for: closedKey)

                let openCodeSidecar = IdentityTestSidecarCore()
                let agySidecar = IdentityTestSidecarCore()
                let openCode = OpenCodePluginCore(sidecar: openCodeSidecar)
                let antigravity = AntigravityPluginCore(sidecar: agySidecar)

                let peer1 = try #require(PluginIngressPeer.capture(peerPID: 101, userID: 501, inspect: { _ in
                    .init(processID: 101, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0)
                }))
                let peer2 = try #require(PluginIngressPeer.capture(peerPID: 202, userID: 501, inspect: { _ in
                    .init(processID: 202, parentProcessID: 1, userID: 501, startSeconds: 20, startMicroseconds: 0)
                }))
                let peer3 = try #require(PluginIngressPeer.capture(peerPID: 303, userID: 501, inspect: { _ in
                    .init(processID: 303, parentProcessID: 1, userID: 501, startSeconds: 30, startMicroseconds: 0)
                }))

                let startPayload = Data(#"{"type":"ctrlx.lifecycle.started"}"#.utf8)
                let created3Payload = Data(#"{"type":"session.created","properties":{"info":{"id":"ses_concurrent3"}}}"#.utf8)
                _ = await PluginIngressPeer.$current.withValue(peer1) {
                    await openCode.handleIngress(.init(pluginID: "opencode", context: ["TMUX_PANE": "%1"], payload: startPayload))
                }
                _ = await PluginIngressPeer.$current.withValue(peer2) {
                    await openCode.handleIngress(.init(pluginID: "opencode", context: ["TMUX_PANE": "%2"], payload: startPayload))
                }

                let agyConv1 = UUID().uuidString
                let agyConv2 = UUID().uuidString
                let agyConv3 = UUID().uuidString
                let agyStart1 = Data(#"{"hookEventName":"SessionStart","conversationId":"\#(agyConv1)","sourceSequence":1}"#.utf8)
                let agyStart2 = Data(#"{"hookEventName":"SessionStart","conversationId":"\#(agyConv2)","sourceSequence":1}"#.utf8)
                let agyStart3 = Data(#"{"hookEventName":"SessionStart","conversationId":"\#(agyConv3)","sourceSequence":1}"#.utf8)
                let agyStop2 = Data(#"{"hookEventName":"Stop","conversationId":"\#(agyConv2)","sourceSequence":2,"fullyIdle":true}"#.utf8)
                let agyStop3 = Data(#"{"hookEventName":"Stop","conversationId":"\#(agyConv3)","sourceSequence":2,"fullyIdle":true}"#.utf8)

                _ = await PluginIngressPeer.$current.withValue(peer1) {
                    await antigravity.handleIngress(.init(
                        pluginID: "antigravity",
                        context: ["TMUX_PANE": "%1", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1001", "CTRLX_AGY_CSRF_TOKEN": "tok1"],
                        payload: agyStart1
                    ))
                }
                _ = await PluginIngressPeer.$current.withValue(peer2) {
                    await antigravity.handleIngress(.init(
                        pluginID: "antigravity",
                        context: ["TMUX_PANE": "%2", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1002", "CTRLX_AGY_CSRF_TOKEN": "tok2"],
                        payload: agyStart2
                    ))
                }
                _ = await PluginIngressPeer.$current.withValue(peer2) {
                    await antigravity.deferIngress(.init(
                        pluginID: "antigravity",
                        context: ["TMUX_PANE": "%2"],
                        payload: agyStop2
                    ), emit: { _ in })
                }

                // Interleaving 1: Pause sidecar translation for %3 so plugins record %3
                // BEFORE Host has %3 in `paneStates`, then prune closed %2.
                await openCodeSidecar.pauseIngress(forPane: "%3")
                await agySidecar.pauseIngress(forPane: "%3")

                let openCodeTask3 = Task {
                    await PluginIngressPeer.$current.withValue(peer3) {
                        _ = await openCode.handleIngress(.init(pluginID: "opencode", context: ["TMUX_PANE": "%3"], payload: created3Payload))
                    }
                }
                let agyTask3 = Task {
                    await PluginIngressPeer.$current.withValue(peer3) {
                        _ = await antigravity.handleIngress(.init(
                            pluginID: "antigravity",
                            context: ["TMUX_PANE": "%3", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1003", "CTRLX_AGY_CSRF_TOKEN": "tok3"],
                            payload: agyStart3
                        ))
                    }
                }
                await openCodeSidecar.waitUntilIngressEntered(paneID: "%3")
                await agySidecar.waitUntilIngressEntered(paneID: "%3")
                _ = await PluginIngressPeer.$current.withValue(peer3) {
                    await antigravity.deferIngress(.init(
                        pluginID: "antigravity",
                        context: ["TMUX_PANE": "%3"],
                        payload: agyStop3
                    ), emit: { _ in })
                }

                let stopTask2 = try #require(await antigravity.pendingStops["%2"]?.task)
                let stopTask3 = try #require(await antigravity.pendingStops["%3"]?.task)

                let registry = PluginRegistry()
                registry.installCoreForTesting("opencode", core: openCode)
                registry.installCoreForTesting("antigravity", core: antigravity)
                coordinator.pluginRegistry = registry

                await coordinator.pruneClosedPaneCaches(
                    closedPanes: [ClosedPanePruneTarget(paneID: "%2", serverProcessID: 12_345)],
                    prunedWindowIDs: [closedWin]
                )

                await openCodeSidecar.releaseIngress(forPane: "%3")
                await agySidecar.releaseIngress(forPane: "%3")
                await openCodeTask3.value
                await agyTask3.value

                // Closed %2 caches, endpoints, and pending stop tasks are removed; %1 and concurrently starting %3 remain intact.
                #expect(stopTask2.isCancelled)
                #expect(!stopTask3.isCancelled)
                #expect(await antigravity.pendingStops["%2"] == nil)
                #expect(await antigravity.pendingStops["%3"] != nil)
                #expect(coordinator.openCodeControlRuntimeByPane == ["%1": "101:1", "%3": "303:1"])
                #expect(Set(coordinator.agentModelCatalogs.keys) == ["%1", "%3"])
                #expect(coordinator.skippedCodexHookReviews == ["%1": "101:1"])
                #expect(coordinator.windowRenameRevisions == [liveWin: 1])
                #expect(coordinator.windowRenameTitles == [liveWin: "Live"])
                #expect(coordinator.agentModelDisplayCache.entry(for: liveKey) != nil)
                #expect(coordinator.agentModelDisplayCache.entry(for: closedKey) == nil)
                #expect(openCode.nativeControlIdentity(paneID: "%1", processID: 101, runtimeID: peer1.processes[0].runtimeID) != nil)
                #expect(openCode.nativeControlIdentity(paneID: "%2", processID: 202, runtimeID: peer2.processes[0].runtimeID) == nil)
                #expect(openCode.nativeControlIdentity(paneID: "%3", processID: 303, runtimeID: peer3.processes[0].runtimeID)?.state == .verified("ses_concurrent3"))
                #expect(await antigravity.lsEndpointsByPane["%1"] != nil)
                #expect(await antigravity.lsEndpointsByPane["%2"] == nil)
                #expect(await antigravity.resolvedLSEndpoint(paneID: "%3", processID: "303", runtimeID: peer3.processes[0].runtimeID, conversationID: agyConv3)?.address == "127.0.0.1:1003")

                // Interleaving 2 & rebind guard: %2 is rebound in Host `paneStates` before
                // an async prune carrying `closedPaneIDs: ["%2"]` executes — new %2 must survive.
                let reboundIdentity = WorkspacePaneIdentity(serverID: "srv-2", sessionID: UUID(), windowID: closedWin, paneID: UUID())
                coordinator.windowManager.setPaneStatesForPreview([
                    makePane(paneId: "%1", workspace: liveIdentity),
                    makePane(paneId: "%2", workspace: reboundIdentity),
                    makePane(paneId: "%3", workspace: WorkspacePaneIdentity(serverID: "srv", sessionID: liveIdentity.sessionID, windowID: UUID(), paneID: UUID())),
                ])
                coordinator.openCodeControlRuntimeByPane["%2"] = "404:2"
                coordinator.windowRenameRevisions[closedWin] = 9
                let peer4 = try #require(PluginIngressPeer.capture(peerPID: 404, userID: 501, inspect: { _ in
                    .init(processID: 404, parentProcessID: 1, userID: 501, startSeconds: 40, startMicroseconds: 0)
                }))
                let createdReboundPayload = Data(#"{"type":"session.created","properties":{"info":{"id":"ses_rebound2"}}}"#.utf8)
                _ = await PluginIngressPeer.$current.withValue(peer4) {
                    await openCode.handleIngress(.init(pluginID: "opencode", context: ["TMUX_PANE": "%2"], payload: createdReboundPayload))
                }

                await coordinator.pruneClosedPaneCaches(
                    closedPanes: [ClosedPanePruneTarget(paneID: "%2")],
                    prunedWindowIDs: [closedWin]
                )

                #expect(coordinator.openCodeControlRuntimeByPane["%2"] == "404:2")
                #expect(coordinator.windowRenameRevisions[closedWin] == 9)
                #expect(openCode.nativeControlIdentity(paneID: "%2", processID: 404, runtimeID: peer4.processes[0].runtimeID)?.state == .verified("ses_rebound2"))

                // shutdown() also clears OpenCode rootSessions and cancels Antigravity pendingStops.
                await openCode.shutdown()
                await antigravity.shutdown()
                #expect(openCode.nativeControlIdentity(paneID: "%1", processID: 101, runtimeID: peer1.processes[0].runtimeID) == nil)
                #expect(openCode.nativeControlIdentity(paneID: "%3", processID: 303, runtimeID: peer3.processes[0].runtimeID) == nil)
            }
        }

        @Test("R01: Recycling %0 across tmux server restart preserves mid-translation OpenCode and Antigravity instances while evicting closed predecessors", arguments: [false, true])
        func recycledSamePaneIDPreservesMidTranslationNewInstance(oldWasAgent: Bool) async throws {
            let oldWorkspace = WorkspacePaneIdentity(serverID: "12345:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let newWorkspace = WorkspacePaneIdentity(serverID: "99999:200", sessionID: UUID(), windowID: UUID(), paneID: UUID())

            let oldTmux = PluginIngressPeer.Process(processID: 12_345, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 0)
            let oldAgent = PluginIngressPeer.Process(processID: 202, parentProcessID: 12_345, userID: 501, startSeconds: 20, startMicroseconds: 0)
            let oldPeer = try #require(PluginIngressPeer.capture(peerPID: 202, userID: 501) { pid in
                switch pid {
                case 202: oldAgent
                case 12_345: oldTmux
                default: nil
                }
            })
            let newAgent = PluginIngressPeer.Process(processID: 303, parentProcessID: 1, userID: 501, startSeconds: 30, startMicroseconds: 0)
            let newPeer = try #require(PluginIngressPeer.capture(peerPID: 303, userID: 501) { pid in
                pid == 303 ? newAgent : nil
            })

            let oldRuntime = oldAgent.runtimeID
            let newRuntime = newAgent.runtimeID
            let oldAlive = LockIsolated(false)
            let oldServerAlive = LockIsolated(true)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = .previewValue
                $0[ProcessRunner.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                var identity = AgentSessionIdentityClient.previewValue
                identity.runtimeID = { pid in
                    if pid == "303" {
                        return newRuntime
                    }
                    if pid == "202", oldAlive.value {
                        return oldRuntime
                    }
                    if pid == "12345", oldServerAlive.value {
                        return oldTmux.runtimeID
                    }
                    return nil
                }
                $0[AgentSessionIdentityClient.self] = identity
            } operation: {
                let settings = AppSettings()
                settings.tmuxPath = "/bin/sh"
                let coordinator = AppCoordinator(settings: settings)
                let openCodeSidecar = IdentityTestSidecarCore()
                let agySidecar = IdentityTestSidecarCore()
                let openCode = OpenCodePluginCore(sidecar: openCodeSidecar)
                let antigravity = AntigravityPluginCore(sidecar: agySidecar)
                let registry = PluginRegistry()
                registry.installCoreForTesting("opencode", core: openCode)
                registry.installCoreForTesting("antigravity", core: antigravity)
                coordinator.pluginRegistry = registry

                let oldConv = UUID().uuidString
                let newConv = UUID().uuidString
                let oldStart = try JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": oldConv, "sourceSequence": 1])
                let oldStop = try JSONSerialization.data(withJSONObject: ["hookEventName": "Stop", "conversationId": oldConv, "sourceSequence": 2, "fullyIdle": true])
                let newStart = try JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": newConv, "sourceSequence": 1])

                // Seed prior closed server-A state in plugins (including an old Antigravity slot + pending stop).
                _ = await PluginIngressPeer.$current.withValue(oldPeer) {
                    await antigravity.handleIngress(.init(
                        pluginID: "antigravity",
                        context: ["TMUX_PANE": "%0", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1002", "CTRLX_AGY_CSRF_TOKEN": "old-tok"],
                        payload: oldStart
                    ))
                }
                _ = await PluginIngressPeer.$current.withValue(oldPeer) {
                    await antigravity.deferIngress(.init(
                        pluginID: "antigravity",
                        context: ["TMUX_PANE": "%0"],
                        payload: oldStop
                    ), emit: { _ in })
                }
                let oldStopTask = try #require(await antigravity.pendingStops["%0"]?.task)
                _ = await PluginIngressPeer.$current.withValue(oldPeer) {
                    await openCode.handleIngress(.init(
                        pluginID: "opencode",
                        context: ["TMUX_PANE": "%0"],
                        payload: Data(#"{"type":"ctrlx.session.selected","properties":{"sessionID":"ses_old"}}"#.utf8)
                    ))
                }

                // Configure Host's pre-close state for old server-A's %0 (either plain shell or verified Agent).
                let oldPaneState = makePane(
                    paneId: "%0",
                    sessionName: "old",
                    windowId: "@0",
                    pluginID: oldWasAgent ? "antigravity" : nil,
                    runtimeID: oldWasAgent ? oldRuntime : nil,
                    workspace: oldWorkspace
                )
                coordinator.windowManager.setPaneStatesForPreview([oldPaneState])
                if oldWasAgent {
                    oldAlive.setValue(true)
                    _ = coordinator.windowManager.reconcileDetectedAgentSessions([
                        "%0": .init(path: "/repo", pluginID: "antigravity", processIDs: ["202"]),
                    ])
                    // Even if old PID 202 is still shutting down when its pane is closed,
                    // explicit old process matching must evict old PID 202 while keeping live PID 303.
                }

                // New server-B reuses %0: B's events enter BOTH plugins and pause in sidecar
                // BEFORE Host has any paneState for server-B.
                await openCodeSidecar.pauseIngress(forPane: "%0")
                await agySidecar.pauseIngress(forPane: "%0")

                let ocJob = Task {
                    await PluginIngressPeer.$current.withValue(newPeer) {
                        _ = await openCode.handleIngress(.init(
                            pluginID: "opencode",
                            context: ["TMUX_PANE": "%0"],
                            payload: Data(#"{"type":"ctrlx.session.selected","properties":{"sessionID":"ses_review"}}"#.utf8)
                        ))
                    }
                }
                let agyJob = Task {
                    await PluginIngressPeer.$current.withValue(newPeer) {
                        _ = await antigravity.handleIngress(.init(
                            pluginID: "antigravity",
                            context: ["TMUX_PANE": "%0", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1003", "CTRLX_AGY_CSRF_TOKEN": "new-tok"],
                            payload: newStart
                        ))
                    }
                }
                await openCodeSidecar.waitUntilIngressEntered(paneID: "%0")
                await agySidecar.waitUntilIngressEntered(paneID: "%0")

                // Old server-A's empty refresh arrives while new server-B is still mid-translation.
                let prunedDone = AsyncStream<Void>.makeStream()
                coordinator.windowManager.onClosedPanesPruned = { [weak coordinator] targets, windows in
                    await coordinator?.pruneClosedPaneCaches(closedPanes: targets, prunedWindowIDs: windows)
                    prunedDone.continuation.yield(())
                }
                _ = coordinator.windowManager.updatePaneStates(from: [])
                for await _ in prunedDone.stream {
                    break
                }

                await openCodeSidecar.releaseIngress(forPane: "%0")
                await agySidecar.releaseIngress(forPane: "%0")
                await ocJob.value
                await agyJob.value

                // Old server-A records & pending stop are evicted even though old tmux PID 12345 was marked alive;
                // new server-B's OpenCode root session and Antigravity endpoint survive intact.
                #expect(oldStopTask.isCancelled)
                #expect(await antigravity.pendingStops["%0"] == nil)
                #expect(await antigravity.resolvedLSEndpoint(paneID: "%0", processID: "202", runtimeID: oldRuntime, conversationID: oldConv) == nil)
                #expect(await antigravity.resolvedLSEndpoint(paneID: "%0", processID: "303", runtimeID: newRuntime, conversationID: newConv)?.address == "127.0.0.1:1003")
                #expect(openCode.nativeControlIdentity(paneID: "%0", processID: 303, runtimeID: newRuntime)?.state == .verified("ses_review"))

                // Verify Host control target resolves cleanly once server-B registers %0.
                let freshInfo = PaneInfo(
                    paneId: "%0",
                    target: "work:0.0",
                    sessionName: "work",
                    windowIndex: 0,
                    tmuxWindowId: "@0",
                    paneIndex: 0,
                    command: "opencode",
                    currentPath: "/repo",
                    width: 80,
                    height: 24,
                    isActive: true,
                    windowLayout: "",
                    windowName: "new",
                    isWindowActive: true,
                    workspaceIdentity: newWorkspace
                )
                coordinator.windowManager.nativeControlIdentityLookup = { [weak coordinator] plugin, pane, pid, runtime in
                    coordinator?.nativeControlIdentity(pluginID: plugin, paneID: pane, processID: String(pid), runtimeID: runtime)
                }
                _ = coordinator.windowManager.updatePaneStates(from: [freshInfo])
                _ = coordinator.windowManager.reconcileDetectedAgentSessions([
                    "%0": .init(path: "/repo", pluginID: "opencode", processIDs: ["303"]),
                ])
                _ = coordinator.windowManager.refreshAgentControlTargets()
                #expect(coordinator.windowManager.paneStates["%0"]?.agentControlTarget?.conversationID == "ses_review")

                await openCode.shutdown()
                await antigravity.shutdown()
            }
        }

        struct OverlappingScanScenario: Sendable, CustomTestStringConvertible {
            let refreshEntry: String
            let formatFields: Int
            let oldWasAgent: Bool
            let plugin: String

            var testDescription: String {
                "\(refreshEntry)-\(formatFields)fields-oldAgent:\(oldWasAgent)-\(plugin)"
            }
        }

        @Test(
            "R01: Cross-server process scan finishing before old empty refresh preserves new Antigravity and OpenCode instances across both refresh entries",
            arguments: [
                OverlappingScanScenario(refreshEntry: "wirePaneRefresh", formatFields: 6, oldWasAgent: false, plugin: "antigravity"),
                OverlappingScanScenario(refreshEntry: "periodicValidation", formatFields: 6, oldWasAgent: false, plugin: "antigravity"),
                OverlappingScanScenario(refreshEntry: "wirePaneRefresh", formatFields: 5, oldWasAgent: false, plugin: "opencode"),
                OverlappingScanScenario(refreshEntry: "periodicValidation", formatFields: 5, oldWasAgent: false, plugin: "opencode"),
                OverlappingScanScenario(refreshEntry: "wirePaneRefresh", formatFields: 6, oldWasAgent: true, plugin: "antigravity"),
                OverlappingScanScenario(refreshEntry: "periodicValidation", formatFields: 5, oldWasAgent: true, plugin: "opencode"),
            ]
        )
        func overlappingCrossServerScanBeforeOldEmptyRefreshPreservesNewInstance(scenario: OverlappingScanScenario) async throws {
            let oldWorkspace = WorkspacePaneIdentity(serverID: "7001:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let newWorkspace = WorkspacePaneIdentity(serverID: "7002:200", sessionID: UUID(), windowID: UUID(), paneID: UUID())

            let oldTmux = PluginIngressPeer.Process(processID: 7_001, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 0)
            let oldShell = PluginIngressPeer.Process(processID: 201, parentProcessID: 7_001, userID: 501, startSeconds: 10, startMicroseconds: 0)
            let oldAgent = PluginIngressPeer.Process(processID: 202, parentProcessID: 201, userID: 501, startSeconds: 20, startMicroseconds: 0)
            let oldPeer = try #require(PluginIngressPeer.capture(peerPID: 202, userID: 501) { pid in
                switch pid {
                case 202: oldAgent
                case 201: oldShell
                case 7_001: oldTmux
                default: nil
                }
            })

            let newTmux = PluginIngressPeer.Process(processID: 7_002, parentProcessID: 1, userID: 501, startSeconds: 2, startMicroseconds: 0)
            let newShell = PluginIngressPeer.Process(processID: 302, parentProcessID: 7_002, userID: 501, startSeconds: 30, startMicroseconds: 0)
            let newAgent = PluginIngressPeer.Process(processID: 303, parentProcessID: 302, userID: 501, startSeconds: 40, startMicroseconds: 0)
            let newHook = PluginIngressPeer.Process(processID: 304, parentProcessID: 303, userID: 501, startSeconds: 50, startMicroseconds: 0)
            let newPeer = try #require(PluginIngressPeer.capture(peerPID: 304, userID: 501) { pid in
                switch pid {
                case 304: newHook
                case 303: newAgent
                case 302: newShell
                case 7_002: newTmux
                default: nil
                }
            })

            let oldRuntime = oldAgent.runtimeID
            let newRuntime = newAgent.runtimeID
            let isOpenCode = scenario.plugin == "opencode"
            let command = isOpenCode ? "opencode" : "agy"
            let names = [scenario.plugin: [command]]
            let stage = LockIsolated(0)
            let oldCatalogEntered = AsyncStream<Void>.makeStream()
            let releaseOldCatalog = AsyncStream<Void>.makeStream()
            let renameCalls = LockIsolated(0)
            let capturedTargets = LockIsolated<[ClosedPanePruneTarget]>([])
            let sep = String(PaneInfo.fieldSeparator)

            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[SecretsService.self] = .inMemory()
                $0[SimulatorSystemClient.self] = .previewValue
                $0[LoginItemService.self] = .previewValue
                $0[ProcessRunner.self] = .previewValue
                $0[ProcessRunner.self].run = { executable, args, _, _ in
                    let currentStage = stage.value
                    if executable == "/bin/ps" {
                        let psOutput: String
                        if currentStage == 0 {
                            psOutput = scenario.oldWasAgent
                                ? "7001 1 tmux\n201 7001 zsh\n202 201 \(command)\n"
                                : "7001 1 tmux\n201 7001 zsh\n"
                        } else {
                            psOutput = scenario.oldWasAgent
                                ? "7001 1 tmux\n201 7001 zsh\n202 201 \(command)\n7002 1 tmux\n302 7002 zsh\n303 302 \(command)\n"
                                : "7002 1 tmux\n302 7002 zsh\n303 302 \(command)\n"
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(psOutput.utf8), stderr: Data())
                    }
                    if args.contains("list-clients") {
                        return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                    }
                    if args.contains("list-panes"), args.last?.contains("#{pane_pid}") == true {
                        let shellPID = currentStage == 0 ? "201" : "302"
                        let fgCommand = currentStage == 0 ? (scenario.oldWasAgent ? command : "zsh") : command
                        let serverID = currentStage == 0 ? oldWorkspace.serverID : newWorkspace.serverID
                        let row = if scenario.formatFields == 6 {
                            ["%0", shellPID, fgCommand, "0", serverID, "/repo"].joined(separator: sep) + "\n"
                        } else {
                            ["%0", shellPID, fgCommand, "0", "/repo"].joined(separator: sep) + "\n"
                        }
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    if args.contains("list-panes") {
                        if currentStage == 1 {
                            oldCatalogEntered.continuation.yield(())
                            for await _ in releaseOldCatalog.stream {
                                break
                            }
                            return ProcessResult(
                                exitCode: 1,
                                stdout: Data(),
                                stderr: Data("no server running on test socket\n".utf8)
                            )
                        }
                        let workspace = currentStage == 0 ? oldWorkspace : newWorkspace
                        let row = [
                            "%0",
                            currentStage == 0 ? "old" : "work",
                            "0",
                            "0",
                            currentStage == 0 ? (scenario.oldWasAgent ? command : "zsh") : command,
                            "/repo",
                            "80",
                            "24",
                            "1",
                            "",
                            "",
                            "window",
                            "1",
                            "",
                            "",
                            "",
                            "@0",
                            workspace.serverID,
                            workspace.sessionID.uuidString,
                            workspace.windowID.uuidString,
                            workspace.paneID.uuidString,
                            "$0",
                            "",
                            "0",
                        ].joined(separator: sep) + "\n"
                        return ProcessResult(exitCode: 0, stdout: Data(row.utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
                }
                $0[AntigravityConversationClient.self].rename = { _, _, title, _, beforeWrite in
                    do {
                        try await MainActor.run {
                            try beforeWrite { renameCalls.withValue { $0 += 1 } }
                        }
                    } catch {
                        return .notSent(reason: "stopped")
                    }
                    return .applied(title)
                }
                var identity = AgentSessionIdentityClient.previewValue
                identity.runtimeID = { pid in
                    switch pid {
                    case "202": scenario.oldWasAgent ? oldRuntime : nil
                    case "201": stage.value == 0 ? oldShell.runtimeID : nil
                    case "7001": oldTmux.runtimeID
                    case "303": newRuntime
                    case "302": newShell.runtimeID
                    case "7002": newTmux.runtimeID
                    default: nil
                    }
                }
                $0[AgentSessionIdentityClient.self] = identity
            } operation: {
                let settings = AppSettings()
                settings.tmuxPath = "/bin/sh"
                let coordinator = AppCoordinator(settings: settings)
                let openCodeSidecar = IdentityTestSidecarCore()
                let agySidecar = IdentityTestSidecarCore()
                let openCode = OpenCodePluginCore(sidecar: openCodeSidecar)
                let antigravity = AntigravityPluginCore(sidecar: agySidecar)
                let registry = PluginRegistry()
                registry.installCoreForTesting("opencode", core: openCode)
                registry.installCoreForTesting("antigravity", core: antigravity)
                coordinator.pluginRegistry = registry
                let manager = coordinator.windowManager
                manager.nativeControlIdentityLookup = { [weak coordinator] pluginID, paneID, pid, runtime in
                    coordinator?.nativeControlIdentity(pluginID: pluginID, paneID: paneID, processID: String(pid), runtimeID: runtime)
                }

                let published = AsyncStream<Void>.makeStream()
                if scenario.refreshEntry == "wirePaneRefresh" {
                    AppCoordinator.wirePaneRefresh(
                        tmuxService: coordinator.tmuxService,
                        windowManager: manager,
                        agentSimulator: coordinator.agentSimulator,
                        pushSessionState: {
                            published.continuation.yield(())
                        }
                    )
                }

                let initialPanes = await coordinator.tmuxService.refreshPanes()
                if scenario.refreshEntry == "wirePaneRefresh" {
                    for await _ in published.stream {
                        break
                    }
                } else {
                    manager.updatePaneStates(from: initialPanes, observedAt: coordinator.tmuxService.lastRefreshStartedAt)
                }
                #expect(manager.paneStates["%0"]?.workspaceIdentity == oldWorkspace)

                let oldConv = UUID().uuidString
                let newConv = UUID().uuidString
                let oldStart = try JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": oldConv, "sourceSequence": 1])
                let oldStop = try JSONSerialization.data(withJSONObject: ["hookEventName": "Stop", "conversationId": oldConv, "sourceSequence": 2, "fullyIdle": true])
                let newStart = try JSONSerialization.data(withJSONObject: ["hookEventName": "SessionStart", "conversationId": newConv, "sourceSequence": 1])
                let newStop = try JSONSerialization.data(withJSONObject: ["hookEventName": "Stop", "conversationId": newConv, "sourceSequence": 3, "fullyIdle": true])

                // Seed prior closed server-A state for the plugin under test.
                var oldStopTask: Task<Void, Never>?
                if isOpenCode {
                    _ = await PluginIngressPeer.$current.withValue(oldPeer) {
                        await openCode.handleIngress(.init(
                            pluginID: "opencode",
                            context: ["TMUX_PANE": "%0"],
                            payload: Data(#"{"type":"ctrlx.session.selected","properties":{"sessionID":"ses_old"}}"#.utf8)
                        ))
                    }
                } else {
                    _ = await PluginIngressPeer.$current.withValue(oldPeer) {
                        await antigravity.handleIngress(.init(
                            pluginID: "antigravity",
                            context: ["TMUX_PANE": "%0", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1002", "CTRLX_AGY_CSRF_TOKEN": "old-tok"],
                            payload: oldStart
                        ))
                    }
                    _ = await PluginIngressPeer.$current.withValue(oldPeer) {
                        await antigravity.deferIngress(.init(
                            pluginID: "antigravity",
                            context: ["TMUX_PANE": "%0"],
                            payload: oldStop
                        ), emit: { _ in })
                    }
                    oldStopTask = try #require(await antigravity.pendingStops["%0"]?.task)
                }

                if scenario.oldWasAgent {
                    _ = await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                    #expect(manager.paneStates["%0"]?.agentSession?.processRuntimeID == oldRuntime)
                }

                // Stage 1: old server A's catalog refresh starts and suspends before returning no-server.
                stage.setValue(1)
                let oldCatalogTask = Task {
                    let panes = await coordinator.tmuxService.refreshPanes()
                    if scenario.refreshEntry == "periodicValidation" {
                        manager.updatePaneStates(from: panes, observedAt: coordinator.tmuxService.lastRefreshStartedAt)
                    }
                    return panes
                }
                for await _ in oldCatalogEntered.stream {
                    break
                }

                // New server B starts on %0, enters plugin ingress, and pauses in sidecar translation.
                if isOpenCode {
                    await openCodeSidecar.pauseIngress(forPane: "%0")
                } else {
                    await agySidecar.pauseIngress(forPane: "%0")
                }
                let newIngressJob = Task {
                    await PluginIngressPeer.$current.withValue(newPeer) {
                        if isOpenCode {
                            return await openCode.handleIngress(.init(
                                pluginID: "opencode",
                                context: ["TMUX_PANE": "%0"],
                                payload: Data(#"{"type":"ctrlx.session.selected","properties":{"sessionID":"ses_review"}}"#.utf8)
                            ))
                        }
                        return await antigravity.handleIngress(.init(
                            pluginID: "antigravity",
                            context: ["TMUX_PANE": "%0", "CTRLX_AGY_LS_ADDRESS": "127.0.0.1:1003", "CTRLX_AGY_CSRF_TOKEN": "new-tok"],
                            payload: newStart
                        ))
                    }
                }
                if isOpenCode {
                    await openCodeSidecar.waitUntilIngressEntered(paneID: "%0")
                } else {
                    await agySidecar.waitUntilIngressEntered(paneID: "%0")
                }

                // When oldWasAgent == false on Antigravity, also register a new pending stop from server B
                // to verify new pendingStops survive pruning (oldWasAgent == true keeps oldStop to verify cancellation).
                var newStopTask: Task<Void, Never>?
                if !isOpenCode, !scenario.oldWasAgent {
                    let deferredNewStop = await PluginIngressPeer.$current.withValue(newPeer) {
                        await antigravity.deferIngress(.init(
                            pluginID: "antigravity",
                            context: ["TMUX_PANE": "%0"],
                            payload: newStop
                        ), emit: { _ in })
                    }
                    #expect(deferredNewStop)
                    let pendingNewStop = try #require(await antigravity.pendingStops["%0"])
                    #expect(pendingNewStop.peer?.contains(processID: 303, runtimeID: newRuntime) == true)
                    newStopTask = pendingNewStop.task
                }

                // Independent process scan runs BEFORE old server A's empty catalog finishes.
                // Must NOT attach server B's PID 303 to server A's stale paneState.
                let overlappingDetected = await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(overlappingDetected?["%0"] == nil)
                #expect(manager.paneStates["%0"]?.workspaceIdentity == oldWorkspace)
                #expect(manager.paneStates["%0"]?.agentSession?.processRuntimeID != newRuntime)

                let prunedDone = AsyncStream<Void>.makeStream()
                manager.onClosedPanesPruned = { [weak coordinator] targets, windows in
                    capturedTargets.setValue(targets)
                    await coordinator?.pruneClosedPaneCaches(closedPanes: targets, prunedWindowIDs: windows)
                    prunedDone.continuation.yield(())
                }

                // Release old server A's empty refresh and wait for pruning to finish.
                releaseOldCatalog.continuation.yield(())
                let emptyPanes = await oldCatalogTask.value
                #expect(emptyPanes.isEmpty)
                if scenario.refreshEntry == "wirePaneRefresh" {
                    for await _ in published.stream {
                        break
                    }
                }
                for await _ in prunedDone.stream {
                    break
                }
                #expect(manager.paneStates.isEmpty)

                // Verify emitted ClosedPanePruneTarget never misattributes server B's PID 303 to server A.
                let emitted = capturedTargets.value
                #expect(emitted.count == 1)
                let target = try #require(emitted.first)
                #expect(target.paneID == "%0")
                #expect(target.serverProcessID == 7_001)
                #expect(target.observedAt != nil)
                #expect(target.processID != "303")
                #expect(target.runtimeID != newRuntime)
                if scenario.oldWasAgent {
                    #expect(target.processID == "202")
                    #expect(target.runtimeID == oldRuntime)
                } else {
                    #expect(target.processID == nil)
                    #expect(target.runtimeID == nil)
                }

                // Old server A records are evicted; new server B's pendingStop (when present) survives.
                if isOpenCode {
                    #expect(openCode.nativeControlIdentity(paneID: "%0", processID: 202, runtimeID: oldRuntime) == nil)
                } else {
                    #expect(oldStopTask?.isCancelled == true)
                    #expect(await antigravity.resolvedLSEndpoint(paneID: "%0", processID: "202", runtimeID: oldRuntime, conversationID: oldConv) == nil)
                    if let newStopTask {
                        #expect(!newStopTask.isCancelled)
                        #expect(await antigravity.pendingStops["%0"] != nil)
                    } else if scenario.oldWasAgent {
                        #expect(await antigravity.pendingStops["%0"] == nil)
                    }
                }

                // Stage 2: server B's metadata arrives, sidecar resumes, and native control works end-to-end.
                stage.setValue(2)
                let newPanes = await coordinator.tmuxService.refreshPanes()
                if scenario.refreshEntry == "wirePaneRefresh" {
                    for await _ in published.stream {
                        break
                    }
                } else {
                    manager.updatePaneStates(from: newPanes, observedAt: coordinator.tmuxService.lastRefreshStartedAt)
                }
                #expect(manager.paneStates["%0"]?.workspaceIdentity == newWorkspace)
                let rebound = await manager.refreshDetectedAgentSessions(processNamesByPlugin: names, refreshSnapshot: true)
                #expect(rebound?["%0"]?.processIDs == ["303"])

                if isOpenCode {
                    await openCodeSidecar.releaseIngress(forPane: "%0")
                } else {
                    await agySidecar.releaseIngress(forPane: "%0")
                }
                _ = await newIngressJob.value
                _ = manager.refreshAgentControlTargets()

                if isOpenCode {
                    #expect(openCode.nativeControlIdentity(paneID: "%0", processID: 303, runtimeID: newRuntime)?.state == .verified("ses_review"))
                    #expect(manager.paneStates["%0"]?.agentControlTarget?.conversationID == "ses_review")
                } else {
                    #expect(await antigravity.resolvedLSEndpoint(paneID: "%0", processID: "303", runtimeID: newRuntime, conversationID: newConv)?.address == "127.0.0.1:1003")
                    let context = AgentSessionControlContext(
                        paneID: "%0",
                        workspacePane: newWorkspace,
                        pluginID: "antigravity",
                        processID: "303",
                        runtimeID: newRuntime,
                        identityState: .verified(newConv),
                        workingDirectory: "/repo"
                    )
                    let renameResult = await antigravity.renameSessionNative("Next", context: context) { try $0() }
                    #expect(renameResult == .applied("Next"))
                    #expect(renameCalls.value == 1)
                }

                await openCode.shutdown()
                await antigravity.shutdown()
            }
        }

        @Test("R01: Cross-server paneLiveness does not retire old server's hook-owned session before pane close")
        func crossServerLivenessDoesNotRetireOldHookSession() {
            let alive = LockIsolated(true)
            let oldWorkspace = WorkspacePaneIdentity(serverID: "7001:100", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            withDependencies {
                var client = AgentSessionIdentityClient.previewValue
                client.runtimeID = { pid in
                    pid == "202" && alive.value ? "202:old" : nil
                }
                $0[AgentSessionIdentityClient.self] = client
            } operation: {
                let manager = makeWindowManager(panes: [makePane(paneId: "%0", pluginID: nil, runtimeID: nil, workspace: oldWorkspace)])
                let detectedOld = [
                    "%0": TmuxService.DetectedAgentPane(path: "/repo", pluginID: "claude-code", processIDs: ["202"], serverID: "7001:100"),
                ]
                let oldLiveness = [
                    "%0": TmuxService.PaneProcessLiveness(shellPID: "201", foregroundCommand: "claude", isDead: false, serverID: "7001:100"),
                ]
                let crossServerDeadLiveness = [
                    "%0": TmuxService.PaneProcessLiveness(shellPID: "302", foregroundCommand: "zsh", isDead: true, serverID: "7002:200"),
                ]
                let t0 = ContinuousClock.now

                manager.applyState(pluginID: "claude-code", sessionID: "conv-old", state: .working, tmuxPane: "%0", projectPath: "/repo")
                _ = manager.reconcileDetectedAgentSessions(detectedOld, paneLiveness: oldLiveness, capturedAt: t0)
                alive.setValue(false)

                // A dead/shell liveness reading from a different tmux server must be ignored.
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: crossServerDeadLiveness, capturedAt: t0.advanced(by: .seconds(5))))
                #expect(manager.paneStates["%0"]?.agentSession?.pluginID == "claude-code")
                #expect(manager.recordedAgentBinding(forPane: "%0")?.processID == "202")
            }
        }

        // MARK: - 5. Hook-owned dead process recovery (including R02 & R03 regressions)

        @Test("Hook-owned session retires after two spaced dead scans back at a known shell")
        func hookOwnedCrashedSessionRetiresAfterPositiveProof() {
            let alive = LockIsolated(true)
            withDependencies {
                var client = AgentSessionIdentityClient.previewValue
                client.runtimeID = { pid in
                    pid == "101" && alive.value ? "101:start" : nil
                }
                $0[AgentSessionIdentityClient.self] = client
            } operation: {
                let manager = makeWindowManager(panes: [makePane(paneId: "%5", pluginID: nil, runtimeID: nil)])
                let detectedClaude = ["%5": TmuxService.DetectedAgentPane(path: "/repo", pluginID: "claude-code", processIDs: ["101"])]
                let shellLiveness = ["%5": TmuxService.PaneProcessLiveness(shellPID: "100", foregroundCommand: "zsh", isDead: false)]
                let t0 = ContinuousClock.now

                // Establish hook-owned session + verified single-process owner.
                manager.applyState(pluginID: "claude-code", sessionID: "conv-1", state: .working, tmuxPane: "%5", projectPath: "/repo")
                _ = manager.reconcileDetectedAgentSessions(detectedClaude, paneLiveness: shellLiveness, capturedAt: t0)
                #expect(manager.paneStates["%5"]?.agentSession?.pluginID == "claude-code")

                // Process crashes without SessionEnd.
                alive.setValue(false)

                // Scan 1: records first dead observation, does NOT clear yet.
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // Cached/duplicate timestamp scan: must NOT double-count.
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // Scan 2 too soon (< 2s after scan 1): does NOT clear yet.
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(2))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // Scan 3 >= 2s after scan 1: positively confirmed dead at known shell -> clears cleanly.
                #expect(manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(3.5))))
                #expect(manager.paneStates["%5"]?.agentSession == nil)
                #expect(manager.paneStates["%5"]?.claudeSessionID == nil)
                #expect(manager.paneStates["%5"]?.agentControlTarget == nil)
            }
        }

        @Test("R02: Both automatic hook-owned retirement paths remove retired approval recovery entries while preserving active instances", arguments: [true, false])
        func automaticHookRetirementRemovesPersistedApprovalRecovery(isDeadPane: Bool) throws {
            let prefs = PreferencesService.inMemory()
            let activeAlive = LockIsolated(true)
            let retiringAlive = LockIsolated(true)
            let activeWorkspace = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let retiringWorkspace = WorkspacePaneIdentity(serverID: "srv", sessionID: activeWorkspace.sessionID, windowID: UUID(), paneID: UUID())

            try withDependencies {
                var client = AgentSessionIdentityClient.previewValue
                client.runtimeID = { pid in
                    if pid == "101", activeAlive.value {
                        return "101:active"
                    }
                    if pid == "202", retiringAlive.value {
                        return "202:retire"
                    }
                    return nil
                }
                $0[AgentSessionIdentityClient.self] = client
                $0[PreferencesService.self] = prefs
            } operation: {
                let manager = makeWindowManager(
                    panes: [
                        makePane(paneId: "%1", pluginID: nil, runtimeID: nil, workspace: activeWorkspace),
                        makePane(paneId: "%5", pluginID: nil, runtimeID: nil, workspace: retiringWorkspace),
                    ],
                    preferences: prefs
                )
                let detectedBoth: [String: TmuxService.DetectedAgentPane] = [
                    "%1": .init(path: "/repo", pluginID: "claude-code", processIDs: ["101"]),
                    "%5": .init(path: "/repo", pluginID: "claude-code", processIDs: ["202"]),
                ]
                let activeOnly: [String: TmuxService.DetectedAgentPane] = [
                    "%1": .init(path: "/repo", pluginID: "claude-code", processIDs: ["101"]),
                ]
                let t0 = ContinuousClock.now
                let shellLiveness: [String: TmuxService.PaneProcessLiveness] = [
                    "%1": .init(shellPID: "100", foregroundCommand: "claude", isDead: false),
                    "%5": .init(shellPID: "200", foregroundCommand: isDeadPane ? "" : "zsh", isDead: isDeadPane),
                ]

                manager.applyState(pluginID: "claude-code", sessionID: "conv-active", state: .idle, tmuxPane: "%1", projectPath: "/repo")
                manager.applyState(pluginID: "claude-code", sessionID: "conv-retire", state: .working, tmuxPane: "%5", projectPath: "/repo")
                _ = manager.reconcileDetectedAgentSessions(detectedBoth, paneLiveness: shellLiveness, capturedAt: t0)
                manager.setYoloMode(enabled: true, for: "%1")
                manager.setYoloMode(enabled: true, for: "%5")

                let activeBinding = try #require(AgentProcessBinding(
                    paneID: "%1",
                    workspacePane: activeWorkspace,
                    detected: .init(path: "/repo", pluginID: "claude-code", processIDs: ["101"]),
                    runtimeID: { _ in "101:active" }
                ))
                let retiringBinding = try #require(AgentProcessBinding(
                    paneID: "%5",
                    workspacePane: retiringWorkspace,
                    detected: .init(path: "/repo", pluginID: "claude-code", processIDs: ["202"]),
                    runtimeID: { _ in "202:retire" }
                ))
                #expect(AgentApprovalRecovery().restored(activeBinding)?.yolo == true)
                #expect(AgentApprovalRecovery().restored(retiringBinding)?.yolo == true)

                // Process in %5 exits without SessionEnd.
                retiringAlive.setValue(false)
                if isDeadPane {
                    #expect(manager.reconcileDetectedAgentSessions(activeOnly, paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                } else {
                    #expect(!manager.reconcileDetectedAgentSessions(activeOnly, paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                    #expect(manager.reconcileDetectedAgentSessions(activeOnly, paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(4))))
                }

                #expect(manager.paneStates["%5"]?.agentSession == nil)
                #expect(manager.paneStates["%1"]?.agentSession != nil)

                let reloaded = AgentApprovalRecovery()
                #expect(reloaded.restored(retiringBinding) == nil)
                #expect(reloaded.restored(activeBinding)?.yolo == true)
            }
        }

        @Test("R03: Intermediate detected Agent frame without verifiable single runtime resets dead-scan timer", arguments: ["multiplePeers", "transientMissingRuntime"])
        func intermediateUnverifiableAgentDetectionResetsDeadTimer(scenario: String) {
            let alive = LockIsolated(true)
            withDependencies {
                var client = AgentSessionIdentityClient.previewValue
                client.runtimeID = { pid in
                    pid == "101" && alive.value ? "101:start" : nil
                }
                $0[AgentSessionIdentityClient.self] = client
            } operation: {
                let manager = makeWindowManager(panes: [makePane(paneId: "%5", pluginID: nil, runtimeID: nil)])
                let detectedInitial = ["%5": TmuxService.DetectedAgentPane(path: "/repo", pluginID: "claude-code", processIDs: ["101"])]
                let shellLiveness = ["%5": TmuxService.PaneProcessLiveness(shellPID: "100", foregroundCommand: "zsh", isDead: false)]
                let agentLiveness = ["%5": TmuxService.PaneProcessLiveness(shellPID: "100", foregroundCommand: "claude", isDead: false)]
                let t0 = ContinuousClock.now

                manager.applyState(pluginID: "claude-code", sessionID: "conv-r03", state: .working, tmuxPane: "%5", projectPath: "/repo")
                _ = manager.reconcileDetectedAgentSessions(detectedInitial, paneLiveness: agentLiveness, capturedAt: t0)

                // Original PID dies -> t=1s first dead observation at zsh.
                alive.setValue(false)
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // t=3s: Agent detected again, but cannot verify a unique runtimeID.
                let intermediatePIDs: Set<String> = scenario == "multiplePeers" ? ["201", "202"] : ["201"]
                let detectedIntermediate = ["%5": TmuxService.DetectedAgentPane(path: "/repo", pluginID: "claude-code", processIDs: intermediatePIDs)]
                #expect(!manager.reconcileDetectedAgentSessions(detectedIntermediate, paneLiveness: agentLiveness, capturedAt: t0.advanced(by: .seconds(3))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // t=4s: Back at zsh — must start a NEW dead observation instead of reusing t=1s.
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(4))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // t=5.5s (< 2s after t=4s): still must NOT retire.
                #expect(!manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(5.5))))
                #expect(manager.paneStates["%5"]?.agentSession != nil)

                // t=6.5s (>= 2s after t=4s, 2nd consecutive dead scan): now retires cleanly.
                #expect(manager.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(6.5))))
                #expect(manager.paneStates["%5"]?.agentSession == nil)
            }
        }

        @Test("Hook-owned recovery never clears on intervening hook, non-shell foreground, unverified wrapper, or still-live PID; clears immediately on dead pane")
        func hookOwnedRecoverySafetyGuards() {
            let alive = LockIsolated(true)
            withDependencies {
                var client = AgentSessionIdentityClient.previewValue
                client.runtimeID = { pid in
                    pid == "101" && alive.value ? "101:start" : nil
                }
                $0[AgentSessionIdentityClient.self] = client
            } operation: {
                let detectedClaude = ["%5": TmuxService.DetectedAgentPane(path: "/repo", pluginID: "claude-code", processIDs: ["101"])]
                let shellLiveness = ["%5": TmuxService.PaneProcessLiveness(shellPID: "100", foregroundCommand: "zsh", isDead: false)]
                let wrapperLiveness = ["%5": TmuxService.PaneProcessLiveness(shellPID: "100", foregroundCommand: "my-wrapper", isDead: false)]
                let deadPaneLiveness = ["%5": TmuxService.PaneProcessLiveness(shellPID: "100", foregroundCommand: "", isDead: true)]
                let t0 = ContinuousClock.now

                // A. Unverified wrapper (never seen in process scan): never cleared.
                let unverified = makeWindowManager(panes: [makePane(paneId: "%5", pluginID: nil, runtimeID: nil)])
                unverified.applyState(pluginID: "claude-code", sessionID: "conv-u", state: .working, tmuxPane: "%5", projectPath: "/repo")
                alive.setValue(false)
                #expect(!unverified.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0))
                #expect(!unverified.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(5))))
                #expect(unverified.paneStates["%5"]?.agentSession != nil)

                // B. Non-shell foreground resets dead scan count and never clears.
                alive.setValue(true)
                let nonShell = makeWindowManager(panes: [makePane(paneId: "%5", pluginID: nil, runtimeID: nil)])
                nonShell.applyState(pluginID: "claude-code", sessionID: "conv-w", state: .working, tmuxPane: "%5", projectPath: "/repo")
                _ = nonShell.reconcileDetectedAgentSessions(detectedClaude, paneLiveness: shellLiveness, capturedAt: t0)
                alive.setValue(false)
                #expect(!nonShell.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                #expect(!nonShell.reconcileDetectedAgentSessions([:], paneLiveness: wrapperLiveness, capturedAt: t0.advanced(by: .seconds(5))))
                #expect(nonShell.paneStates["%5"]?.agentSession != nil)

                // C. Intervening hook resets dead scan count.
                alive.setValue(true)
                let hookReset = makeWindowManager(panes: [makePane(paneId: "%5", pluginID: nil, runtimeID: nil)])
                hookReset.applyState(pluginID: "claude-code", sessionID: "conv-h", state: .working, tmuxPane: "%5", projectPath: "/repo")
                _ = hookReset.reconcileDetectedAgentSessions(detectedClaude, paneLiveness: shellLiveness, capturedAt: t0)
                alive.setValue(false)
                #expect(!hookReset.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                // Intervening hook while original PID is gone drops stale owner so live replacement isn't killed.
                hookReset.applyState(pluginID: "claude-code", sessionID: "conv-h", state: .idle, tmuxPane: "%5", projectPath: "/repo")
                #expect(!hookReset.reconcileDetectedAgentSessions([:], paneLiveness: shellLiveness, capturedAt: t0.advanced(by: .seconds(5))))
                #expect(hookReset.paneStates["%5"]?.agentSession != nil)

                // D. Dead pane (remain-on-exit, pane_dead == 1) clears on the very first verified scan.
                alive.setValue(true)
                let deadPane = makeWindowManager(panes: [makePane(paneId: "%5", pluginID: nil, runtimeID: nil)])
                // Also verify seeding via process detection followed by matching applyState.
                _ = deadPane.reconcileDetectedAgentSessions(detectedClaude, paneLiveness: shellLiveness, capturedAt: t0)
                deadPane.applyState(pluginID: "claude-code", sessionID: "conv-d", state: .working, tmuxPane: "%5", projectPath: "/repo")
                alive.setValue(false)
                #expect(deadPane.reconcileDetectedAgentSessions([:], paneLiveness: deadPaneLiveness, capturedAt: t0.advanced(by: .seconds(1))))
                #expect(deadPane.paneStates["%5"]?.agentSession == nil)
            }
        }

        @Test("TmuxService.detectAgentProcessScanIfAvailable parses 5-field liveness and tolerates legacy 3-field stubs")
        func tmuxProcessScanParsesFiveAndThreeFieldOutputs() async throws {
            let sep = String(PaneInfo.fieldSeparator)
            try await withDependencies {
                $0[ProcessRunner.self].run = { executable, _, _, _ in
                    if executable == "/bin/ps" {
                        return ProcessResult(exitCode: 0, stdout: Data("100 1 zsh\n101 100 codex\n200 1 zsh\n".utf8), stderr: Data())
                    }
                    let output = [
                        "%1\(sep)100\(sep)codex\(sep)0\(sep)/repo/one",
                        "%2\(sep)200\(sep)zsh\(sep)1\(sep)/repo/two",
                        "%3\(sep)300\(sep)/repo/legacy",
                    ].joined(separator: "\n") + "\n"
                    return ProcessResult(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
                }
            } operation: {
                let tmux = TmuxService(tmuxPath: "/usr/bin/tmux")
                let scan = try #require(await tmux.detectAgentProcessScanIfAvailable(
                    processNamesByPlugin: ["codex": ["codex"]],
                    refreshSnapshot: true
                ))
                #expect(scan.detected["%1"]?.pluginID == "codex")
                #expect(scan.detected["%1"]?.path == "/repo/one")
                #expect(scan.paneLiveness["%1"] == .init(shellPID: "100", foregroundCommand: "codex", isDead: false))
                #expect(scan.paneLiveness["%2"] == .init(shellPID: "200", foregroundCommand: "zsh", isDead: true))
                // Legacy 3-field stub omits liveness so it can never trigger false dead-owner retirement.
                #expect(scan.paneLiveness["%3"] == nil)
            }
        }
    }
#endif
