import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CodexPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerRuntime
@testable import CtrlxServerWorkflows

struct AgentWorkflowAcceptanceHostTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeOperatorPeer() throws -> PluginIngressPeer {
        try #require(PluginIngressPeer.capture(peerPID: 901, userID: 501) { pid in
            switch pid {
            case 901: .init(processID: 901, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
            default: nil
            }
        })
    }

    private func makeObservation(
        name: String,
        pane: String,
        pid: Int32,
        directory: String
    ) -> AgentWorkflowObservation {
        AgentWorkflowObservation(
            pluginID: "codex",
            processID: pid,
            processRuntimeID: "rt-\(pid)",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: pane,
            conversationID: "conv-\(pid)",
            displayName: name,
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
    }

    @Test
    @MainActor
    func operatorCLIShowAndStartExpandAcceptanceBeforeRoleOverridesAndGateOldHost() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-acceptance-cli-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let roomID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let agents = try await store.reconcile([
            makeObservation(name: "Dev", pane: "%1", pid: 101, directory: dir.path),
            makeObservation(name: "Rev", pane: "%2", pid: 102, directory: dir.path),
            makeObservation(name: "QA", pane: "%3", pid: 103, directory: dir.path),
        ])
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in agents.map(AgentWorkflowObservation.init) },
            schedule: { _ in },
            now: { self.now }
        )
        let peer = try makeOperatorPeer()
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) }
        )
        let featureID = AgentWorkflowScenario.feature.presetID

        // 1. workflow.show --acceptance returns deterministic 3-role expanded definition including QA role ID!
        let showResp = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "show-1", method: "workflow.show", params: [
                "id": .string(featureID.uuidString),
                "acceptance": .bool(true),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, name in try await service.handle(command, operatorName: name) }
        )
        #expect(showResp.ok, "\(showResp.error?.message ?? "")")
        let shownDef = try #require(showResp.result?["definition"])
        let decodedDef = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(shownDef))
        #expect(decodedDef.agents.count == 3)
        #expect(decodedDef.agents.last == AgentWorkflowParticipant(agentInstanceID: AgentWorkflowScenario.feature.qaRoleID, name: "QA"))
        #expect(decodedDef.usesAcceptanceFeature)

        // 2. Old remote Host (supportsWorkflowEnhancements: true, supportsWorkflowAcceptance: false) rejects show/start --acceptance!
        let showOld = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "show-old", method: "workflow.show", params: [
                "id": .string(featureID.uuidString),
                "acceptance": .bool(true),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: "Old Mac",
            resolveHostID: { hostID },
            perform: { _, _ in throw AgentWorkflowError("Must not call old Host") },
            supportsWorkflowEnhancements: true,
            supportsWorkflowAcceptance: false
        )
        #expect(!showOld.ok && showOld.error?.code == "unsupported_on_remote_host")

        // 3. D5 legacy directory guard (!supportsDirectoryGuard) expands presetOptions BEFORE applyingRoleOverrides
        //    so binding the 3rd QA role succeeds when all 3 are in the same directory and rejects mismatch when QA is in a different directory!
        let bindingsSame = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode([
            AgentWorkflowScenario.feature.leadRoleID.uuidString: agents[0].target,
            AgentWorkflowScenario.feature.reviewerRoleID.uuidString: agents[1].target,
            AgentWorkflowScenario.feature.qaRoleID.uuidString: agents[2].target,
        ]))
        let startParams: [String: JSONValue] = [
            "id": .string(featureID.uuidString),
            "revision": .int(AgentWorkflowScenario.currentVersion),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))),
            "room_id": .string(roomID.uuidString),
            "acceptance": .bool(true),
            "commit": .bool(true),
            "role_bindings": bindingsSame,
        ]
        let startResp = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "start-legacy-dir-guard", method: "workflow.start", params: startParams),
            peer: peer,
            authorizer: authorizer,
            hostLabel: nil,
            resolveHostID: { hostID },
            perform: { command, name in try await service.handle(command, operatorName: name) },
            supportsDirectoryGuard: false,
            supportsRoomWorkflows: true,
            supportsWorkflowEnhancements: true,
            supportsWorkflowAcceptance: true
        )
        #expect(startResp.ok, "\(startResp.error?.message ?? "")")
        let startedRun = try #require(try await store.snapshot().runs.first)
        #expect(startedRun.instances.count == 3)
        #expect(startedRun.definition.nodes.contains { $0.name == "Design test cases" })
        #expect(startedRun.definition.nodes.contains { $0.name == "Verify test cases" })
        #expect(startedRun.definition.nodes.last?.name == "Commit")
        #expect(startedRun.presetOptions == .init(commit: true, acceptance: true))
    }

    @Test
    func orbieShowAndStartSupportAcceptanceOptionAndRPCAuthorizerIncludesReturnToLoop() async throws {
        // RPC routing & authorizer checks for workflow.returnToLoop
        #expect(CLICallerAuthorizer.requiresPeer(for: "workflow.returnToLoop"))

        // Remote Participant capability check rejects allowsLoopReentry dispatch when Peer lacks acceptance support!
        let dummyDelivery = AgentWorkflowDelivery(
            runID: UUID(),
            round: 1,
            invocationID: UUID(),
            toAgentID: UUID(),
            sources: [],
            input: .init(text: "Verify")
        )
        let dummyCall = AgentWorkflowInvocation(id: dummyDelivery.invocationID, nodeID: UUID(), round: 1, delivery: dummyDelivery, createdAt: now)
        let dummyInst = AgentWorkflowInstance(
            hostID: UUID(),
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "rt-42",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "c1",
            displayName: "QA",
            workingDirectory: "/work",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let reentryDispatch = RemoteWorkflowRequest.dispatchInvocation(
            RemoteWorkflowDispatchRequest(
                roomID: UUID(),
                runID: dummyDelivery.runID,
                invocation: dummyCall,
                instance: dummyInst,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )
        )
        #expect(throws: AgentWorkflowError.self) {
            try AppCoordinator.validateRemoteWorkflowPeerCapabilities(
                request: reentryDispatch,
                isConnected: true,
                hostRoomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
                hostSupportsRemoteModels: true,
                hostSupportsWorkflowEnhancements: true,
                hostSupportsWorkflowAcceptance: false,
                hostName: "LegacyQAHost"
            )
        }
        try AppCoordinator.validateRemoteWorkflowPeerCapabilities(
            request: reentryDispatch,
            isConnected: true,
            hostRoomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
            hostSupportsRemoteModels: true,
            hostSupportsWorkflowEnhancements: true,
            hostSupportsWorkflowAcceptance: true,
            hostName: "ModernQAHost"
        )
    }

    @Test
    @MainActor
    func operatorCLIPreservesLegacyHostRevisionForCommitAndReleaseAndRejectsMixedPresetOptions() async throws {
        let hostID = UUID()
        let roomID = UUID()
        let peer = try makeOperatorPeer()
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) }
        )

        // R4: Simulated rev-8 legacy Host (supportsWorkflowEnhancements: true, supportsWorkflowAcceptance: false).
        let showRev8Commit = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "show-rev8-commit", method: "workflow.show", params: [
                "id": .string(AgentWorkflowScenario.feature.presetID.uuidString),
                "commit": .bool(true),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: "Rev8 Mac",
            resolveHostID: { hostID },
            perform: { _, _ in
                var def = try AgentWorkflowScenario.feature.builtInDefinition(hostID: hostID)
                def.revision = 8
                var resp = AgentWorkflowResponse(hostID: hostID)
                resp.definition = def
                return resp
            },
            supportsWorkflowEnhancements: true,
            supportsWorkflowAcceptance: false
        )
        #expect(showRev8Commit.ok, "\(showRev8Commit.error?.message ?? "")")
        let rev8CommitDef = try JSONDecoder().decode(
            AgentWorkflowDefinition.self,
            from: JSONEncoder().encode(try #require(showRev8Commit.result?["definition"]))
        )
        #expect(rev8CommitDef.revision == 8)
        #expect(rev8CommitDef.nodes.last?.name == "Commit")

        let showRev8Release = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "show-rev8-release", method: "workflow.show", params: [
                "id": .string(AgentWorkflowScenario.release.presetID.uuidString),
                "publish": .bool(true),
                "requires_artifacts": .bool(false),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: "Rev8 Mac",
            resolveHostID: { hostID },
            perform: { _, _ in
                var def = try AgentWorkflowScenario.release.builtInDefinition(hostID: hostID)
                def.revision = 8
                var resp = AgentWorkflowResponse(hostID: hostID)
                resp.definition = def
                return resp
            },
            supportsWorkflowEnhancements: true,
            supportsWorkflowAcceptance: false
        )
        #expect(showRev8Release.ok, "\(showRev8Release.error?.message ?? "")")
        let rev8ReleaseDef = try JSONDecoder().decode(
            AgentWorkflowDefinition.self,
            from: JSONEncoder().encode(try #require(showRev8Release.result?["definition"]))
        )
        #expect(rev8ReleaseDef.revision == 8)
        #expect(rev8ReleaseDef.nodes.contains { $0.name == "Publish once" })

        // R5: Mixing nested preset_options with top-level acceptance MUST fail with invalid_params
        // on both workflow.show and workflow.start (never silently dropping acceptance).
        let mixedShow = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "mixed-show", method: "workflow.show", params: [
                "id": .string(AgentWorkflowScenario.feature.presetID.uuidString),
                "preset_options": .object(["commit": .bool(true)]),
                "acceptance": .bool(true),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: "Rev8 Mac",
            resolveHostID: { hostID },
            perform: { _, _ in throw AgentWorkflowError("Must not call Host on mixed preset options") },
            supportsWorkflowEnhancements: true,
            supportsWorkflowAcceptance: false
        )
        #expect(!mixedShow.ok && mixedShow.error?.code == "invalid_params")

        let mixedStart = await WorkflowOperatorCLIService.handle(
            JSONRPCRequest(id: "mixed-start", method: "workflow.start", params: [
                "id": .string(AgentWorkflowScenario.feature.presetID.uuidString),
                "revision": .int(8),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))),
                "room_id": .string(roomID.uuidString),
                "preset_options": .object(["commit": .bool(true)]),
                "acceptance": .bool(true),
            ]),
            peer: peer,
            authorizer: authorizer,
            hostLabel: "Rev8 Mac",
            resolveHostID: { hostID },
            perform: { _, _ in throw AgentWorkflowError("Must not call Host on mixed preset options") },
            supportsWorkflowEnhancements: true,
            supportsWorkflowAcceptance: false
        )
        #expect(!mixedStart.ok && mixedStart.error?.code == "invalid_params")
    }

    @Test
    @MainActor
    func dispatcherUnconfirmedSubmissionProtectsDelegatedQAFromBindingStaleTurnAcrossRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-3b-disp-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let originalQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 30,
            processRuntimeID: "501:30:10:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-disp",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedQA = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: originalQA.workspacePane,
            paneID: "%3",
            conversationID: "conv-qa-disp",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let resumedPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })

        let delegatedURL = dir.appendingPathComponent("delegated.json")
        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        _ = try await localStore.reconcile([AgentWorkflowObservation(resumedQA)])
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [originalQA.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: originalQA.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: originalQA,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "disp-t1",
            transcriptPath: "/tmp/qa-disp.jsonl",
            conversationID: originalQA.conversationID,
            prompt: "Verify"
        )

        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [resumedQA] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            AppCoordinator()
        }
        coordinator.agentWorkflowDelegatedRuntime = runtime

        let currentReady = LockIsolated(false)
        let dispatcher = PluginEventDispatcher(
            onWorkflow: { event, peer in
                await coordinator.handleAgentWorkflowEvent(event, peer: peer)
            },
            onUnconfirmedSubmission: { event, peer in
                await coordinator.handleAgentWorkflowEvent(event, peer: peer, unconfirmedSubmission: true)
            },
            withCurrentEvent: { _, _, _, operation in
                guard currentReady.value else { return false }
                await operation()
                return true
            }
        )

        // 1. With `withCurrentEvent == false`, resumed QA's T2 `.submitted` routes through `onUnconfirmedSubmission`
        //    -> `AppCoordinator.handleAgentWorkflowEvent(..., unconfirmedSubmission: true)` -> `delegatedRuntime.receiveUnconfirmedSubmission`.
        let t2Submitted = PluginEvent(
            pluginID: "codex",
            sessionID: "conv-qa-disp",
            state: .working,
            tmuxPane: "%3",
            workflow: .init(kind: .submitted, nativeTurnID: "disp-t2", transcriptPath: "/tmp/qa-disp.jsonl", text: "Resumed T2")
        )
        await dispatcher.dispatch(t2Submitted, ingressPeer: resumedPeer)

        // 2. Identity recovers (`withCurrentEvent == true`), and resumed QA calls `return-to-loop`:
        //    MUST be rejected (`workflow_denied`) both before AND after reloading `delegated.json` (Participant restart)!
        currentReady.setValue(true)
        let service = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: delegatedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let deniedBeforeRestart = await service.handle(
            .init(id: "disp-deny-1", method: "workflow.returnToLoop", params: [
                "invocationId": .string(callID.uuidString),
                "reason": .string("TC1 failed"),
            ]),
            peer: resumedPeer
        )
        #expect(!deniedBeforeRestart.ok && deniedBeforeRestart.error?.code == "workflow_denied")
        let afterUnconfirmed = try #require(try await delegatedStore.invocation(id: callID))
        #expect(afterUnconfirmed.stepTurn?.id == "disp-t1")
        #expect(afterUnconfirmed.acceptanceDecision == nil && afterUnconfirmed.stepTurn?.completionRequested == false)
        #expect(afterUnconfirmed.unconfirmedSubmission?.nativeTurnID == "disp-t2")

        let reloadedStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        let reloadedService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: reloadedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let deniedAfterRestart = await reloadedService.handle(
            .init(id: "disp-deny-2", method: "workflow.returnToLoop", params: [
                "invocationId": .string(callID.uuidString),
                "reason": .string("TC1 failed after restart"),
            ]),
            peer: resumedPeer
        )
        #expect(!deniedAfterRestart.ok && deniedAfterRestart.error?.code == "workflow_denied")

        // 3. Preserved path & Round 8 R1 (#3-b · #1): Once `withCurrentEvent == true` and T2 `.submitted` is
        //    genuinely accepted through Dispatcher, an unrelated different-session peer routing through
        //    `onUnconfirmedSubmission` (`withCurrentEvent == false`) with a spoofed sessionID MUST NOT record
        //    `unconfirmedSubmission` or block legitimate T2 from completing and settling `.succeeded`!
        let differentSessionSamePane = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 40,
            processRuntimeID: "501:40:50:0",
            workspacePane: originalQA.workspacePane,
            paneID: "%3",
            conversationID: "conv-qa-OTHER",
            displayName: "OtherQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let differentSessionPeer = try #require(PluginIngressPeer.capture(peerPID: 400, userID: 501) { pid in
            switch pid {
            case 400: .init(processID: 400, parentProcessID: 40, userID: 501, startSeconds: 51, startMicroseconds: 0)
            case 40: .init(processID: 40, parentProcessID: 1, userID: 501, startSeconds: 50, startMicroseconds: 0)
            default: nil
            }
        })
        let reloadedRuntime = AgentWorkflowDelegatedRuntime(
            delegatedStore: reloadedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp-2"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [resumedQA, differentSessionSamePane] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )
        coordinator.agentWorkflowDelegatedRuntime = reloadedRuntime
        await dispatcher.dispatch(t2Submitted, ingressPeer: resumedPeer)

        // Dispatch spoofed event from `differentSessionPeer` via `onUnconfirmedSubmission` (`withCurrentEvent == false`):
        // catalog proves PID 40 owns `"conv-qa-OTHER"`, so legitimate T2 MUST stay clean (`unconfirmedSubmission == nil`).
        currentReady.setValue(false)
        await dispatcher.dispatch(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-disp",
                state: .working,
                tmuxPane: "%3",
                workflow: .init(kind: .submitted, nativeTurnID: "spoof-other-t99", transcriptPath: "/tmp/qa-disp.jsonl", text: "Spoofed session")
            ),
            ingressPeer: differentSessionPeer
        )
        currentReady.setValue(true)
        let afterSpoof = try #require(try await reloadedStore.invocation(id: callID))
        #expect(afterSpoof.stepTurn?.id == "disp-t2" && afterSpoof.unconfirmedSubmission == nil)

        let okOnT2 = await reloadedService.handle(
            .init(id: "disp-ok-t2", method: "workflow.returnToLoop", params: [
                "invocationId": .string(callID.uuidString),
                "reason": .string("TC1 failed on T2"),
            ]),
            peer: resumedPeer
        )
        #expect(okOnT2.ok, "\(okOnT2.error?.message ?? "")")
        await dispatcher.dispatch(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-disp",
                state: .doneWorking(summary: "TC1 Fail report"),
                tmuxPane: "%3",
                workflow: .init(kind: .stopCandidate, nativeTurnID: "disp-t2", transcriptPath: "/tmp/qa-disp.jsonl", text: "TC1 Fail report")
            ),
            ingressPeer: resumedPeer
        )
        let settled = try #require(try await reloadedStore.invocation(id: callID))
        #expect(settled.status == .succeeded && settled.stepTurn?.id == "disp-t2")
        #expect(settled.acceptanceDecision?.outcome == .returnToLoop && settled.unconfirmedSubmission == nil)
    }

    @Test
    @MainActor
    func coordinatorDeactivateFlushesPendingDelegatedUnconfirmedSubmissionBeforeShutdown() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-3b-shutdown-\(UUID())")
        let storeDir = dir.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let qaHostID = UUID()
        let roomID = UUID()
        let runID = UUID()
        let callID = UUID()
        let qa = AgentWorkflowInstance(
            hostID: qaHostID,
            pluginID: "codex",
            processID: 50,
            processRuntimeID: "501:50:60:0",
            workspacePane: .init(serverID: "tmux-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%3",
            conversationID: "conv-qa-shutdown",
            displayName: "RemoteQA",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let qaPeer = try #require(PluginIngressPeer.capture(peerPID: 500, userID: 501) { pid in
            switch pid {
            case 500: .init(processID: 500, parentProcessID: 50, userID: 501, startSeconds: 61, startMicroseconds: 0)
            case 50: .init(processID: 50, parentProcessID: 1, userID: 501, startSeconds: 60, startMicroseconds: 0)
            default: nil
            }
        })

        let delegatedURL = storeDir.appendingPathComponent("delegated.json")
        let localStore = AgentWorkflowStore(fileURL: dir.appendingPathComponent("local.json"), hostID: qaHostID)
        _ = try await localStore.reconcile([AgentWorkflowObservation(qa)])
        let delegatedStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        _ = try await delegatedStore.reserve(
            runID: runID,
            coordinatorPairID: "coord",
            roomID: roomID,
            agentIDs: [qa.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let call = AgentWorkflowInvocation(
            id: callID,
            nodeID: UUID(),
            round: 1,
            delivery: .init(runID: runID, round: 1, invocationID: callID, toAgentID: qa.id, sources: [], input: .init(text: "Verify")),
            createdAt: now
        )
        _ = try await delegatedStore.beginDispatch(
            .init(
                roomID: roomID,
                runID: runID,
                invocation: call,
                instance: qa,
                nodeName: "Verify test cases",
                nodeCompletion: .explicit,
                allowsFinish: false,
                allowsLoopExit: false,
                allowsLoopReentry: true,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            ),
            coordinatorPairID: "coord"
        )
        _ = try await delegatedStore.accept(
            invocationID: callID,
            turnID: "sd-t1",
            transcriptPath: "/tmp/qa-sd.jsonl",
            conversationID: qa.conversationID,
            prompt: "Verify"
        )

        let runtime = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStore,
            gate: AgentWorkflowInputGate(),
            temporaryDirectory: dir.appendingPathComponent("rt-tmp"),
            isAuthorized: { _, _ in true },
            localOccupiedAgents: { [] },
            refreshCatalog: { [qa] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provider: { _ in CodexPluginCore() },
            verifyReplyOverride: { event, _ in event.text },
            now: { self.now }
        )

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            AppCoordinator()
        }
        coordinator.agentWorkflowDelegatedStore = delegatedStore
        coordinator.agentWorkflowDelegatedRuntime = runtime

        // T2 `.submitted` arrives while directory is read-only -> `accept` fails, only in-memory protection exists.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: storeDir.path)
        _ = await runtime.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: "conv-qa-shutdown",
                state: .working,
                tmuxPane: "%3",
                workflow: .init(kind: .submitted, nativeTurnID: "sd-t2", transcriptPath: "/tmp/qa-sd.jsonl", text: "Shutdown T2")
            ),
            peer: qaPeer
        )
        // Restore permissions and shut down directly WITHOUT issuing any command or ledger write first!
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)
        await coordinator.stopAgentWorkflows()
        #expect(coordinator.agentWorkflowDelegatedStore == nil)

        // Rebuild fresh Store + AgentService from `delegated.json`: stale T1 MUST STILL be denied!
        let reloadedStore = AgentWorkflowDelegatedStore(fileURL: delegatedURL, hostID: qaHostID, now: { self.now })
        let reloadedService = AgentWorkflowAgentService(
            store: localStore,
            delegatedStore: reloadedStore,
            inspect: { $0 },
            synchronizeEvents: { _ in },
            provider: { _ in CodexPluginCore() },
            now: { self.now }
        )
        let deniedAfterShutdown = await reloadedService.handle(
            .init(id: "sd-deny", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: qaPeer
        )
        #expect(!deniedAfterShutdown.ok && deniedAfterShutdown.error?.code == "workflow_denied")
        let reloadedInv = try #require(try await reloadedStore.invocation(id: callID))
        #expect(reloadedInv.stepTurn?.id == "sd-t1" && reloadedInv.unconfirmedSubmission?.nativeTurnID == "sd-t2")
    }
}
