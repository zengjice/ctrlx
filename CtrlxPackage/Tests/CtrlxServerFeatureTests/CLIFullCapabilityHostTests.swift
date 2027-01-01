import CtrlxLoopbackTestSupport
import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CodexPluginCore
import CoreGraphics
import CryptoKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import CtrlxSimulatorProtocol
import Darwin
import Dependencies
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

struct CLIFullCapabilityHostTests {
    // MARK: - 4-Tier Caller Authorization Security Matrix

    @Test
    func authorizerRejectsAgentProcessEvenWithoutTmuxEnvAndFailsClosedOnNilPeer() async throws {
        let agentPeer = try #require(makePeer(chain: [
            .init(processID: 500, parentProcessID: 400, userID: 501, startSeconds: 10, startMicroseconds: 0),
            .init(processID: 400, parentProcessID: 300, userID: 501, startSeconds: 9, startMicroseconds: 0),
        ]))
        let shellChildPeer = try #require(makePeer(chain: [
            .init(processID: 601, parentProcessID: 300, userID: 501, startSeconds: 20, startMicroseconds: 0),
            .init(processID: 300, parentProcessID: 1, userID: 501, startSeconds: 1, startMicroseconds: 0),
        ]))
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 900, parentProcessID: 1, userID: 501, startSeconds: 30, startMicroseconds: 0),
        ]))

        let confirmCalls = LockCounter()
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: {
                ManagedAgentProcessSnapshot(
                    agents: [.init(processID: 400, runtimeID: "501:400:9:0")],
                    agentPaneShellPIDs: [300]
                )
            },
            confirmOperator: { _, _, _ in
                confirmCalls.increment()
                return .approved
            }
        )

        try await authorizer.authorize(.generalLocal, peer: nil)
        try await authorizer.authorize(.generalLocal, peer: agentPeer)

        await #expect(throws: CLICallerAuthorizationError.self) {
            try await authorizer.authorize(.selfAgent, peer: nil)
        }

        for deniedPeer in [nil as PluginIngressPeer?, agentPeer, shellChildPeer] {
            do {
                try await authorizer.authorize(.operatorStandard, peer: deniedPeer)
                Issue.record("Expected Tier 3A denial")
            } catch let error as CLICallerAuthorizationError {
                #expect(error.code == "operator_only")
            }
        }

        do {
            try await authorizer.authorize(
                .operatorHumanConfirmed(title: "Approve?", message: "Confirm"),
                peer: agentPeer
            )
            Issue.record("Expected Tier 3B denial for Agent caller")
        } catch let error as CLICallerAuthorizationError {
            #expect(error.code == "operator_only")
            #expect(confirmCalls.value == 0)
        }

        try await authorizer.authorize(.operatorStandard, peer: operatorPeer)
        try await authorizer.authorize(
            .operatorHumanConfirmed(title: "Approve?", message: "Confirm"),
            peer: operatorPeer
        )
        #expect(confirmCalls.value == 1)
    }

    // MARK: - R25: Settings operatorCLIEnabled Persistence & Authorizer Enforcement

    @Test
    @MainActor
    func appSettingsOperatorCLIEnabledPersistsAndControlsAuthorizer() async throws {
        let prefs = PreferencesService.inMemory()
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 910, parentProcessID: 1, userID: 501, startSeconds: 30, startMicroseconds: 0),
        ]))
        try await withDependencies {
            $0[PreferencesService.self] = prefs
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            #expect(settings.operatorCLIEnabled == true)
            settings.operatorCLIEnabled = false

            // Recreating AppSettings reloads the persisted setting.
            let reloaded = AppSettings()
            #expect(reloaded.operatorCLIEnabled == false)

            let authorizer = CLICallerAuthorizer(
                isOperatorCLIEnabled: {
                    prefs.optionalBool(CLICallerAuthorizer.operatorCLIEnabledPreferenceKey) ?? true
                },
                managedAgents: { ManagedAgentProcessSnapshot(agents: []) }
            )
            // Read-only Tier 0 still succeeds while Tier 3A fails with operator_disabled.
            try await authorizer.authorize(.generalLocal, peer: operatorPeer)
            do {
                try await authorizer.authorize(.operatorStandard, peer: operatorPeer)
                Issue.record("Expected operator_disabled when toggle is off")
            } catch let error as CLICallerAuthorizationError {
                #expect(error.code == "operator_disabled")
            }
        }
    }

    // MARK: - R01, R13, R14, R15, R27, R28: Real AgentWorkflowService Integration

    @Test
    @MainActor
    func workflowOperatorCLIServiceMutatesRealStoreHandlesConflictsPaginationApprovalsAndAttachments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-wf-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 42,
            processRuntimeID: "501:42:100:0",
            workspacePane: .init(serverID: "srv-1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conv-1",
            displayName: "Builder",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["text/plain"]),
            readiness: .ready
        )
        let instance = try #require(await store.reconcile([obs]).first)
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obs] },
            schedule: { _ in }
        )

        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 920, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let capturedPrompts = LockArray<String>()
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) },
            confirmOperator: { _, message, _ in
                capturedPrompts.append(message)
                return .approved
            }
        )

        func call(_ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
            await WorkflowOperatorCLIService.handle(
                JSONRPCRequest(id: UUID().uuidString, method: method, params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    try await service.handle(command, operatorName: operatorName)
                }
            )
        }

        // 1. R01: save definition with real expectedHostID succeeds; mismatched expected_host_id fails
        let node = AgentWorkflowNode(name: "Build", agentInstanceID: instance.id)
        var def = AgentWorkflowDefinition(
            name: "Deploy Pipeline",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        )
        def.tags = ["release", "prod"]
        let defJSON = try JSONValue(encoding: def)
        let badSave = await call("workflow.save", ["definition": defJSON, "expected_host_id": .string(UUID().uuidString)])
        #expect(!badSave.ok)

        let saved = await call("workflow.save", ["definition": defJSON])
        #expect(saved.ok)
        let savedRev = try #require(saved.result?["definition"]?.objectValue?["revision"]?.intValue)

        // 2. R27 & R28: upload attachment, start with attachment_ids + notify=true
        let sampleFile = dir.appendingPathComponent("notes.txt")
        try Data("release notes".utf8).write(to: sampleFile)
        let uploadResp = await withDependencies {
            $0[CLIFileReader.self] = .liveValue
        } operation: {
            await call("workflow.attachment.upload", ["path": .string(sampleFile.path)])
        }
        #expect(uploadResp.ok)
        let attachmentID = try #require(uploadResp.result?["attachment_id"]?.stringValue)

        let reqID1 = UUID().uuidString
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        let start1 = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(savedRev),
            "request_id": .string(reqID1),
            "expires_at": .string(expires),
            "initial_input": .object(["text": .string("Ship v1"), "attachmentIDs": .array([])]),
            "attachment_ids": .array([.string(attachmentID)]),
            "notify": .bool(true),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(start1.ok)
        let run1ID = try #require(start1.result?["run"]?.objectValue?["summary"]?.objectValue?["id"]?.stringValue)
        let run1Rev = try #require(start1.result?["run"]?.objectValue?["summary"]?.objectValue?["revision"]?.intValue)
        let storedRun = try #require(await store.snapshot().runs.first { $0.id.uuidString == run1ID })
        #expect(storedRun.definition.initialInput.attachmentIDs.map { $0.uuidString } == [attachmentID])
        #expect(storedRun.definition.notifyOnAgentCompletion == true)

        // 3. R13: starting a second run on the same busy participating Agent returns structured workflow_start_rejected
        let startConflict = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(savedRev),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!startConflict.ok)
        #expect(startConflict.error?.code == "workflow_start_rejected")
        #expect(startConflict.error?.message.contains("Deploy Pipeline") == true)

        // 4. R01: pause -> resume -> end all succeed with valid expectedHostID
        let paused = await call("workflow.pause", ["id": .string(run1ID), "revision": .int(run1Rev)])
        #expect(paused.ok)
        let revAfterPause = try #require(paused.result?["run"]?.objectValue?["summary"]?.objectValue?["revision"]?.intValue)

        let resumed = await call("workflow.resume", ["id": .string(run1ID), "revision": .int(revAfterPause)])
        #expect(resumed.ok)
        let revAfterResume = try #require(resumed.result?["run"]?.objectValue?["summary"]?.objectValue?["revision"]?.intValue)

        let ended = await call("workflow.end", ["id": .string(run1ID), "revision": .int(revAfterResume)])
        #expect(ended.ok)

        // 5. R15 & R28: >40 definitions cross-page filtering by query, tag, and limit
        for i in 1...42 {
            let n = AgentWorkflowNode(name: "Step \(i)", agentInstanceID: instance.id)
            var extra = AgentWorkflowDefinition(
                name: i == 42 ? "Needle Target 42" : "Bulk Workflow \(i)",
                hostID: hostID,
                nodes: [n],
                edges: [],
                entryNodeID: n.id
            )
            extra.tags = i == 42 ? ["special"] : ["bulk"]
            _ = try await store.saveDefinition(extra, expectedRevision: nil)
        }
        let filteredDefs = await call("workflow.list", ["query": .string("Needle"), "tag": .string("special"), "limit": .int(5)])
        #expect(filteredDefs.ok)
        let defItems = filteredDefs.result?["definitions"]?.objectValue?["items"]?.arrayValue ?? []
        #expect(defItems.count == 1)
        #expect(defItems.first?.objectValue?["name"]?.stringValue == "Needle Target 42")

        // 6. R14: rich approval listing and distinguishable confirmation prompts + stale rejection
        let buildNode = AgentWorkflowNode(
            name: "Build Candidate",
            agentInstanceID: instance.id,
            input: .init(text: "Build release candidate"),
            initialTask: .omit
        )
        let gateNode = AgentWorkflowNode(name: "Human Gate", approval: "Approve release", requiresArtifacts: false)
        var actionNode = AgentWorkflowNode(
            name: "Publish Release",
            agentInstanceID: instance.id,
            input: .init(text: "Publish the approved candidate"),
            initialTask: .omit
        )
        actionNode.approvalID = gateNode.id
        var gatedDef = AgentWorkflowDefinition(
            name: "Release Flow",
            hostID: hostID,
            nodes: [buildNode, gateNode, actionNode],
            edges: [
                .init(source: buildNode.id, target: gateNode.id),
                .init(source: gateNode.id, target: actionNode.id),
            ],
            entryNodeID: buildNode.id
        )
        gatedDef = try await store.saveDefinition(gatedDef, expectedRevision: nil)
        let approvalRun = try await store.start(
            definitionID: gatedDef.id,
            expectedRevision: gatedDef.revision,
            requestID: UUID(),
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let approvalInvocationID = UUID()
        var archive = try await store.snapshot()
        let runIdx = try #require(archive.runs.firstIndex { $0.id == approvalRun.id })
        var inv = AgentWorkflowInvocation(
            id: approvalInvocationID,
            nodeID: gateNode.id,
            round: 1,
            delivery: .init(
                runID: approvalRun.id,
                round: 1,
                invocationID: approvalInvocationID,
                toAgentID: nil,
                sources: [],
                input: .init(text: "Deploy build 42 to staging")
            ),
            createdAt: .now
        )
        inv.status = .pending
        inv.approval = AgentWorkflowApproval(
            actionID: actionNode.id,
            target: instance,
            expiresAt: .now.addingTimeInterval(600),
            artifactsVerified: true
        )
        archive.runs[runIdx].invocations.append(inv)
        archive.runs[runIdx].status = .paused
        archive.runs[runIdx].revision += 1
        let updatedApprovalRevision = archive.runs[runIdx].revision
        try await store.commit(archive)

        let approvalsResp = await call("workflow.approvals", ["run_id": .string(approvalRun.id.uuidString)])
        #expect(approvalsResp.ok)
        let approvalEntries = approvalsResp.result?["approvals"]?.arrayValue ?? []
        #expect(approvalEntries.count == 1)
        let entry = try #require(approvalEntries.first?.objectValue)
        #expect(entry["action_node_name"]?.stringValue == "Publish Release")
        #expect(entry["target_agent"]?.stringValue == "Builder")
        #expect(entry["artifacts_verified"]?.boolValue == true)
        #expect(entry["proposal_excerpt"]?.stringValue?.contains("Deploy build 42") == true)

        // Stale revision fails BEFORE prompting human!
        let staleDecide = await call("workflow.decide_approval", [
            "run_id": .string(approvalRun.id.uuidString),
            "invocation_id": .string(approvalInvocationID.uuidString),
            "revision": .int(updatedApprovalRevision + 99),
            "approve": .bool(true),
        ])
        #expect(!staleDecide.ok)
        #expect(capturedPrompts.snapshot.isEmpty)

        // Valid approval shows rich prompt with action + agent + artifacts + proposal + note
        let approved = await call("workflow.decide_approval", [
            "run_id": .string(approvalRun.id.uuidString),
            "approval_id": .string(approvalInvocationID.uuidString),
            "approve": .bool(true),
            "note": .string("Verified CI green"),
        ])
        #expect(approved.ok)
        let prompts = capturedPrompts.snapshot
        #expect(prompts.count == 1)
        #expect(prompts[0].contains("Publish Release"))
        #expect(prompts[0].contains("Builder"))
        #expect(prompts[0].contains("Verified against Git HEAD"))
        #expect(prompts[0].contains("Deploy build 42"))
        #expect(prompts[0].contains("Verified CI green"))
    }

    // MARK: - R02: Real OrbiterCLIService -> handleOrbieChat Integration

    @Test
    @MainActor
    func orbiterCLIServiceMutatesRealOrbieAndOrbitersAndRejectsStaleExpectations() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let mainOrbie = await f.orbie()
        try await mainOrbie.create(pluginID: "codex", providerID: nil)
        let orbiters = await f.orbiters()

        let coordinator = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let c = AppCoordinator()
            c.agentRuntimeCatalog = f.catalog
            c.agentMessages = f.interaction
            c.orbie = mainOrbie
            c.orbiters = orbiters
            return c
        }

        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 930, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(
            isOperatorCLIEnabled: { true },
            managedAgents: { ManagedAgentProcessSnapshot(agents: []) }
        )

        func call(_ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
            await OrbiterCLIService.handle(
                JSONRPCRequest(id: UUID().uuidString, method: method, params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                resolveHostID: { f.hostID },
                perform: { command in
                    try await coordinator.handleOrbieChat(command)
                }
            )
        }

        // Save new Orbiter bot -> succeeds with expectedHostID
        var bot = OrbiterBot()
        bot.name = "Release Watcher"
        bot.instructions = "Check release tags"
        bot.directory = f.root.path
        let saved = try await call("orbiter.save", ["bot": JSONValue(encoding: bot)])
        #expect(saved.ok)
        let botConvID = try #require(saved.result?["createdConversationID"]?.stringValue)

        // Disable then re-enable bot via orbiter.set_state
        let disabled = await call("orbiter.set_state", ["id": .string(botConvID), "revision": .int(1), "state": .string("disabled")])
        #expect(disabled.ok)
        let enabled = await call("orbiter.set_state", ["id": .string(botConvID), "revision": .int(2), "state": .string("active")])
        #expect(enabled.ok)

        // Main Orbie send binds expectedHostID + expectedCreationID + expectedInstance, and idempotent retry writes once
        let msgID = UUID().uuidString
        let sent = await call("orbiter.send", ["id": .string("orbie"), "text": .string("Check status"), "message_id": .string(msgID)])
        #expect(sent.ok)
        #expect(f.writes.count == 1)
        let retry = await call("orbiter.send", ["id": .string("orbie"), "text": .string("Check status"), "message_id": .string(msgID)])
        #expect(retry.ok)
        #expect(f.writes.count == 1)

        // Stale conversation expectation is rejected
        let stale = await call("orbiter.send", [
            "id": .string("orbie"),
            "text": .string("Wrong target"),
            "expected_conversation_id": .string("nonexistent-conv"),
        ])
        #expect(!stale.ok)

        // Main Orbie disable/enable succeeds
        let mainOff = await call("orbiter.main.set_enabled", ["enabled": .bool(false)])
        #expect(mainOff.ok)
        let mainOn = await call("orbiter.main.set_enabled", ["enabled": .bool(true)])
        #expect(mainOn.ok)
    }

    // MARK: - R03, R04, R05, R08, R20, R21: CLIRemoteHostBridge Parity & Cross-Session Safety

    @Test
    @MainActor
    func remoteHostBridgeParityCapabilitiesTargetsAndKeyMapping() async throws {
        // R21: mapTmuxKey maps space/delete/all documented keys and rejects unknown keys
        #expect(try CLIRemoteHostBridge.mapTmuxKey("space") == .space)
        #expect(try CLIRemoteHostBridge.mapTmuxKey("delete") == .delete)
        #expect(try CLIRemoteHostBridge.mapTmuxKey("enter") == .enter)
        #expect(try CLIRemoteHostBridge.mapTmuxKey("backtab") == .backtab)
        #expect(try CLIRemoteHostBridge.mapTmuxKey("pageup") == .pageUp)
        #expect(try CLIRemoteHostBridge.mapTmuxKey("C-c") == .ctrl("c"))
        #expect(throws: APIError.self) { _ = try CLIRemoteHostBridge.mapTmuxKey("bogus-key") }

        // R03: capability table dynamically filters by SessionStateMessage including capability-gated pane.capture / session.select
        let allMethods = Set(CLIRemoteHostBridge.bridgedMethods)
        #expect(allMethods.contains("pane.capture"))
        #expect(allMethods.contains("session.select"))
        #expect(allMethods.contains("workflow.approvals"))
        #expect(allMethods.contains("notes.patch"))
        #expect(allMethods.contains("files.upload"))
        #expect(allMethods.contains("orbiter.run_now"))

        let minimalCaps = Set(CLIRemoteHostBridge.capabilities(for: nil))
        #expect(!minimalCaps.contains("pane.capture"))
        #expect(!minimalCaps.contains("session.select"))
        #expect(!minimalCaps.contains("host.dashboard"))
        #expect(!minimalCaps.contains("workflow.list"))
        #expect(!minimalCaps.contains("notes.list"))
        #expect(minimalCaps.contains("session.list"))

        let remoteHostID = UUID()
        let sessionUUID = UUID()
        let winUUID = UUID()
        let paneUUID = UUID()
        let identity = WorkspacePaneIdentity(serverID: "srv-r", sessionID: sessionUUID, windowID: winUUID, paneID: paneUUID)
        var paneB = PaneState(
            paneId: "%2",
            target: "work:0.0",
            sessionName: "work",
            windowIndex: 0,
            tmuxWindowId: "@1",
            isActive: true,
            windowName: "main",
            isWindowActive: true
        )
        paneB.workspaceIdentity = identity
        paneB.agentSession = AgentSession(paneId: "%2", pluginID: "codex", state: .idle, processRuntimeID: "rt-B")
        paneB.claudeSessionID = "conv-B"
        paneB.agentControlTarget = AgentSessionControlTarget(workspacePane: identity, pluginID: "codex", runtimeID: "rt-B", conversationID: "conv-B")

        let fullState = SessionStateMessage(
            pairId: "pair-R",
            paneStates: ["%2": paneB],
            homeDirectory: "/Users/remote",
            supportsSessionPinning: true,
            supportsAgentWindowLaunch: true,
            supportsTerminalPaste: true,
            supportsFileBrowsing: true,
            supportsFileDownloads: true,
            supportsFileUploads: true,
            supportsMarkdownEditing: true,
            supportsRepositoryFileLinks: true,
            supportsAgentModelControls: true,
            agentControlProtocolVersion: 2,
            supportsDashboard: true,
            agentWorkflowVersion: AgentWorkflowWire.version,
            orbieChatVersion: OrbieChatWire.version,
            workspaceIdentity: .init(hostID: remoteHostID, serverID: "srv-r"),
            hasAuthoritativePaneSnapshot: true,
            supportsResourceAuthorization: true,
            roomNotesRevision: UUID(),
            supportsRemotePaneCapture: true,
            supportsRemoteSessionSelect: true,
            supportsSessionCreateIfMissing: true,
            supportsExtendedRemoteLaunch: true,
            supportsRepositoryFileQuery: true,
            supportsFileTabInitialDirectory: true
        )
        let fullCaps = Set(CLIRemoteHostBridge.capabilities(for: fullState))
        #expect(fullCaps.contains("pane.capture"))
        #expect(fullCaps.contains("session.select"))
        #expect(fullCaps.contains("host.dashboard"))
        #expect(fullCaps.contains("workflow.start"))
        #expect(fullCaps.contains("orbiter.run_now"))
        #expect(fullCaps.contains("agent.model.set"))
        #expect(fullCaps.contains("notes.patch"))
        #expect(fullCaps.contains("files.upload"))

        var sentCommands: [(CommandType, String)] = []
        let remoteWindows = TmuxWindow.groupPanes([paneB])
        let remoteRoom = try #require(RemoteRoom.groupWindows(remoteWindows).first)
        let transport = CLIRemoteHostBridge.Transport(
            pairID: "pair-R",
            hostName: "Remote Mac",
            state: fullState,
            hasReceivedState: { true },
            rooms: { [remoteRoom] },
            roomNamed: { $0 == "work" ? remoteRoom : nil },
            windows: { remoteRoom.windows },
            panes: { [paneB] },
            paneState: { $0 == "%2" ? paneB : nil },
            projects: { [] },
            sendCommand: { cmd, paneID, _ in
                sentCommands.append((cmd, paneID))
                switch cmd {
                case .setWindowName:
                    return CommandResponseMessage(
                        commandId: UUID(),
                        success: true,
                        agentSessionRenameFeedback: .init(outcome: .notSent, message: "Session changed", canRetry: false)
                    )
                case .syncAgentSessionTitle:
                    return CommandResponseMessage(
                        commandId: UUID(),
                        success: true,
                        agentSessionRenameFeedback: .init(outcome: .applied, message: nil, canRetry: false)
                    )
                case let .createTmuxSession(spec):
                    if spec.ifMissing == true && spec.sessionName == "work" {
                        return CommandResponseMessage(commandId: UUID(), success: true, paneId: "%2", sessionName: "work", sessionCreated: false)
                    }
                    return CommandResponseMessage(commandId: UUID(), success: true, paneId: "%9", sessionName: "\(spec.sessionName)-2", sessionCreated: true)
                case .createTmuxWindow:
                    return CommandResponseMessage(commandId: UUID(), success: true, paneId: "%12", sessionName: "work", windowId: "work:3", tmuxWindowId: "@9", windowName: "build", windowIndex: 3)
                case .captureTmuxPane:
                    return CommandResponseMessage(commandId: UUID(), success: true, paneId: "%2", capturedText: "hello remote\n", capturedTruncated: false)
                case .agentModelControls:
                    return CommandResponseMessage(
                        commandId: UUID(),
                        success: true,
                        agentModels: AgentModelSnapshot(
                            runtimeID: "rt-B",
                            models: [.init(id: "gpt-5.4", name: "GPT-5.4", efforts: ["low", "high"], defaultEffort: "high")],
                            selection: .init(model: "gpt-5.4", effort: "high"),
                            unavailableReason: nil,
                            conversationID: "conv-B",
                            controlTransport: .nativeControl,
                            allowsSwitchWhileWorking: true
                        )
                    )
                case .manageAgentWorkflows:
                    return CommandResponseMessage(commandId: UUID(), success: true, agentWorkflow: AgentWorkflowResponse(hostID: remoteHostID))
                case .checkRunningProcesses:
                    return CommandResponseMessage(commandId: UUID(), success: true, runningProcesses: [])
                default:
                    return CommandResponseMessage(commandId: UUID(), success: true)
                }
            },
            submitAgentResponse: { _, _, _, _ in true }
        )

        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 940, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        // R08: session.create --if-missing delegates atomically to Host when supported and uses returned sessionName for metadata
        let existingResp = await CLIRemoteHostBridge.handle(
            .init(id: "r8-1", method: "session.create", params: ["name": .string("work"), "if_missing": .bool(true), "title": .string("Should Not Overwrite")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(existingResp.ok && existingResp.result?["created"]?.boolValue == false)
        #expect(sentCommands.count == 1) // single atomic CreateTmuxSession(ifMissing: true), no metadata overwrite
        sentCommands.removeAll()

        // R08: session.create uses Host's returned suffixed sessionName (`fresh-2`) for title/color/emoji/pinned
        let newRoomResp = await CLIRemoteHostBridge.handle(
            .init(id: "r8-2", method: "session.create", params: [
                "name": .string("fresh"),
                "title": .string("Fresh Work"),
                "color": .string("blue"),
                "emoji": .string("🔥"),
                "pinned": .bool(true),
                "plugin_id": .string("codex"),
            ]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(newRoomResp.ok && newRoomResp.result?["created"]?.boolValue == true)
        #expect(newRoomResp.result?["name"]?.stringValue == "fresh-2")
        #expect(sentCommands.count == 5) // create + description + color + emoji + pinned
        if case let .createTmuxSession(spec)? = sentCommands.first?.0 {
            #expect(spec.requireAgentLaunch == true) // R41: explicit plugin requires agent launch
        }
        if case let .setSessionDescription(desc)? = sentCommands.dropFirst().first?.0 {
            #expect(desc.sessionName == "fresh-2")
        } else {
            Issue.record("Expected SetSessionDescription targeting Host's actual sessionName fresh-2")
        }
        sentCommands.removeAll()

        // R04: remote agent.model.set passes explicit stale runtime verbatim & rejects omitted runtime when session switched to B
        let modelWithStaleRuntime = await CLIRemoteHostBridge.handle(
            .init(id: "r4-1", method: "agent.model.set", params: [
                "pane_id": .string("%2"),
                "model": .string("gpt-5.4"),
                "expected_conversation_id": .string("conv-B"),
                "expected_runtime_id": .string("rt-OLD"),
            ]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(modelWithStaleRuntime.ok)
        if case let .agentModelControls(spec)? = sentCommands.first?.0 {
            #expect(spec.runtimeID == "rt-OLD")
            #expect(spec.expectedConversationID == "conv-B")
        } else {
            Issue.record("Expected AgentModelControls command")
        }
        sentCommands.removeAll()

        let modelWrongConv = await CLIRemoteHostBridge.handle(
            .init(id: "r4-2", method: "agent.model.set", params: [
                "pane_id": .string("%2"),
                "model": .string("gpt-5.4"),
                "expected_conversation_id": .string("conv-A"),
            ]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!modelWrongConv.ok && sentCommands.isEmpty)

        // R05: remote window.set_name preserves caller's expected conversation A even when cache moved to B
        let renameResp = await CLIRemoteHostBridge.handle(
            .init(id: "r5-1", method: "window.set_name", params: [
                "window_id": .string("@1"),
                "name": .string("New Title"),
                "sync_agent": .bool(true),
                "expected_conversation_id": .string("conv-A"),
                "expected_runtime_id": .string("rt-A"),
            ]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(renameResp.ok)
        if case let .setWindowName(spec)? = sentCommands.first?.0 {
            #expect(spec.expectedAgentTarget?.conversationID == "conv-A")
            #expect(spec.expectedAgentTarget?.runtimeID == "rt-A")
        } else {
            Issue.record("Expected SetWindowName command")
        }
        sentCommands.removeAll()

        // R05: remote agent.title.sync works by window_id WITHOUT requiring pane_id
        let syncResp = await CLIRemoteHostBridge.handle(
            .init(id: "r5-2", method: "agent.title.sync", params: [
                "window_id": .string("@1"),
                "title": .string("Title A"),
                "conversation_id": .string("conv-A"),
                "runtime_id": .string("rt-A"),
            ]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(syncResp.ok && syncResp.result?["outcome"]?.stringValue == "applied")
        if case let .syncAgentSessionTitle(spec)? = sentCommands.first?.0 {
            #expect(spec.windowId == "@1" && spec.target.conversationID == "conv-A" && spec.target.runtimeID == "rt-A")
        } else {
            Issue.record("Expected SyncAgentSessionTitle command")
        }
        sentCommands.removeAll()

        // R01 (remote): workflow.pause carries remote Host's hostID (not pairID / local UUID)
        let wfPause = await CLIRemoteHostBridge.handle(
            .init(id: "r1-rem", method: "workflow.pause", params: ["id": .string(UUID().uuidString), "revision": .int(1)]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(wfPause.ok)
        if case let .manageAgentWorkflows(cmd)? = sentCommands.first?.0 {
            #expect(cmd.expectedHostID == remoteHostID)
        } else {
            Issue.record("Expected ManageAgentWorkflows command with remote hostID")
        }
        sentCommands.removeAll()

        // R20 (remote): pane.processes honors window_id directly
        let procResp = await CLIRemoteHostBridge.handle(
            .init(id: "r20-rem", method: "pane.processes", params: ["window_id": .string("@9")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(procResp.ok && procResp.result?["window_id"]?.stringValue == "@9")
        sentCommands.removeAll()

        // R03: remote pane.capture & session.select succeed when advertised
        let capResp = await CLIRemoteHostBridge.handle(
            .init(id: "r3-cap", method: "pane.capture", params: ["pane_id": .string("%2"), "scrollback": .bool(true)]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(capResp.ok && capResp.result?["content"]?.stringValue == "hello remote\n")
        let selResp = await CLIRemoteHostBridge.handle(
            .init(id: "r3-sel", method: "session.select", params: ["session_id": .string("work")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(selResp.ok)
        sentCommands.removeAll()

        // R36 (remote): session.set_title resolves explicit pane_id -> room, rejects unknown pane with 0 commands
        let titleByPane = await CLIRemoteHostBridge.handle(
            .init(id: "r36-1", method: "session.set_title", params: ["pane_id": .string("%2"), "title": .string("Remote Pane Room")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(titleByPane.ok)
        if case let .setSessionDescription(spec)? = sentCommands.first?.0 {
            #expect(spec.sessionName == "work")
        } else {
            Issue.record("Expected SetSessionDescription for resolved remote room 'work'")
        }
        sentCommands.removeAll()
        let titleUnknownPane = await CLIRemoteHostBridge.handle(
            .init(id: "r36-2", method: "session.set_title", params: ["pane_id": .string("%999"), "title": .string("Nope")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!titleUnknownPane.ok && sentCommands.isEmpty)

        // R37: remote input.drop_files quotes remote Host paths into PasteTerminalText without reading local disk
        let dropResp = await CLIRemoteHostBridge.handle(
            .init(id: "r37-1", method: "input.drop_files", params: ["pane_id": .string("%2"), "paths": .array([.string("/remote/only/file name.txt")])]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(dropResp.ok)
        if case let .pasteTerminalText(spec)? = sentCommands.first?.0 {
            #expect(spec.text == "'/remote/only/file name.txt'")
        } else {
            Issue.record("Expected PasteTerminalText for remote drop-files")
        }
        sentCommands.removeAll()

        // R18: remote files.list with unknown room UUID fails closed with 0 commands (never lists Home)
        let missingRoomList = await CLIRemoteHostBridge.handle(
            .init(id: "r18-1", method: "files.list", params: ["room": .string(UUID().uuidString)]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!missingRoomList.ok && sentCommands.isEmpty)

        // R19: remote files.repo_info without pane uses .repositoryFile(path:projectDirectory:) and rejects missing project_directory
        let repoMissingDir = await CLIRemoteHostBridge.handle(
            .init(id: "r19-1", method: "files.repo_info", params: ["path": .string("README.md")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!repoMissingDir.ok && sentCommands.isEmpty)
        let repoWithDir = await CLIRemoteHostBridge.handle(
            .init(id: "r19-2", method: "files.repo_info", params: ["path": .string("README.md"), "project_directory": .string("/remote/repo")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(repoWithDir.ok)
        if case let .browseFiles(bf)? = sentCommands.first?.0, case let .repositoryFile(p, d) = bf.operation {
            #expect(p == "README.md" && d == "/remote/repo")
        } else {
            Issue.record("Expected BrowseFiles(.repositoryFile)")
        }
        sentCommands.removeAll()

        // R38 + R50: remote start-project & new-window forward worktree/name/args and return window id
        let winCreateResp = await CLIRemoteHostBridge.handle(
            .init(id: "r50-1", method: "window.create", params: ["session_id": .string("work"), "name": .string("build"), "provider_id": .string("anthropic")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(winCreateResp.ok)
        #expect(winCreateResp.result?["id"]?.stringValue == "work:3")
        #expect(winCreateResp.result?["name"]?.stringValue == "build")
        if case let .createTmuxWindow(spec)? = sentCommands.first?.0 {
            #expect(spec.windowName == "build" && spec.providerID == "anthropic")
        } else {
            Issue.record("Expected CreateTmuxWindow with windowName and providerID")
        }
        sentCommands.removeAll()

        let projRoomResp = await CLIRemoteHostBridge.handle(
            .init(id: "r38-1", method: "project.start", params: [
                "path": .string("/remote/repo"),
                "room": .string("work"),
                "name": .string("worktab"),
                "worktree": .object(["name": .string("topic"), "expected_head": .string("abc123")]),
                "args": .array([.string("--fast")]),
            ]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(projRoomResp.ok && projRoomResp.result?["window_id"]?.stringValue == "work:3")
        if case let .createTmuxWindow(spec)? = sentCommands.first?.0 {
            #expect(spec.windowName == "worktab" && spec.worktree?.name == "topic" && spec.extraArgs == ["--fast"])
        } else {
            Issue.record("Expected CreateTmuxWindow forwarding worktree, name, and args")
        }
        sentCommands.removeAll()

        // R42: remote agent.mark_handled supports --room scoped to target Host
        let markRoomResp = await CLIRemoteHostBridge.handle(
            .init(id: "r42-1", method: "agent.mark_handled", params: ["room": .string("work")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(markRoomResp.ok)
        #expect(markRoomResp.result?["handled_panes"]?.arrayValue?.compactMap { $0.stringValue } == ["%2"])
        let markMissingRoom = await CLIRemoteHostBridge.handle(
            .init(id: "r42-2", method: "agent.mark_handled", params: ["room": .string("no-such-room")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!markMissingRoom.ok)
        sentCommands.removeAll()

        // R45: remote agent.model.list returns snake_case fields matching local AgentControlCLIService
        let modelListResp = await CLIRemoteHostBridge.handle(
            .init(id: "r45-1", method: "agent.model.list", params: ["pane_id": .string("%2")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(modelListResp.ok)
        #expect(modelListResp.result?["runtime_id"]?.stringValue == "rt-B")
        #expect(modelListResp.result?["conversation_id"]?.stringValue == "conv-B")
        #expect(modelListResp.result?["control_transport"]?.stringValue == "nativeControl")
        #expect(modelListResp.result?["allows_switch_while_working"]?.boolValue == true)
    }

    // MARK: - R10 & R11: Real RoomNotesCLIService Patch & Thumbnail

    @Test
    @MainActor
    func roomNotesCLIServiceAppliesPatchPreservingImageOrderAndGeneratesRealThumbnails() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1Data = try makeSolidPNG(width: 900, height: 600, r: 220, g: 40, b: 40)
        let img2Data = try makeSolidPNG(width: 800, height: 800, r: 40, g: 40, b: 220)
        let img1URL = dir.appendingPathComponent("one.png")
        let img2URL = dir.appendingPathComponent("two.png")
        try img1Data.write(to: img1URL)
        try img2Data.write(to: img2URL)

        let room = ResourceRoom(id: UUID(), name: "design", directory: dir.path)
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[CLIFileReader.self] = .liveValue
            $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
        } operation: {
            let store = AgentNotesStore()
            let api = RoomNotesCLIService(store: store, rooms: { [room] }, roomForPane: { _ in room.id })
            let noteID = UUID()

            let created = await api.handle(.init(id: "c1", method: "notes.create", params: [
                "room": .string("design"),
                "id": .string(noteID.uuidString),
                "text": .string("Initial body"),
                "images": .array([.string(img1URL.path), .string(img2URL.path)]),
            ]))
            #expect(created.ok)
            let rev1 = try #require(created.result?["revision"]?.stringValue)

            // R11: thumbnail by index 0, index 1, and 64-hex contentID produces real downscaled JPEG <= 400px
            let img1ID = RoomNoteImage(data: img1Data, format: .png).contentID
            let img2ID = RoomNoteImage(data: img2Data, format: .png).contentID

            let thumb0 = await api.handle(.init(id: "t0", method: "notes.thumbnail", params: [
                "room": .string("design"), "id": .string(noteID.uuidString), "index": .int(0),
            ]))
            #expect(thumb0.ok)
            #expect(thumb0.result?["image_id"]?.stringValue == img1ID)
            let thumbBytes = try #require(thumb0.result?["data_base64"]?.stringValue.flatMap { Data(base64Encoded: $0) })
            #expect(thumb0.result?["format"]?.stringValue == "jpeg")
            let src = try #require(CGImageSourceCreateWithData(thumbBytes as CFData, nil))
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
            let w = try #require(props[kCGImagePropertyPixelWidth] as? Int)
            let h = try #require(props[kCGImagePropertyPixelHeight] as? Int)
            #expect(max(w, h) <= 400)

            let thumb1 = await api.handle(.init(id: "t1", method: "notes.thumbnail", params: [
                "room": .string("design"), "id": .string(noteID.uuidString), "image_id": .string(img2ID),
            ]))
            #expect(thumb1.ok)
            #expect(thumb1.result?["image_id"]?.stringValue == img2ID)

            // Out-of-bounds index & mutually exclusive params rejected
            let oob = await api.handle(.init(id: "t2", method: "notes.thumbnail", params: [
                "room": .string("design"), "id": .string(noteID.uuidString), "index": .int(5),
            ]))
            #expect(!oob.ok)

            // R10: notes.patch updates text while preserving exact image order via storedImage
            let patch = RoomNoteContentPatch(
                content: RoomNoteContent(blocks: [
                    .text("Patched body"),
                    .image(RoomNoteImage(data: img1Data, format: .png)),
                    .image(RoomNoteImage(data: img2Data, format: .png)),
                ]),
                original: RoomNoteContent(blocks: [
                    .text("Initial body"),
                    .image(RoomNoteImage(data: img1Data, format: .png)),
                    .image(RoomNoteImage(data: img2Data, format: .png)),
                ])
            )
            let patchURL = dir.appendingPathComponent("patch.json")
            try JSONEncoder().encode(patch).write(to: patchURL)

            let patched = await api.handle(.init(id: "p1", method: "notes.patch", params: [
                "room": .string("design"),
                "id": .string(noteID.uuidString),
                "revision": .string(rev1),
                "patch_file": .string(patchURL.path),
            ]))
            #expect(patched.ok)

            let fetched = await api.handle(.init(id: "g1", method: "notes.get", params: [
                "room": .string("design"), "id": .string(noteID.uuidString),
            ]))
            #expect(fetched.ok)
            #expect(fetched.result?["note"]?.objectValue?["text"]?.stringValue == "Patched body[Image][Image]")
            #expect(fetched.result?["note"]?.objectValue?["image_count"]?.intValue == 2)

            // Stale revision rejected
            let stalePatch = await api.handle(.init(id: "p2", method: "notes.patch", params: [
                "room": .string("design"),
                "id": .string(noteID.uuidString),
                "revision": .string(rev1),
                "patch_file": .string(patchURL.path),
            ]))
            #expect(!stalePatch.ok)
        }
    }

    // MARK: - R12, R31: TerminalStreamBuffer Overflow & Fast Event Detection

    @Test
    func terminalStreamBufferSignalsLaggedWithoutSilentDrops() async {
        // Non-overflow burst delivers 100% exact FIFO bytes
        let okBuf = TerminalStreamBuffer(maxFrames: 4, maxBytes: 1_024)
        for i in 0..<4 {
            #expect(okBuf.push(Data("chunk-\(i)".utf8)))
        }
        okBuf.finish()
        var received: [String] = []
        while let item = await okBuf.pop() {
            if case let .data(d) = item {
                received.append(String(decoding: d, as: UTF8.self))
            } else {
                Issue.record("Unexpected lagged item")
            }
        }
        #expect(received == ["chunk-0", "chunk-1", "chunk-2", "chunk-3"])

        // Overflow by frame count immediately turns into explicit .lagged on first pop
        let lagBuf = TerminalStreamBuffer(maxFrames: 2, maxBytes: 1_024)
        #expect(lagBuf.push(Data("a".utf8)))
        #expect(lagBuf.push(Data("b".utf8)))
        #expect(!lagBuf.push(Data("c".utf8)))
        let first = await lagBuf.pop()
        #expect(first == .lagged)
        #expect(await lagBuf.pop() == nil)

        // Overflow by total byte budget also signals .lagged
        let byteLag = TerminalStreamBuffer(maxFrames: 100, maxBytes: 10)
        #expect(byteLag.push(Data(repeating: 65, count: 6)))
        #expect(!byteLag.push(Data(repeating: 66, count: 6)))
        #expect(await byteLag.pop() == .lagged)
    }

    @Test
    @MainActor
    func rapidFormOpenCloseAndEqualCountPaneSwapAlwaysEmitEvents() {
        // R31: synchronous open -> close form within same tick emits BOTH opened and closed in order
        let wm: MirrorWindowManager = withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let settings = AppSettings()
            let tmux = TmuxService()
            return MirrorWindowManager(
                settings: settings,
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
        }
        let paneInfo = PaneInfo(
            paneId: "%5", target: "work:0.0", sessionName: "work",
            windowIndex: 0, tmuxWindowId: "@1", paneIndex: 0,
            command: "codex", currentPath: "/repo",
            width: 120, height: 40, isActive: true,
            windowName: "main", isWindowActive: true
        )
        _ = wm.updatePaneStates(from: [paneInfo])

        var tracked = APISubscriptionHub.extractAgentFingerprints(from: wm.paneStates, paneFilter: nil, roomFilter: nil)
        var observedEvents: [String] = []
        let listenerID = wm.addPaneStateChangeListener { states in
            let next = APISubscriptionHub.extractAgentFingerprints(from: states, paneFilter: nil, roomFilter: nil)
            for ev in APISubscriptionHub.computeAgentDiff(previous: tracked, current: next) {
                observedEvents.append(ev.event)
            }
            tracked = next
        }
        defer { wm.removePaneStateChangeListener(listenerID) }

        let perm = PermissionRequest(title: "Run tool", description: "ls")
        wm.applyState(pluginID: "codex", sessionID: "conv-1", state: .awaitingPermission(perm, requestID: "req-fast"), tmuxPane: "%5", projectPath: "/repo")
        wm.applyState(pluginID: "codex", sessionID: "conv-1", state: .working, tmuxPane: "%5", projectPath: "/repo")

        #expect(observedEvents == ["agent.form.opened", "agent.state", "agent.form.closed"])

        // R31: equal-count pane swap in same-named window changes RoomFingerprint
        let beforePanes = [
            PaneInfo(paneId: "%1", target: "work:0.0", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", paneIndex: 0, command: "zsh", currentPath: "/repo", width: 120, height: 40, isActive: true, windowName: "main", isWindowActive: true),
        ]
        let afterPanes = [
            PaneInfo(paneId: "%2", target: "work:0.0", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", paneIndex: 0, command: "zsh", currentPath: "/repo", width: 120, height: 40, isActive: true, windowName: "main", isWindowActive: true),
        ]
        let fpBefore = APISubscriptionHub.captureRoomFingerprints(from: beforePanes, roomFilter: nil)
        let fpAfter = APISubscriptionHub.captureRoomFingerprints(from: afterPanes, roomFilter: nil)
        #expect(fpBefore["work"] != fpAfter["work"])
    }

    // MARK: - R26: AgentSimulatorService Dynamic Manifest Process Names

    @Test
    @MainActor
    func simulatorServiceHonorsDynamicAllowedAgentProcessNames() throws {
        let uid = getuid()
        let customProc = SimulatorProcess(owner: .init(pid: 50, uid: uid, startSeconds: 10, startMicros: 0), parentPID: 1, executable: "/usr/local/bin/my-sidecar")
        let customChild = SimulatorProcess(owner: .init(pid: 51, uid: uid, startSeconds: 11, startMicros: 0), parentPID: 50, executable: "/bin/sh")
        let disabledPi = SimulatorProcess(owner: .init(pid: 60, uid: uid, startSeconds: 10, startMicros: 0), parentPID: 1, executable: "/usr/local/bin/pi")
        let piChild = SimulatorProcess(owner: .init(pid: 61, uid: uid, startSeconds: 11, startMicros: 0), parentPID: 60, executable: "/bin/sh")
        let byPID: [Int32: SimulatorProcess] = [50: customProc, 51: customChild, 60: disabledPi, 61: piChild]

        var system = SimulatorSystemClient()
        system.inspect = { pid in
            guard let p = byPID[pid] else { throw SimulatorFailure("missing") }
            return p
        }
        system.nativeTUIParent = { _ in nil }

        let service = withDependencies {
            $0[SimulatorSystemClient.self] = system
        } operation: {
            AgentSimulatorService()
        }
        service.allowedAgentProcessNames = { ["codex", "my-sidecar"] }

        #expect(try service.callingAgent(peer: 51) == customProc.owner)
        #expect(throws: SimulatorFailure.self) {
            _ = try service.callingAgent(peer: 61)
        }
    }

    // MARK: - Live Socket Server, Capabilities & RoomStore

    @Test
    func capabilitiesAdvertiseAllPhase012Methods() async {
        let router = LiveAPIRequestRouter()
        let response = await router.handleRequest(.init(id: "cap-1", method: "system.capabilities", params: [:]))
        #expect(response.ok)
        let methods = Set((response.result?["methods"]?.arrayValue ?? []).compactMap(\.stringValue))
        for method in [
            "agent.inspect", "agent.title.sync", "agent.model.list", "agent.model.set",
            "agent.yolo.set", "agent.hooks.trust", "agent.form.list", "agent.form.respond",
            "workflow.list", "workflow.start", "workflow.decide_approval", "workflow.approvals",
            "orbiter.list", "orbiter.save", "orbiter.main.status",
            "files.tabs", "files.list", "files.read", "files.save_markdown", "files.upload",
            "resources.list", "resources.authorize",
            "host.dashboard", "host.reconnect", "app.update.check", "pairing.status",
            "license.status", "feishu.status",
            "notes.patch", "notes.thumbnail",
            "orbie.workflows.invocations", "orbie.workflows.text", "orbie.workflows.backgroundResult",
            "events.subscribe", "terminal.stream", "plugin.logs.stream",
            "build.acquire", "build.release", "build.status", "build.list",
            "build.cancel", "build.config.get", "build.config.set", "build.clear_completed",
        ] {
            #expect(methods.contains(method), "Missing capability: \(method)")
        }
        for removed in ["build.submit", "build.wait", "build.logs", "build.logs.stream", "build.run.stdio"] {
            #expect(!methods.contains(removed), "Legacy build method should be removed: \(removed)")
        }
    }

    @Test
    func streamWriterEmitsStreamLaggedOnBufferOverflowWithoutBlocking() async {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        var tinyBuf: Int32 = 1_024
        _ = setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &tinyBuf, socklen_t(MemoryLayout<Int32>.size))

        let writer = APISocketStreamWriter(fd: fds[0])
        #expect(await writer.sendHandshake(.init(id: "s1", result: ["subscription_id": .string("sub-1"), "subscribed": .bool(true)], stream: true)))

        let bigPayload = String(repeating: "x", count: 32_768)
        var dropped = false
        for i in 1...300 {
            let ok = await writer.sendEvent(.init(id: "s1", event: "terminal.data", seq: UInt64(i), data: ["chunk": .string(bigPayload)]))
            if !ok {
                dropped = true
                break
            }
        }
        #expect(dropped)
        #expect(await writer.isOpen == false)
    }

    @Test
    func liveSocketServerRoutesStreamingRequestsWithSubscriptionID() async throws {
        let sockPath = "/tmp/cx-s-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }

        let server = LiveAPISocketServer()
        await server.setRequestHandler { request, _ in
            .init(id: request.id, result: ["pong": .bool(true)])
        }
        await server.setStreamRequestHandler { request, _, writer in
            _ = await writer.sendHandshake(.init(
                id: request.id,
                result: ["subscription_id": .string("sub-123"), "subscribed": .bool(true)],
                stream: true
            ))
            _ = await writer.sendEvent(.init(id: request.id, event: "agent.state", seq: 1, data: ["agent_state": .string("idle")]))
            await writer.finish(id: request.id, reason: "completed")
        }
        try await server.start(socketPath: sockPath)
        defer { Task { await server.stop() } }

        let lines = try await readStreamLines(
            socketPath: sockPath,
            request: JSONRPCRequest(id: "live-1", method: "events.subscribe", params: [:])
        )
        await server.stop()
        try #require(lines.count == 3)
        let hs = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(lines[0].utf8))
        #expect(hs.ok && hs.stream == true && hs.result?["subscription_id"]?.stringValue == "sub-123")
        let ev = try JSONDecoder().decode(JSONRPCStreamEvent.self, from: Data(lines[1].utf8))
        #expect(ev.event == "agent.state" && ev.data?["agent_state"]?.stringValue == "idle")
        let end = try JSONDecoder().decode(JSONRPCStreamEvent.self, from: Data(lines[2].utf8))
        #expect(end.event == "stream.end" && end.reason == "completed")
    }

    // MARK: - Round 2 Host Regressions: R35, R39, R46, R47, R49, R41

    @Test
    func liveSocketServerCapturesPeerForRemoteHostRequestsAndSkipsForLocalNotes() async throws {
        // R35: real Unix socket captures kernel peer when params["host"] is a paired remote Host
        // (including project.start and notes.create), while keeping local notes.create peer == nil.
        let sockPath = "/tmp/cx-r35-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }

        let seenPeers = LockArray<Bool>()
        let fakePeer = try #require(makePeer(chain: [
            .init(processID: 950, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))

        try await withDependencies {
            $0[PluginIngressPeerClient.self] = .init(captureProcess: { _ in fakePeer }, capture: { _ in fakePeer })
        } operation: {
            let server = LiveAPISocketServer()
            await server.setRequestHandler { request, peer in
                seenPeers.append(peer != nil)
                return .init(id: request.id, result: ["has_peer": .bool(peer != nil), "is_remote": .bool(CLIRemoteHostBridge.remoteHostID(in: request) != nil)])
            }
            try await server.start(socketPath: sockPath)
            defer { Task { await server.stop() } }

            let remoteProj = try await readStreamLines(
                socketPath: sockPath,
                request: JSONRPCRequest(id: "p1", method: "project.start", params: ["host": .string("pair-R"), "path": .string("/repo")])
            )
            let r1 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(#require(remoteProj.first).utf8))
            #expect(r1.ok && r1.result?["has_peer"]?.boolValue == true && r1.result?["is_remote"]?.boolValue == true)

            let remoteNote = try await readStreamLines(
                socketPath: sockPath,
                request: JSONRPCRequest(id: "n1", method: "notes.create", params: ["host": .string("pair-R"), "room": .string("work"), "text": .string("hi")])
            )
            let r2 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(#require(remoteNote.first).utf8))
            #expect(r2.ok && r2.result?["has_peer"]?.boolValue == true && r2.result?["is_remote"]?.boolValue == true)

            let localNote = try await readStreamLines(
                socketPath: sockPath,
                request: JSONRPCRequest(id: "n2", method: "notes.create", params: ["room": .string("work"), "text": .string("local")])
            )
            let r3 = try JSONDecoder().decode(JSONRPCResponse.self, from: Data(#require(localNote.first).utf8))
            #expect(r3.ok && r3.result?["has_peer"]?.boolValue == false && r3.result?["is_remote"]?.boolValue == false)
            await server.stop()
        }
        #expect(seenPeers.snapshot == [true, true, false])
    }

    @Test
    @MainActor
    func filesStreamUploadResolvesDirectoryAndFilePathStreamsOver64MiBAndCancelsOnError() async throws {
        // R46 & R47: directory target, new file target, overwrite refusal, >64 MiB streaming, mid-transfer cancel
        let stubStream: (String, Int) throws -> FilesCLIService.UploadStream = { _, _ in
            let remaining = LockCounter()
            let total = 70 * 1_024 * 1_024 // 70 MiB > old 64 MiB cap!
            return FilesCLIService.UploadStream(
                size: total,
                readChunk: { maxBytes in
                    let sent = remaining.value
                    guard sent < total else { return nil }
                    let n = min(maxBytes, total - sent)
                    remaining.add(n)
                    return Data(repeating: 0x41, count: n)
                },
                close: { }
            )
        }

        // 1. Existing directory + >64 MiB stream succeeds without buffering whole file
        var beginDir = ""
        var beginName = ""
        var beginSize = 0
        var chunkCount = 0
        let okDir = try await FilesCLIService.streamUpload(
            params: ["local_file": .string("/tmp/big.bin"), "to": .string("/dst/dir")],
            inspectDestination: { path in
                .existing(FileBrowserEntry(path: path, name: "dir", kind: .directory, size: 0, revision: "r1"))
            },
            sendUpload: { op in
                switch op {
                case let .begin(_, directory, name, size):
                    beginDir = directory
                    beginName = name
                    beginSize = size
                    return .uploaded(offset: 0, path: "")
                case let .append(_, offset, data):
                    chunkCount += 1
                    return .uploaded(offset: offset + data.count, path: "")
                case .finish:
                    return .uploaded(offset: beginSize, path: "\(beginDir)/\(beginName)")
                case .cancel:
                    return .uploaded(offset: 0, path: "")
                }
            },
            openStream: stubStream
        )
        #expect(beginDir == "/dst/dir" && beginName == "big.bin" && beginSize == 70 * 1_024 * 1_024)
        #expect(chunkCount == 560) // 70 MiB / 128 KiB
        if case let .uploaded(offset, path) = okDir {
            #expect(offset == 70 * 1_024 * 1_024 && path == "/dst/dir/big.bin")
        } else {
            Issue.record("Expected .uploaded response")
        }

        // 2. Nonexistent destination path (no trailing slash) splits into (parent, fileName)
        var splitDir = ""
        var splitName = ""
        _ = try await FilesCLIService.streamUpload(
            params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/renamed.txt")],
            inspectDestination: { _ in .notFound },
            sendUpload: { op in
                if case let .begin(_, directory, name, _) = op {
                    splitDir = directory
                    splitName = name
                }
                return .uploaded(offset: 0, path: "/dst/renamed.txt")
            },
            openStream: { _, _ in
                let sent = LockCounter()
                return .init(size: 4, readChunk: { _ in
                    if sent.value > 0 {
                        return nil
                    }
                    sent.increment()
                    return Data("test".utf8)
                }, close: { })
            }
        )
        #expect(splitDir == "/dst" && splitName == "renamed.txt")

        // 3. Existing regular file refuses overwrite with 0 upload operations
        var uploadCalls = 0
        await #expect(throws: FileBrowserError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/existing.txt")],
                inspectDestination: { path in
                    .existing(FileBrowserEntry(path: path, name: "existing.txt", kind: .text, size: 10, revision: "r1"))
                },
                sendUpload: { _ in
                    uploadCalls += 1
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        #expect(uploadCalls == 0)

        // 4. R46: Trailing-slash missing directory is NEVER converted into a file in parent dir
        await #expect(throws: FileBrowserError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/missing/")],
                inspectDestination: { _ in .notFound },
                sendUpload: { _ in
                    uploadCalls += 1
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        #expect(uploadCalls == 0)

        // 5. R46: Non-ENOENT inspect failure (e.g. permission denied) propagates with 0 upload operations
        await #expect(throws: (any Error).self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/secret")],
                inspectDestination: { _ in
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "Permission denied"])
                },
                sendUpload: { _ in
                    uploadCalls += 1
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        #expect(uploadCalls == 0)

        // 6. Mid-transfer failure AND client disconnect cancellation (R52) trigger .cancel(id:) without .finish
        var cancelledID: UUID?
        var startedID: UUID?
        var finishCalls = 0
        await #expect(throws: (any Error).self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst")],
                inspectDestination: { .existing(FileBrowserEntry(path: $0, name: "dst", kind: .directory, size: 0, revision: "r1")) },
                sendUpload: { op in
                    switch op {
                    case let .begin(id, _, _, _):
                        startedID = id
                        return .uploaded(offset: 0, path: "")
                    case .append:
                        return .uploaded(offset: 4, path: "")
                    case let .cancel(id):
                        cancelledID = id
                        return .uploaded(offset: 0, path: "")
                    case .finish:
                        finishCalls += 1
                        return .uploaded(offset: 0, path: "")
                    }
                },
                openStream: { _, _ in
                    let count = LockCounter()
                    return .init(size: 8, readChunk: { _ in
                        if count.value >= 2 {
                            return nil
                        }
                        count.increment()
                        return Data("1234".utf8)
                    }, close: { })
                },
                onProgress: { offset, _ in
                    // Simulate client socket closing right after first chunk!
                    offset == 0
                }
            )
        }
        #expect(startedID != nil && cancelledID == startedID && finishCalls == 0)
    }

    @Test
    func eventSignalQueueCoalescesRefreshSignalsAndBoundsAgentEvents() async {
        // R49: coalesced refresh signals never grow; >maxFrames agent events flip immediately to .lagged
        let q = EventSignalQueue(maxFrames: 3, maxBytes: 1_000_000)
        for _ in 0..<500 {
            q.markPeriodicTick()
            q.markWorkflowChanged()
        }
        q.finish()
        var kinds: [String] = []
        while let sig = await q.pop() {
            switch sig {
            case .workflowChanged: kinds.append("wf")
            case .periodicTick: kinds.append("tick")
            case .agent: kinds.append("agent")
            case .lagged: kinds.append("lagged")
            }
        }
        #expect(kinds == ["wf", "tick"])

        let overflow = EventSignalQueue(maxFrames: 2, maxBytes: 1_000_000)
        #expect(overflow.pushEvent(.init(event: "agent.state", data: ["pane_id": .string("%1")])))
        #expect(overflow.pushEvent(.init(event: "agent.state", data: ["pane_id": .string("%2")])))
        #expect(!overflow.pushEvent(.init(event: "agent.state", data: ["pane_id": .string("%3")])))
        if case .lagged? = await overflow.pop() {
            // Expected explicit lag termination
        } else {
            Issue.record("Expected .lagged on overflow")
        }
        #expect(await overflow.pop() == nil)
    }

    @Test
    func workflowFailureDetectionIgnoresWaitingRoundLimitAndRecoveredFailures() {
        // R39: only paused runs with an unrecovered latest invocation failure report active failure
        let hostID = UUID()
        let node = AgentWorkflowNode(name: "Step", agentInstanceID: UUID())
        let def = AgentWorkflowDefinition(name: "Flow", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)
        var run = AgentWorkflowRun(
            id: UUID(),
            definition: def,
            instances: [],
            createdAt: .now,
            authorizationExpiresAt: .now.addingTimeInterval(3_600)
        )

        // Running with Waiting for Agent issue -> NOT failed
        run.status = .running
        run.issue = "Waiting for Agent: Step"
        #expect(!APISubscriptionHub.hasActiveUnrecoveredFailure(in: run))

        // Paused on round limit with succeeded invocation -> NOT failed
        let inv1ID = UUID()
        var inv1 = AgentWorkflowInvocation(id: inv1ID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: inv1ID, toAgentID: nil, sources: [], input: .init(text: "hi")), createdAt: Date(timeIntervalSince1970: 100))
        inv1.status = .failed
        let inv2ID = UUID()
        var inv2 = AgentWorkflowInvocation(id: inv2ID, nodeID: node.id, round: 1, delivery: .init(runID: run.id, round: 1, invocationID: inv2ID, toAgentID: nil, sources: [], input: .init(text: "hi")), createdAt: Date(timeIntervalSince1970: 200))
        inv2.status = .succeeded
        run.invocations = [inv1, inv2]
        run.status = .paused
        run.issue = "Round limit reached."
        #expect(!APISubscriptionHub.hasActiveUnrecoveredFailure(in: run))

        // Paused with latest invocation failed -> active failure!
        let inv3ID = UUID()
        var inv3 = AgentWorkflowInvocation(id: inv3ID, nodeID: node.id, round: 2, delivery: .init(runID: run.id, round: 2, invocationID: inv3ID, toAgentID: nil, sources: [], input: .init(text: "hi")), createdAt: Date(timeIntervalSince1970: 300))
        inv3.status = .failed
        run.invocations.append(inv3)
        #expect(APISubscriptionHub.hasActiveUnrecoveredFailure(in: run))

        // Recovering after Host restart -> suppressed until recovery fails closed!
        run.restartRecoveryPending = true
        #expect(!APISubscriptionHub.hasActiveUnrecoveredFailure(in: run))
        run.restartRecoveryPending = nil
        #expect(APISubscriptionHub.hasActiveUnrecoveredFailure(in: run))
    }

    @Test
    @MainActor
    func tmuxWindowCreationResolvesProviderLaunchIntentAndChecksRoomBeforeWorktree() async {
        // R41: provider or worktree alone triggers default Agent plugin launch; plain window stays nil
        let plain = CreateTmuxWindow(sessionName: "work")
        #expect(TmuxWindowCreation.effectiveLaunchPluginID(for: plain) == nil)
        let providerOnly = CreateTmuxWindow(sessionName: "work", providerID: "anthropic")
        #expect(TmuxWindowCreation.effectiveLaunchPluginID(for: providerOnly) == AgentLaunchDefaults.pluginID)
        let worktreeOnly = CreateTmuxWindow(sessionName: "work", worktree: .init(name: "feat", expectedHead: "abc"))
        #expect(TmuxWindowCreation.effectiveLaunchPluginID(for: worktreeOnly) == AgentLaunchDefaults.pluginID)

        // R48: missing destination Room rejects BEFORE creating any Git worktree
        let worktreeCalls = LockCounter()
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            var runner = ProcessRunner()
            runner.run = { _, _, _, _ in ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("can't find session".utf8)) }
            $0[ProcessRunner.self] = runner
            $0[AgentForkWorktreeClient.self] = .init(
                inspect: { _ in
                    .init(repositoryRoot: "/tmp", primaryRoot: "/tmp", head: "abc123", relativeDirectory: "", hasUncommittedChanges: false)
                },
                create: { _, _ in
                    worktreeCalls.increment()
                    return "/tmp/never-created"
                }
            )
        } operation: {
            let tmux = TmuxService()
            let spec = CreateTmuxWindow(
                sessionName: "missing-room-\(UUID().uuidString)",
                workingDirectory: "/tmp",
                pluginID: "codex",
                worktree: .init(name: "topic", expectedHead: "abc123")
            )
            await #expect(throws: (any Error).self) {
                _ = try await TmuxWindowCreation.create(spec, core: nil, tmux: tmux)
            }
        }
        #expect(worktreeCalls.value == 0)
    }

    @Test
    @MainActor
    func allRegisteredPluginsDisabledReturnsEmptyProcessSetForSimulator() async throws {
        // R26: initialized PluginRegistry with all plugins disabled must NOT fall back to defaultProcessNames
        let registry = PluginRegistry()
        #expect(!registry.registeredIDs.isEmpty)
        let allowed = Set(registry.enabledProcessNamesByPlugin.values.flatMap { $0 })
        #expect(allowed.isEmpty)

        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ctrlx-r26-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dispatcher = PluginEventDispatcher()
        let sink = PluginLogSink(logFileURL: tmp.appendingPathComponent("sidecar.log"))
        let env = PluginEnv(
            pluginRoot: tmp,
            stateDir: tmp,
            appVersion: "1.0.0",
            settings: Data(),
            marketplaceSource: tmp
        )

        let uid = getuid()
        let codexProc = SimulatorProcess(owner: .init(pid: 70, uid: uid, startSeconds: 10, startMicros: 0), parentPID: 1, executable: "/usr/local/bin/codex")
        var system = SimulatorSystemClient()
        system.inspect = { _ in codexProc }
        system.nativeTUIParent = { _ in nil }
        let service = withDependencies {
            $0[SimulatorSystemClient.self] = system
        } operation: {
            AgentSimulatorService()
        }
        service.allowedAgentProcessNames = {
            guard !registry.registeredIDs.isEmpty else { return AgentSimulatorService.defaultProcessNames }
            return Set(registry.enabledProcessNamesByPlugin.values.flatMap { $0 })
        }
        #expect(throws: SimulatorFailure.self) {
            _ = try service.callingAgent(peer: 70)
        }
        let codexHost = LivePluginHost(pluginID: "codex", dispatcher: dispatcher, logSink: sink)
        await registry.enable("codex", host: codexHost, env: env)
        #expect(try service.callingAgent(peer: 70) == codexProc.owner)
        await registry.disable("codex")
        #expect(throws: SimulatorFailure.self) {
            _ = try service.callingAgent(peer: 70)
        }
    }

    @Test
    @MainActor
    func workflowOperatorServiceResolvesUniqueInvocationAndTerminalRevisionAndRejectsAmbiguity() async throws {
        // R32: unique resolution for remind / background_result / delete_run / accept_background, fail-closed on ambiguity
        let hostID = UUID()
        let runID = UUID()
        let inv1 = UUID()
        let inv2 = UUID()
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 960, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let bgCandidates = LockArray<UUID>()
        bgCandidates.append(inv1)
        let recordedOps = LockArray<String>()
        func makeHandler() -> @MainActor (ManageAgentWorkflows, String) async throws -> AgentWorkflowResponse {
            { command, _ in
                var resp = AgentWorkflowResponse(hostID: hostID)
                switch command.operation {
                case .run:
                    let def = AgentWorkflowDefinition(name: "Flow", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID())
                    var run = AgentWorkflowRun(id: runID, definition: def, instances: [], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600))
                    run.status = .ended
                    run.revision = 7
                    resp.run = AgentWorkflowRunState(run, currentInstances: [])
                    resp.backgroundResultInvocationIDs = bgCandidates.snapshot
                case .invocations:
                    let waitingInv = AgentWorkflowInvocationSummary(
                        AgentWorkflowInvocation(id: inv1, nodeID: UUID(), round: 1, delivery: .init(runID: runID, round: 1, invocationID: inv1, toAgentID: nil, sources: [], input: .init()), createdAt: .now)
                    )
                    // Encode with awaitingStepCompletion via JSON round-trip? Simpler: test background_result & delete_run & accept_background directly!
                    _ = waitingInv
                    resp.invocations = AgentWorkflowPage(items: [], nextOffset: nil)
                case let .backgroundResult(_, invocationID, _):
                    recordedOps.append("bg:\(invocationID.uuidString)")
                case let .acceptBackgroundResult(_, invocationID, rev, sha, turnID, live, later, unrequested):
                    if turnID == nil, live == nil, later == nil, unrequested == nil {
                        recordedOps.append("acc:\(invocationID.uuidString):\(rev):\(sha)")
                    } else {
                        let flags = [turnID ?? "", live.map(String.init) ?? "", later.map(String.init) ?? "", unrequested.map(String.init) ?? ""].joined(separator: ",")
                        recordedOps.append("acc:\(invocationID.uuidString):\(rev):\(sha):\(flags)")
                    }
                case let .deleteRun(_, rev):
                    recordedOps.append("del:\(rev)")
                default:
                    break
                }
                return resp
            }
        }

        // Unique background-result resolves inv1 automatically
        let bgOk = await WorkflowOperatorCLIService.handle(
            .init(id: "bg1", method: "workflow.background_result", params: ["run_id": .string(runID.uuidString)]),
            peer: operatorPeer, authorizer: authorizer, hostLabel: nil, resolveHostID: { hostID }, perform: makeHandler()
        )
        #expect(bgOk.ok)

        // Unique accept-background resolves inv1 automatically while requiring sha256
        let accOk = await WorkflowOperatorCLIService.handle(
            .init(id: "acc1", method: "workflow.accept_background", params: ["run_id": .string(runID.uuidString), "revision": .int(7), "sha256": .string("abcd")]),
            peer: operatorPeer, authorizer: authorizer, hostLabel: nil, resolveHostID: { hostID }, perform: makeHandler()
        )
        #expect(accOk.ok)

        // Terminal delete-run without --revision resolves revision 7 automatically
        let delOk = await WorkflowOperatorCLIService.handle(
            .init(id: "del1", method: "workflow.delete_run", params: ["id": .string(runID.uuidString)]),
            peer: operatorPeer, authorizer: authorizer, hostLabel: nil, resolveHostID: { hostID }, perform: makeHandler()
        )
        #expect(delOk.ok)
        #expect(recordedOps.snapshot == ["bg:\(inv1.uuidString)", "acc:\(inv1.uuidString):7:abcd", "del:7"])

        // Ambiguous background-result (2 candidates) fails closed!
        bgCandidates.append(inv2)
        let bgAmbiguous = await WorkflowOperatorCLIService.handle(
            .init(id: "bg2", method: "workflow.background_result", params: ["run_id": .string(runID.uuidString)]),
            peer: operatorPeer, authorizer: authorizer, hostLabel: nil, resolveHostID: { hostID }, perform: makeHandler()
        )
        #expect(!bgAmbiguous.ok)

        // Elevated accept-background forwards explicit turn ID and risk confirmations, and rejects invalid parameter types.
        let accElevated = await WorkflowOperatorCLIService.handle(
            .init(id: "acc2", method: "workflow.accept_background", params: [
                "run_id": .string(runID.uuidString),
                "invocation_id": .string(inv1.uuidString),
                "revision": .int(8),
                "sha256": .string("ef01"),
                "expected_turn_id": .string("turn-1"),
                "confirmed_live_process": .bool(true),
                "confirmed_later_conversation": .bool(true),
                "confirmed_unrequested_completion": .bool(true),
            ]),
            peer: operatorPeer, authorizer: authorizer, hostLabel: nil, resolveHostID: { hostID }, perform: makeHandler()
        )
        #expect(accElevated.ok)
        #expect(recordedOps.snapshot.last == "acc:\(inv1.uuidString):8:ef01:turn-1,true,true,true")
        let accBadType = await WorkflowOperatorCLIService.handle(
            .init(id: "acc3", method: "workflow.accept_background", params: [
                "run_id": .string(runID.uuidString),
                "invocation_id": .string(inv1.uuidString),
                "revision": .int(8),
                "sha256": .string("ef01"),
                "confirmed_live_process": .string("yes"),
            ]),
            peer: operatorPeer, authorizer: authorizer, hostLabel: nil, resolveHostID: { hostID }, perform: makeHandler()
        )
        #expect(!accBadType.ok)
    }

    // MARK: - Round 3 Host Regressions: R03, R08, R41, R48, R51, R53, R55, R56, R58, R59

    @Test
    @MainActor
    func remoteSelectRoomSwitchesHostAndViewerAndRejectsMismatchedIdentity() async throws {
        // R03: handleSelectSession switches from roomA to roomB and rejects stale expectedWorkspacePane
        let sessionA = UUID()
        let sessionB = UUID()
        let winB = UUID()
        let paneB = UUID()
        let serverID = "100:200"
        let captureLineB = makeTmuxPaneLine(
            paneID: "%9",
            sessionName: "roomB",
            tmuxWindowID: "@9",
            serverID: serverID,
            sessionUUID: sessionB,
            windowUUID: winB,
            paneUUID: paneB
        )

        var runner = ProcessRunner()
        runner.run = { _, args, _, _ in
            if args.contains("if-shell") {
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            if args.contains("display-message") {
                return ProcessResult(exitCode: 0, stdout: Data((captureLineB + "\n").utf8), stderr: Data())
            }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }

        var selectedRoom = "roomA"
        await withDependencies {
            $0[ProcessRunner.self] = runner
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let tmux = TmuxService()
            let winManager = MirrorWindowManager(
                settings: AppSettings(),
                tmuxService: tmux,
                paneStreamManager: PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager()),
                editorSessionManager: EditorSessionManager()
            )
            // Mismatched expectedWorkspacePane (still pointing at sessionA) must fail and stay on roomA
            let staleCmd = CommandMessage(
                paneId: "",
                command: .selectTmuxSession(.init(sessionName: "roomB")),
                expectedWorkspacePane: .init(serverID: serverID, sessionID: sessionA, windowID: winB, paneID: paneB)
            )
            let staleResp = await AppCoordinator.handleSelectSession(
                command: staleCmd,
                spec: .init(sessionName: "roomB"),
                tmuxService: tmux,
                windowManager: winManager,
                onSelected: { name, _ in selectedRoom = name }
            )
            #expect(!staleResp.success && selectedRoom == "roomA")

            // Valid roomB request switches Host selection from roomA to roomB
            let okCmd = CommandMessage(paneId: "", command: .selectTmuxSession(.init(sessionName: "roomB")))
            let okResp = await AppCoordinator.handleSelectSession(
                command: okCmd,
                spec: .init(sessionName: "roomB"),
                tmuxService: tmux,
                windowManager: winManager,
                onSelected: { name, _ in selectedRoom = name }
            )
            #expect(okResp.success && okResp.paneId == "%9" && selectedRoom == "roomB")
        }

        // Viewer bridge also reveals the selected remote pane on success
        var revealedViewerPane: String?
        let state = SessionStateMessage(pairId: "pair-R", paneStates: [:], supportsRemoteSessionSelect: true)
        let transport = CLIRemoteHostBridge.Transport(
            pairID: "pair-R",
            hostName: "Remote",
            state: state,
            hasReceivedState: { true },
            rooms: { [] },
            roomNamed: { _ in nil },
            windows: { [] },
            panes: { [] },
            paneState: { _ in nil },
            projects: { [] },
            sendCommand: { _, _, _ in
                CommandResponseMessage(commandId: UUID(), success: true, paneId: "%9", sessionName: "roomB")
            },
            submitAgentResponse: { _, _, _, _ in true },
            revealRemotePane: { revealedViewerPane = $0 }
        )
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 970, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let bridgeResp = await CLIRemoteHostBridge.handle(
            .init(id: "sel-1", method: "session.select", params: ["session_id": .string("roomB")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(bridgeResp.ok && revealedViewerPane == "%9")
    }

    @Test
    @MainActor
    func sanitizedRoomNameAndReuseIfExistsPreventDuplicatesAcrossDotsRacesAndLegacyHosts() async throws {
        // R08: `team.alpha` normalizes to `team-alpha` consistently for both lookup and creation
        #expect(TmuxService.sanitizedSessionBaseName("team.alpha") == "team-alpha")
        #expect(TmuxService.sanitizedSessionBaseName("a:b.c") == "a-b-c")

        let sessionID = UUID()
        let winID = UUID()
        let paneID = UUID()
        let existingCapture = makeTmuxPaneLine(
            paneID: "%4",
            sessionName: "team-alpha",
            tmuxWindowID: "@4",
            serverID: "srv1",
            sessionUUID: sessionID,
            windowUUID: winID,
            paneUUID: paneID
        ) + "\n"

        // 1. Existing sanitized `team-alpha` is reused (`created == false`) without invoking new-session
        let newSessionCalls = LockCounter()
        var runnerExisting = ProcessRunner()
        runnerExisting.run = { _, args, _, _ in
            if args.contains("list-sessions") {
                return ProcessResult(exitCode: 0, stdout: Data("team-alpha\n".utf8), stderr: Data())
            }
            if args.contains("display-message") {
                return ProcessResult(exitCode: 0, stdout: Data(existingCapture.utf8), stderr: Data())
            }
            if args.contains("new-session") {
                newSessionCalls.increment()
            }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        try await withDependencies {
            $0[ProcessRunner.self] = runnerExisting
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let tmux = TmuxService()
            let reused = try await tmux.createSession(baseName: "team.alpha", width: 80, height: 24, reuseIfExists: true)
            #expect(reused.sessionName == "team-alpha" && reused.paneId == "%4" && reused.created == false)
        }
        #expect(newSessionCalls.value == 0)

        // 2. Concurrent duplicate-session race with reuseIfExists == true reuses `team-alpha` (never `team-alpha-2`)
        let listCount = LockCounter()
        var runnerRace = ProcessRunner()
        runnerRace.run = { _, args, _, _ in
            if args.contains("list-sessions") {
                listCount.increment()
                // First list-sessions sees nothing (race window); second sees winner `team-alpha`
                let out = listCount.value == 1 ? "" : "team-alpha\n"
                return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            }
            if args.contains("new-session") {
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("duplicate session: team-alpha\n".utf8))
            }
            if args.contains("display-message") {
                return ProcessResult(exitCode: 0, stdout: Data(existingCapture.utf8), stderr: Data())
            }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        try await withDependencies {
            $0[ProcessRunner.self] = runnerRace
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let tmux = TmuxService()
            let raced = try await tmux.createSession(baseName: "team.alpha", width: 80, height: 24, reuseIfExists: true)
            #expect(raced.sessionName == "team-alpha" && raced.created == false)
        }

        // 3. Remote legacy Host lacking supportsSessionCreateIfMissing rejects --if-missing with 0 commands
        var sent = 0
        let legacyState = SessionStateMessage(pairId: "pair-old", paneStates: [:], hasAuthoritativePaneSnapshot: true)
        let legacyTransport = CLIRemoteHostBridge.Transport(
            pairID: "pair-old", hostName: "Old Mac", state: legacyState,
            hasReceivedState: { true }, rooms: { [] }, roomNamed: { _ in nil }, windows: { [] }, panes: { [] },
            paneState: { _ in nil }, projects: { [] },
            sendCommand: { _, _, _ in sent += 1
                return .success(for: UUID())
            },
            submitAgentResponse: { _, _, _, _ in true }
        )
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 971, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let legacyResp = await CLIRemoteHostBridge.handle(
            .init(id: "r08-old", method: "session.create", params: ["name": .string("team.alpha"), "if_missing": .bool(true)]),
            transport: legacyTransport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!legacyResp.ok && legacyResp.error?.code == "unsupported_on_remote_host" && sent == 0)
    }

    @Test
    @MainActor
    func legacyHostRejectsProviderOnlyWindowLaunchAndStaleExpectedIdentityBlocksWorktreeCreation() async throws {
        // R41: HEAD-era Host with supportsAgentWindowLaunch=true (without supportsExtendedRemoteLaunch)
        // rejects provider-only launch instead of silently opening a plain shell, while keeping plain & explicit-plugin working.
        var sentSpecs: [CreateTmuxWindow] = []
        let legacyState = SessionStateMessage(
            pairId: "pair-old", paneStates: [:], homeDirectory: "/Users/old",
            supportsAgentWindowLaunch: true
        )
        let transport = CLIRemoteHostBridge.Transport(
            pairID: "pair-old", hostName: "Old Mac", state: legacyState,
            hasReceivedState: { true }, rooms: { [] }, roomNamed: { _ in nil }, windows: { [] }, panes: { [] },
            paneState: { _ in nil }, projects: { [] },
            sendCommand: { cmd, _, _ in
                if case let .createTmuxWindow(spec) = cmd {
                    sentSpecs.append(spec)
                }
                return CommandResponseMessage(commandId: UUID(), success: true, paneId: "%5")
            },
            submitAgentResponse: { _, _, _, _ in true }
        )
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 972, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let providerOnly = await CLIRemoteHostBridge.handle(
            .init(id: "r41-1", method: "window.create", params: ["session_id": .string("work"), "provider_id": .string("acme")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!providerOnly.ok && providerOnly.error?.code == "unsupported_on_remote_host" && sentSpecs.isEmpty)

        let plainShell = await CLIRemoteHostBridge.handle(
            .init(id: "r41-2", method: "window.create", params: ["session_id": .string("work")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(plainShell.ok && sentSpecs.count == 1 && sentSpecs[0].pluginID == nil)

        let explicitPlugin = await CLIRemoteHostBridge.handle(
            .init(id: "r41-3", method: "window.create", params: ["session_id": .string("work"), "plugin_id": .string("codex"), "path": .string("/repo")]),
            transport: transport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(explicitPlugin.ok && sentSpecs.count == 2 && sentSpecs[1].pluginID == "codex" && sentSpecs[1].workingDirectory == "/repo")

        // R48: non-nil stale expectedWorkspacePane with a real launchable plugin MUST fail
        // at live tmux guard BEFORE prepare() / worktree creation is ever called.
        let worktreeCalls = LockCounter()
        var runnerStale = ProcessRunner()
        runnerStale.run = { _, _, _, _ in
            // Live tmux WorkspaceTerminalInputGuard rejects the replaced/closed session identity
            ProcessResult(exitCode: 0, stdout: Data((WorkspaceTerminalInputGuard.rejection + "\n").utf8), stderr: Data())
        }
        let staleExpected = WorkspacePaneIdentity(serverID: "100:200", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let tmpCoreDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r48-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpCoreDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpCoreDir) }
        var codexSettings = CodexSettings()
        codexSettings.autoRun = true
        codexSettings.exportTelemetry = false
        let launchCore = CodexPluginCore()
        let coreEnv = try PluginEnv(
            pluginRoot: tmpCoreDir,
            stateDir: tmpCoreDir,
            appVersion: "1.0.0",
            settings: JSONEncoder().encode(codexSettings),
            marketplaceSource: tmpCoreDir
        )
        let coreHost = LivePluginHost(pluginID: "codex", dispatcher: PluginEventDispatcher(), logSink: PluginLogSink(logFileURL: tmpCoreDir.appendingPathComponent("log.txt")))
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[ProcessRunner.self] = runnerStale
            $0[AgentForkWorktreeClient.self] = .init(
                inspect: { _ in .init(repositoryRoot: tmpCoreDir.path, primaryRoot: tmpCoreDir.path, head: "abc", relativeDirectory: "", hasUncommittedChanges: false) },
                create: { _, _ in
                    worktreeCalls.increment()
                    return "/tmp/should-not-exist"
                }
            )
        } operation: {
            try await launchCore.initialize(coreEnv, host: coreHost)
            let tmux = TmuxService()
            let spec = CreateTmuxWindow(
                sessionName: "work",
                workingDirectory: tmpCoreDir.path,
                pluginID: "codex",
                worktree: .init(name: "topic", expectedHead: "abc")
            )
            do {
                _ = try await TmuxWindowCreation.create(spec, core: launchCore, tmux: tmux, expectedWorkspacePane: staleExpected)
                Issue.record("Expected stale workspace identity to fail before creating worktree")
            } catch {
                #expect(error.localizedDescription.contains("terminal changed"))
            }
            await launchCore.shutdown()
        }
        #expect(worktreeCalls.value == 0)
    }

    @Test
    @MainActor
    func codexLaunchOverridesReplaceDefaultModelWhilePreservingProviderConfig() async throws {
        // R51: explicit overridingArguments replace default model/args without duplicating `--model`
        // while keeping required provider routing flags; omitting overridingArguments keeps defaults.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r51-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let profile = CodexProviderProfile(
            id: "acme",
            name: "Acme",
            baseURL: "https://api.acme.example/v1",
            model: "default-model",
            models: ["default-model", "M"],
            environmentKey: "ACME_API_KEY",
            reasoningEffort: .high
        )
        var settings = CodexSettings()
        settings.autoRun = true
        settings.exportTelemetry = false
        settings.providers = [profile]
        settings.defaultProviderID = "acme"

        let secrets = SecretsService.inMemory()
        try await secrets.storeSecret("sk-test-123", AgentProviderKeychainAccount.account(pluginID: "codex", providerID: "acme"))

        let core = CodexPluginCore()
        let env = try PluginEnv(
            pluginRoot: tmp,
            stateDir: tmp,
            appVersion: "1.0.0",
            settings: JSONEncoder().encode(settings),
            marketplaceSource: tmp
        )
        let host = LivePluginHost(pluginID: "codex", dispatcher: PluginEventDispatcher(), logSink: PluginLogSink(logFileURL: tmp.appendingPathComponent("log.txt")))

        var catalogRunner = ProcessRunner()
        catalogRunner.runBounded = { _, _, _, _, _ in
            let catalog = #"{"models":[{"slug":"template-model","display_name":"Template","description":"Template model","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low","description":"Low"},{"effort":"high","description":"High"}],"shell_type":"freeform","visibility":"hide","supported_in_api":false,"priority":99,"model_messages":{"instructions_template":"fixture instructions","approvals":"fixture approvals"},"base_instructions":"legacy fixture instructions","include_skills_usage_instructions":true,"include_plugin_usage_instructions":true,"include_apps_usage_instructions":true,"support_verbosity":true,"default_verbosity":"high","apply_patch_tool_type":"freeform","web_search_tool_type":"text_and_image","truncation_policy":{"mode":"tokens","limit":10000},"supports_image_detail_original":true,"context_window":1000,"max_context_window":2000,"effective_context_window_percent":80,"input_modalities":["text"],"supports_search_tool":true,"supports_experimental_context":true,"supports_reasoning_effort_updates":true}]}"#
            return ProcessResult(exitCode: 0, stdout: Data(catalog.utf8), stderr: Data())
        }

        try await withDependencies {
            $0[SecretsService.self] = secrets
            $0[PreferencesService.self] = .inMemory()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[ProcessRunner.self] = catalogRunner
        } operation: {
            try await core.initialize(env, host: host)

            let defaultPrep = try await RoomLaunchPreparation.prepare(
                path: tmp.path,
                pluginID: "codex",
                requireAgentLaunch: true,
                core: core,
                providerID: "acme",
                overridingArguments: nil
            )
            let defaultArgs = try #require(defaultPrep.launch?.args)
            #expect(defaultArgs.contains("model_provider=\"acme\""))
            #expect(defaultArgs.contains("--model") && defaultArgs.contains("default-model"))

            let overridePrep = try await RoomLaunchPreparation.prepare(
                path: tmp.path,
                pluginID: "codex",
                requireAgentLaunch: true,
                core: core,
                providerID: "acme",
                overridingArguments: ["--model", "M"]
            )
            let overrideArgs = try #require(overridePrep.launch?.args)
            #expect(overrideArgs.contains("model_provider=\"acme\""))
            #expect(overrideArgs.filter { $0 == "--model" }.count == 1)
            #expect(overrideArgs.contains("M") && !overrideArgs.contains("default-model"))
            await core.shutdown()
        }
    }

    @Test
    @MainActor
    func hostFileTabsAndRealRepoInfoHonorExplicitDirectoriesAndRelativePaths() async throws {
        // R53: HostFileTabService honors explicit initialDirectory and rejects missing dir; remote gates on capability
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r53-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let resolvedTmp = tmpDir.standardizedFileURL.path

        let paneIdentity = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneState = PaneState(paneId: "%3", target: "work:0.0", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", currentPath: "/tmp", isActive: true, windowName: "main", isWindowActive: true)
        var paneWithID = paneState
        paneWithID.workspaceIdentity = paneIdentity

        let paneInfo = PaneInfo(
            paneId: "%3",
            target: "work:0.0",
            sessionName: "work",
            windowIndex: 0,
            tmuxWindowId: "@1",
            paneIndex: 0,
            command: "zsh",
            currentPath: "/tmp",
            width: 80,
            height: 24,
            isActive: true,
            windowName: "main",
            isWindowActive: true,
            workspaceIdentity: paneIdentity
        )
        let tabService = HostFileTabService()
        tabService.resolvePane = { _, _ in paneInfo }
        tabService.projectDirectory = { _ in "/tmp" }

        let customTab = try await tabService.open(sessionName: "work", paneID: "%3", new: true, initialDirectory: resolvedTmp)
        #expect(customTab.initialDirectory == resolvedTmp)
        let defaultTab = try await tabService.open(sessionName: "work", paneID: "%3", new: false)
        #expect(defaultTab.initialDirectory == "/tmp")
        await #expect(throws: FileBrowserError.self) {
            _ = try await tabService.open(sessionName: "work", paneID: "%3", new: true, initialDirectory: "/nonexistent-\(UUID().uuidString)")
        }

        // Remote bridge rejects explicit path on pane when Host lacks supportsFileTabInitialDirectory
        let oldState = SessionStateMessage(pairId: "pair-old", paneStates: ["%3": paneWithID], supportsFileBrowsing: true)
        let oldTransport = CLIRemoteHostBridge.Transport(
            pairID: "pair-old", hostName: "Old Mac", state: oldState,
            hasReceivedState: { true }, rooms: { [] }, roomNamed: { _ in nil }, windows: { [] }, panes: { [paneWithID] },
            paneState: { $0 == "%3" ? paneWithID : nil }, projects: { [] },
            sendCommand: { _, _, _ in .success(for: UUID()) },
            submitAgentResponse: { _, _, _, _ in true }
        )
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 973, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let rejectedPath = await CLIRemoteHostBridge.handle(
            .init(id: "r53-old", method: "files.open", params: ["pane_id": .string("%3"), "path": .string("/remote/dir")]),
            transport: oldTransport, peer: operatorPeer, authorizer: authorizer
        )
        #expect(!rejectedPath.ok && rejectedPath.error?.code == "unsupported_on_remote_host")

        // R58: real HostFileBrowser.repositoryFile succeeds for relative path and rejects absolute / traversal paths
        let readmeURL = tmpDir.appendingPathComponent("README.md")
        try Data("# hi\n".utf8).write(to: readmeURL)
        var gitRunner = ProcessRunner()
        gitRunner.run = { _, _, _, _ in
            ProcessResult(exitCode: 0, stdout: Data((resolvedTmp + "\n").utf8), stderr: Data())
        }
        try await withDependencies {
            $0[ProcessRunner.self] = gitRunner
        } operation: {
            let entry = try await HostFileBrowser.shared.repositoryFile(path: "README.md", projectDirectory: resolvedTmp)
            #expect(entry.name == "README.md" && entry.kind == .markdown)
            await #expect(throws: FileBrowserError.self) {
                _ = try await HostFileBrowser.shared.repositoryFile(path: readmeURL.path, projectDirectory: resolvedTmp)
            }
            await #expect(throws: FileBrowserError.self) {
                _ = try await HostFileBrowser.shared.repositoryFile(path: "../escape.txt", projectDirectory: resolvedTmp)
            }
        }
    }

    @Test
    @MainActor
    func orbiterServiceHandlesBoundedHistoryLimitRealBotConversationIDAndUniqueReadOnlyResolution() async throws {
        // R55, R56, R59: multi-page --limit with exact olderPageEndID, real OrbiterBot encoding,
        // and fail-closed unique resolution for omitted settings <id> / draft --message-id
        let hostID = UUID()
        let bot1 = OrbiterBot(id: UUID())
        let bot2 = OrbiterBot(id: UUID())
        let m1 = RichChatMessage(id: UUID(), text: "q1", answer: "a1", isVerifiedBotReply: true)
        let m2 = RichChatMessage(id: UUID(), text: "q2", answer: "a2", isVerifiedBotReply: true)
        let m3 = RichChatMessage(id: UUID(), text: "q3", answer: "a3", isVerifiedBotReply: true)
        let m4 = RichChatMessage(id: UUID(), text: "q4", answer: "a4", isVerifiedBotReply: true)
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 974, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let botsList = LockArray<OrbieChatConversation>()
        botsList.append(.init(id: bot1.conversationID, title: "One"))
        let snapMessages = LockArray<RichChatMessage>()
        snapMessages.append(m1)

        func makePerform() -> @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse {
            { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case .orbiterDirectory:
                    resp.directory = OrbiterDirectory(bots: botsList.snapshot, history: [], vocabularyID: nil, timeZoneID: "UTC", engine: "codex", providerID: nil, nextOffset: nil)
                case let .orbiterSettings(id):
                    resp.bot = id == bot1.conversationID ? bot1 : bot2
                case let .snapshot(convID, endingAt):
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.conversationID = convID
                    if convID == "multi-page" {
                        if endingAt == nil {
                            snap.messages = [m3, m4]
                            snap.olderPageEndID = m2.id
                        } else if endingAt == m2.id {
                            snap.messages = [m1, m2]
                            snap.olderPageEndID = nil
                        }
                    } else {
                        snap.messages = snapMessages.snapshot
                    }
                    resp.snapshot = snap
                case let .orbiterDraft(_, messageID):
                    var draft = OrbiterBot(id: messageID)
                    draft.sourceMessageID = messageID
                    resp.bot = draft
                default:
                    break
                }
                return resp
            }
        }

        // R55: --limit 3 across 2 pages returns [m2, m3, m4] in chronological order with olderPageEndID == m1.id
        let histLimited = await OrbiterCLIService.handle(
            .init(id: "h1", method: "orbiter.history", params: ["id": .string("multi-page"), "limit": .int(3)]),
            peer: operatorPeer, authorizer: authorizer, resolveHostID: { hostID }, perform: makePerform()
        )
        #expect(histLimited.ok)
        if case let .object(snapObj) = histLimited.result?["snapshot"], case let .array(msgs) = snapObj["messages"] {
            let ids = msgs.compactMap { item -> String? in
                guard case let .object(dict) = item else { return nil }
                return dict["id"]?.stringValue
            }
            #expect(ids == [m2.id.uuidString, m3.id.uuidString, m4.id.uuidString])
            #expect(snapObj["olderPageEndID"]?.stringValue == m1.id.uuidString)
        } else {
            Issue.record("Expected snapshot messages")
        }

        // R56 & R59: orbiter.settings without id auto-resolves sole bot and publishes reusable conversation_id
        let soleSettings = await OrbiterCLIService.handle(
            .init(id: "s1", method: "orbiter.settings", params: [:]),
            peer: operatorPeer, authorizer: authorizer, resolveHostID: { hostID }, perform: makePerform()
        )
        #expect(soleSettings.ok && soleSettings.result?["conversation_id"]?.stringValue == bot1.conversationID)

        // Adding second bot makes omitted id fail closed
        botsList.append(.init(id: bot2.conversationID, title: "Two"))
        let ambiguousSettings = await OrbiterCLIService.handle(
            .init(id: "s2", method: "orbiter.settings", params: [:]),
            peer: operatorPeer, authorizer: authorizer, resolveHostID: { hostID }, perform: makePerform()
        )
        #expect(!ambiguousSettings.ok)

        // R59: orbiter.draft without --message-id auto-resolves unique verified reply, fails closed on 2 replies
        let soleDraft = await OrbiterCLIService.handle(
            .init(id: "d1", method: "orbiter.draft", params: ["id": .string(bot1.conversationID)]),
            peer: operatorPeer, authorizer: authorizer, resolveHostID: { hostID }, perform: makePerform()
        )
        #expect(soleDraft.ok)
        snapMessages.append(m2)
        let ambiguousDraft = await OrbiterCLIService.handle(
            .init(id: "d2", method: "orbiter.draft", params: ["id": .string(bot1.conversationID)]),
            peer: operatorPeer, authorizer: authorizer, resolveHostID: { hostID }, perform: makePerform()
        )
        #expect(!ambiguousDraft.ok)
    }

    // MARK: - Round 4 Regression Coverage (R46, R52, R53, R59, R61, R62, R63)

    @Test
    @MainActor
    func remoteBridgeErrorLookupDestinationDistinguishesMissingFileFromPermissionAndTransportErrors() async throws {
        // R46: BridgeError conforms to LocalizedError and remote ENOENT resolves `.notFound`,
        // while permission errors, transport failures, and trailing-slash missing dirs abort with 0 begin calls.
        let missingBridge = CLIRemoteHostBridge.BridgeError(
            code: "remote_command_failed",
            message: "No such file or directory: /dst/fresh.txt"
        )
        #expect(missingBridge.localizedDescription == "No such file or directory: /dst/fresh.txt")

        var beginDir = ""
        var beginName = ""
        let uploaded = try await FilesCLIService.streamUpload(
            params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/fresh.txt")],
            inspectDestination: { targetPath in
                try await FilesCLIService.lookupDestination {
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "remote_command_failed",
                        message: "No such file or directory: \(targetPath)"
                    )
                }
            },
            sendUpload: { op in
                if case let .begin(_, directory, name, _) = op {
                    beginDir = directory
                    beginName = name
                }
                return .uploaded(offset: 4, path: "/dst/fresh.txt")
            },
            openStream: { _, _ in
                let sent = LockCounter()
                return .init(size: 4, readChunk: { _ in
                    if sent.value > 0 {
                        return nil
                    }
                    sent.increment()
                    return Data("data".utf8)
                }, close: { })
            }
        )
        #expect(beginDir == "/dst" && beginName == "fresh.txt")
        if case let .uploaded(offset, path) = uploaded {
            #expect(offset == 4 && path == "/dst/fresh.txt")
        } else {
            Issue.record("Expected .uploaded response for new remote filename")
        }

        // Trailing-slash missing directory still fails closed with 0 upload operations
        let zeroCalls = LockCounter()
        await #expect(throws: FileBrowserError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/missing/")],
                inspectDestination: { targetPath in
                    try await FilesCLIService.lookupDestination {
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "remote_command_failed",
                            message: "No such file or directory: \(targetPath)"
                        )
                    }
                },
                sendUpload: { _ in
                    zeroCalls.increment()
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        #expect(zeroCalls.value == 0)

        // Permission denied from remote Host fails closed with 0 upload operations
        await #expect(throws: CLIRemoteHostBridge.BridgeError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/secret.txt")],
                inspectDestination: { targetPath in
                    try await FilesCLIService.lookupDestination {
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "remote_command_failed",
                            message: "Permission denied: \(targetPath)"
                        )
                    }
                },
                sendUpload: { _ in
                    zeroCalls.increment()
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        #expect(zeroCalls.value == 0)

        // Transport error NEVER resolves as `.notFound`, even if message text contains ENOENT
        await #expect(throws: CLIRemoteHostBridge.BridgeError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/fresh.txt")],
                inspectDestination: { _ in
                    try await FilesCLIService.lookupDestination {
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "remote_transport_error",
                            message: "No such file or directory"
                        )
                    }
                },
                sendUpload: { _ in
                    zeroCalls.increment()
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        #expect(zeroCalls.value == 0)
    }

    @Test
    @MainActor
    func streamingUploadCancelsWithoutFinishWhenPeerDisconnectsDuringFinalAppend() async throws {
        // R52: Using a real socketpair + APISocketStreamWriter, disconnecting while the final
        // append is blocked (~300ms) must cancel the upload with ZERO `.finish` calls, while
        // keeping the peer connected commits via `.finish` with ZERO `.cancel` calls.
        func runCase(disconnectDuringAppend: Bool) async throws -> (ops: [String], frames: [String]) {
            var fds: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            let serverFD = fds[0]
            let clientFD = fds[1]
            var clientClosed = false
            defer {
                close(serverFD)
                if !clientClosed {
                    close(clientFD)
                }
            }
            let writer = APISocketStreamWriter(fd: serverFD)
            let recordedOps = LockArray<String>()
            let startedID = LockArray<UUID>()
            let cancelledID = LockArray<UUID>()
            let readFrames = LockArray<String>()
            var readerTask: Task<Void, Never>?
            if !disconnectDuringAppend {
                readerTask = Task.detached {
                    var data = Data()
                    var buf = [UInt8](repeating: 0, count: 4_096)
                    while true {
                        let n = Darwin.read(clientFD, &buf, buf.count)
                        if n <= 0 {
                            break
                        }
                        data.append(contentsOf: buf.prefix(n))
                    }
                    let lines = String(decoding: data, as: UTF8.self)
                        .split(separator: "\n", omittingEmptySubsequences: true)
                        .map(String.init)
                    for line in lines {
                        readFrames.append(line)
                    }
                }
            }

            let req = JSONRPCRequest(
                id: disconnectDuringAppend ? "r52-disc" : "r52-ok",
                method: "files.upload.stream",
                params: ["local_file": .string("/tmp/sample.bin"), "to": .string("/dst")]
            )
            await FilesCLIService.runStreamingUpload(
                request: req,
                writer: writer,
                inspectDestination: {
                    .existing(FileBrowserEntry(path: $0, name: "dst", kind: .directory, size: 0, revision: "r1"))
                },
                sendUpload: { op in
                    switch op {
                    case let .begin(id, _, _, _):
                        startedID.append(id)
                        recordedOps.append("begin")
                        return .uploaded(offset: 0, path: "")
                    case .append:
                        recordedOps.append("append")
                        // Simulate a slow final append that ignores Swift Task cancellation
                        // (e.g. an in-flight RPC) while the client closes its socket mid-call.
                        if disconnectDuringAppend {
                            clientClosed = true
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                                close(clientFD)
                            }
                        }
                        await withCheckedContinuation { continuation in
                            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
                                continuation.resume()
                            }
                        }
                        return .uploaded(offset: 4, path: "")
                    case let .finish(id, _):
                        #expect(startedID.snapshot.first == id)
                        recordedOps.append("finish")
                        return .uploaded(offset: 4, path: "/dst/sample.bin")
                    case let .cancel(id):
                        cancelledID.append(id)
                        recordedOps.append("cancel")
                        return .uploaded(offset: 0, path: "")
                    }
                },
                openStream: { _, _ in
                    let sent = LockCounter()
                    return .init(size: 4, readChunk: { _ in
                        if sent.value > 0 {
                            return nil
                        }
                        sent.increment()
                        return Data("test".utf8)
                    }, close: { })
                }
            )
            // Shutdown write side on serverFD so the connected reader sees EOF and terminates.
            _ = shutdown(serverFD, SHUT_RDWR)
            await readerTask?.value
            if disconnectDuringAppend {
                #expect(startedID.snapshot.count == 1 && cancelledID.snapshot == startedID.snapshot)
            }
            return (recordedOps.snapshot, readFrames.snapshot)
        }

        let disconnected = try await runCase(disconnectDuringAppend: true)
        #expect(disconnected.ops == ["begin", "append", "cancel"])

        let connected = try await runCase(disconnectDuringAppend: false)
        #expect(connected.ops == ["begin", "append", "finish"])
        #expect(connected.frames.contains { $0.contains("\"upload.complete\"") })
        #expect(connected.frames.contains { $0.contains("\"completed\"") })
    }

    @Test
    @MainActor
    func explicitDirectoryFileTabOpensDedicatedTabWithoutMutatingPrimaryTab() async throws {
        // R53: `files open /B --pane %7` (without `--new`) must open a dedicated File Tab
        // whose `FileBrowserTab` view lands on `/B`, without clobbering an open primary tab
        // or resetting its independent per-Viewer navigation path.
        let baseTmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r53-\(UUID().uuidString)")
        let dirA = baseTmp.appendingPathComponent("A")
        let dirASub = dirA.appendingPathComponent("sub")
        let dirB = baseTmp.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: dirASub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseTmp) }
        let resolvedA = dirA.standardizedFileURL.path
        let resolvedASub = dirASub.standardizedFileURL.path
        let resolvedB = dirB.standardizedFileURL.path

        let paneIdentity = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneInfo = PaneInfo(
            paneId: "%7",
            target: "work:0.0",
            sessionName: "work",
            windowIndex: 0,
            tmuxWindowId: "@1",
            paneIndex: 0,
            command: "zsh",
            currentPath: resolvedA,
            width: 80,
            height: 24,
            isActive: true,
            windowName: "main",
            isWindowActive: true,
            workspaceIdentity: paneIdentity
        )
        let service = HostFileTabService()
        service.resolvePane = { _, _ in paneInfo }
        service.projectDirectory = { _ in resolvedA }

        // 1. Default open without explicit path creates primary tab at A
        let primary = try await service.open(sessionName: "work", paneID: "%7", new: false)
        #expect(primary.isPrimary && primary.initialDirectory == resolvedA)
        let primaryView = FileBrowserTab(hostTab: primary)
        #expect(primaryView.path == resolvedA)
        // User navigates inside primary tab independently
        primaryView.navigate(resolvedASub)
        #expect(primaryView.path == resolvedASub)

        // 2. Explicit `/B` without `--new` opens a dedicated tab rooted at `/B`
        let tabB = try await service.open(sessionName: "work", paneID: "%7", new: false, initialDirectory: resolvedB)
        #expect(tabB.id != primary.id && !tabB.isPrimary && tabB.initialDirectory == resolvedB)
        let viewB = FileBrowserTab(hostTab: tabB)
        #expect(viewB.path == resolvedB)

        // Primary tab descriptor and existing view navigation remain untouched
        let currentPrimary = try #require(service.tabs.first { $0.id == primary.id })
        #expect(currentPrimary.initialDirectory == resolvedA)
        primaryView.updateHostTab(currentPrimary)
        #expect(primaryView.path == resolvedASub)

        // 3. Omitting explicit path without `--new` still reuses the primary tab
        let reusedPrimary = try await service.open(sessionName: "work", paneID: "%7", new: false)
        #expect(reusedPrimary.id == primary.id)

        // 4. `--new` without explicit path still creates a separate non-primary tab
        let extraTab = try await service.open(sessionName: "work", paneID: "%7", new: true)
        #expect(extraTab.id != primary.id && extraTab.id != tabB.id && !extraTab.isPrimary)
    }

    @Test
    @MainActor
    func orbiterSettingsAutoResolutionIgnoresDisabledBotsWhileExplicitIDAllowsThem() async throws {
        // R59: Omitted `<id>` counts only active bots (legacy `state == nil` treated as active);
        // explicit `<id>` can still inspect disabled bots.
        let hostID = UUID()
        let activeBot = OrbiterBot(id: UUID())
        let activeBot2 = OrbiterBot(id: UUID())
        let disabledBot = OrbiterBot(id: UUID())
        let legacyBot = OrbiterBot(id: UUID())
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 980, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let botsByID: [String: OrbiterBot] = [
            activeBot.conversationID: activeBot,
            activeBot2.conversationID: activeBot2,
            disabledBot.conversationID: disabledBot,
            legacyBot.conversationID: legacyBot,
        ]

        func query(entries: [OrbieChatConversation], explicitID: String? = nil) async -> JSONRPCResponse {
            var params: [String: JSONValue] = [:]
            if let explicitID {
                params["id"] = .string(explicitID)
            }
            return await OrbiterCLIService.handle(
                .init(id: "r59", method: "orbiter.settings", params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                resolveHostID: { hostID },
                perform: { command in
                    var resp = OrbieChatResponse(hostID: hostID)
                    switch command.operation {
                    case .orbiterDirectory:
                        resp.directory = OrbiterDirectory(
                            bots: entries,
                            history: [],
                            vocabularyID: nil,
                            timeZoneID: "UTC",
                            engine: "codex",
                            providerID: nil,
                            nextOffset: nil
                        )
                    case let .orbiterSettings(id):
                        resp.bot = botsByID[id]
                    default:
                        break
                    }
                    return resp
                }
            )
        }

        // 1 active + 1 disabled -> auto-selects the active bot
        let mixedResp = await query(entries: [
            .init(id: activeBot.conversationID, title: "Active", state: .active),
            .init(id: disabledBot.conversationID, title: "Paused", state: .disabled),
        ])
        #expect(mixedResp.ok && mixedResp.result?["conversation_id"]?.stringValue == activeBot.conversationID)

        // 0 active + 1 disabled -> fails closed
        let onlyDisabledResp = await query(entries: [
            .init(id: disabledBot.conversationID, title: "Paused", state: .disabled),
        ])
        #expect(!onlyDisabledResp.ok)

        // 2 active + 1 disabled -> fails closed as ambiguous
        let twoActiveResp = await query(entries: [
            .init(id: activeBot.conversationID, title: "A1", state: .active),
            .init(id: activeBot2.conversationID, title: "A2", state: .active),
            .init(id: disabledBot.conversationID, title: "Paused", state: .disabled),
        ])
        #expect(!twoActiveResp.ok)

        // 1 legacy (`state: nil`) + 1 disabled -> auto-selects legacy entry
        let legacyResp = await query(entries: [
            .init(id: legacyBot.conversationID, title: "Legacy", state: nil),
            .init(id: disabledBot.conversationID, title: "Paused", state: .disabled),
        ])
        #expect(legacyResp.ok && legacyResp.result?["conversation_id"]?.stringValue == legacyBot.conversationID)

        // Explicit `<id>` still succeeds for a disabled bot
        let explicitDisabled = await query(
            entries: [.init(id: disabledBot.conversationID, title: "Paused", state: .disabled)],
            explicitID: disabledBot.conversationID
        )
        #expect(explicitDisabled.ok && explicitDisabled.result?["conversation_id"]?.stringValue == disabledBot.conversationID)
    }

    @Test
    @MainActor
    func orbiterDraftAutoResolutionScansAcrossPagesAndFailsClosedOnBudgetExhaustion() async throws {
        // R61: `orbiter.draft` without `--message-id` walks older pages to verify conversation-wide
        // uniqueness, stops early on a 2nd candidate, fails closed on scan-budget exhaustion, and
        // still honors explicit `--message-id` directly without scanning.
        let hostID = UUID()
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 981, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let m1 = RichChatMessage(id: UUID(), text: "q1", answer: "valid-1", isVerifiedBotReply: true)
        let m2Failed = RichChatMessage(id: UUID(), text: "q2", answer: nil, issue: "failed", isVerifiedBotReply: false)
        let m3Pending = RichChatMessage(id: UUID(), text: "q3", answer: nil, pending: true, isVerifiedBotReply: false)
        let m4Valid = RichChatMessage(id: UUID(), text: "q4", answer: "valid-4", isVerifiedBotReply: true)
        let m4Failed = RichChatMessage(id: UUID(), text: "q4", answer: nil, issue: "timeout", isVerifiedBotReply: false)

        // 1. Cross-page 2 valid replies (m1 on older page + m4Valid on latest page) -> fail closed
        let crossPageAmbiguous = await OrbiterCLIService.handle(
            .init(id: "r61-amb", method: "orbiter.draft", params: ["id": .string("bot/a")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                if case let .snapshot(convID, endingAt) = command.operation {
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.conversationID = convID
                    if endingAt == nil {
                        snap.messages = [m2Failed, m3Pending, m4Valid]
                        snap.olderPageEndID = m1.id
                    } else if endingAt == m1.id {
                        snap.messages = [m1]
                        snap.olderPageEndID = nil
                    }
                    resp.snapshot = snap
                }
                return resp
            }
        )
        #expect(!crossPageAmbiguous.ok)

        // 2. Unique valid reply on older page (m1 only; latest page has only failed/pending) -> auto-selects m1
        let olderDraftChosen = LockArray<UUID>()
        let olderUnique = await OrbiterCLIService.handle(
            .init(id: "r61-old", method: "orbiter.draft", params: ["id": .string("bot/b")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case let .snapshot(convID, endingAt):
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.conversationID = convID
                    if endingAt == nil {
                        snap.messages = [m2Failed, m3Pending, m4Failed]
                        snap.olderPageEndID = m1.id
                    } else if endingAt == m1.id {
                        snap.messages = [m1]
                        snap.olderPageEndID = nil
                    }
                    resp.snapshot = snap
                case let .orbiterDraft(_, messageID):
                    olderDraftChosen.append(messageID)
                    var draft = OrbiterBot(id: messageID)
                    draft.sourceMessageID = messageID
                    resp.bot = draft
                default:
                    break
                }
                return resp
            }
        )
        #expect(olderUnique.ok && olderDraftChosen.snapshot == [m1.id])

        // 3. Explicit --message-id goes straight to `.orbiterDraft` with 0 snapshot scans
        let snapshotCalls = LockCounter()
        let explicitTarget = await OrbiterCLIService.handle(
            .init(id: "r61-exp", method: "orbiter.draft", params: ["id": .string("bot/a"), "message_id": .string(m1.id.uuidString)]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case .snapshot:
                    snapshotCalls.increment()
                case let .orbiterDraft(_, messageID):
                    var draft = OrbiterBot(id: messageID)
                    draft.sourceMessageID = messageID
                    resp.bot = draft
                default:
                    break
                }
                return resp
            }
        )
        #expect(explicitTarget.ok && snapshotCalls.value == 0)

        // 4. Page-budget exhaustion (> 20 pages with olderPageEndID still non-nil) -> fail closed
        let budgetExhausted = await OrbiterCLIService.handle(
            .init(id: "r61-cap", method: "orbiter.draft", params: ["id": .string("bot/deep")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                if case let .snapshot(convID, endingAt) = command.operation {
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.conversationID = convID
                    snap.messages = endingAt == nil
                        ? [m4Valid]
                        : [RichChatMessage(id: UUID(), text: "old", answer: nil, issue: "failed", isVerifiedBotReply: false)]
                    snap.olderPageEndID = UUID()
                    resp.snapshot = snap
                }
                return resp
            }
        )
        #expect(!budgetExhausted.ok)
    }

    @Test
    @MainActor
    func orbiterHistoryEnforcesByteBudgetAndPreservesLosslessPaginationCursor() async throws {
        // R62: 6 messages x 190 KiB across 2 pages must stay under CLI's 1 MiB frame limit
        // and emit a lossless `olderPageEndID` so subsequent `--ending-at` fetches all 6 with
        // zero duplicates and zero gaps.
        let hostID = UUID()
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 982, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let chunk190K = String(repeating: "x", count: 190 * 1_024)
        let allMessages = (1...6).map { idx in
            RichChatMessage(id: UUID(), text: "q\(idx)", answer: "m\(idx):" + chunk190K)
        }
        let allIDs = allMessages.map(\.id)

        func servePage(endingAt: UUID?) -> OrbieChatSnapshot {
            var snap = OrbieChatSnapshot(hostID: hostID)
            snap.conversationID = "bot/large"
            let endIdx: Int
            if let endingAt, let idx = allIDs.firstIndex(of: endingAt) {
                endIdx = idx
            } else {
                endIdx = allMessages.count - 1
            }
            let startIdx = max(0, endIdx - (OrbieChatWire.pageSize - 1))
            snap.messages = Array(allMessages[startIdx...endIdx])
            snap.olderPageEndID = startIdx > 0 ? allMessages[startIdx - 1].id : nil
            return snap
        }

        let perform: @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse = { command in
            var resp = OrbieChatResponse(hostID: hostID)
            if case let .snapshot(_, endingAt) = command.operation {
                resp.snapshot = servePage(endingAt: endingAt)
            }
            return resp
        }

        var collectedIDs: [String] = []
        var cursor: String?
        var iterations = 0
        repeat {
            iterations += 1
            var params: [String: JSONValue] = ["id": .string("bot/large"), "limit": .int(6)]
            if let cursor {
                params["ending_at"] = .string(cursor)
            }
            let resp = await OrbiterCLIService.handle(
                .init(id: "r62-\(iterations)", method: "orbiter.history", params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                resolveHostID: { hostID },
                perform: perform
            )
            #expect(resp.ok)
            let frameBytes = try JSONEncoder().encode(resp).count
            #expect(frameBytes < 1_024 * 1_024)
            guard case let .object(snapObj) = resp.result?["snapshot"], case let .array(msgs) = snapObj["messages"] else {
                Issue.record("Missing snapshot in orbiter.history response")
                break
            }
            let pageIDs = msgs.compactMap { item -> String? in
                guard case let .object(dict) = item else { return nil }
                return dict["id"]?.stringValue
            }
            #expect(!pageIDs.isEmpty)
            collectedIDs = pageIDs + collectedIDs
            cursor = snapObj["olderPageEndID"]?.stringValue
        } while
            cursor != nil && iterations < 10

        #expect(iterations >= 2)
        #expect(collectedIDs == allIDs.map(\.uuidString))

        // Default single-page call (omitted `limit`) with 3 x 400 KiB messages also stays < 1 MiB
        let huge400K = String(repeating: "y", count: 400 * 1_024)
        let hugeMsgs = (1...3).map { idx in
            RichChatMessage(id: UUID(), text: "h\(idx)", answer: huge400K)
        }
        let singleHugeResp = await OrbiterCLIService.handle(
            .init(id: "r62-single", method: "orbiter.history", params: ["id": .string("bot/huge")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { _ in
                var resp = OrbieChatResponse(hostID: hostID)
                var snap = OrbieChatSnapshot(hostID: hostID)
                snap.conversationID = "bot/huge"
                snap.messages = hugeMsgs
                snap.olderPageEndID = nil
                resp.snapshot = snap
                return resp
            }
        )
        #expect(singleHugeResp.ok)
        #expect(try JSONEncoder().encode(singleHugeResp).count < 1_024 * 1_024)
        if case let .object(snapObj) = singleHugeResp.result?["snapshot"], case let .array(msgs) = snapObj["messages"] {
            #expect(msgs.count == 2)
            #expect(snapObj["olderPageEndID"]?.stringValue == hugeMsgs[0].id.uuidString)
        } else {
            Issue.record("Expected trimmed snapshot on oversized single page")
        }
    }

    @Test
    @MainActor
    func concurrentIfMissingWorktreeCreationSerializesAndReportsExternalConflict() async throws {
        // R63:
        // 1. Two concurrent in-process `--if-missing --worktree` requests for the same canonical
        //    Room serialize on RoomCreationGate so only 1 worktree is created and the 2nd reuses.
        // 2. If an external process creates the Room while `worktrees.create` is in flight, both
        //    local (`createLocalSessionExtended`) and remote (`executeRemoteCreateSession`) fail
        //    explicitly naming the Room, branch, and retained worktree path.
        // 3. Control: non-worktree `--if-missing` racing an external creation still returns `created == false`.
        let sessionID = UUID()
        let winID = UUID()
        let paneID = UUID()
        let captureLine = makeTmuxPaneLine(
            paneID: "%9",
            sessionName: "team",
            tmuxWindowID: "@9",
            serverID: "100:1",
            sessionUUID: sessionID,
            windowUUID: winID,
            paneUUID: paneID
        ) + "\n"
        let launchCore = SessionLaunchTestCore(launch: LaunchCommand(command: "codex", args: []))

        // --- Subtest 1: Concurrent in-process `--if-missing --worktree` serialization ---
        let worktreeCalls = LockCounter()
        let sessionCreatedFlag = LockCounter()
        let (pauseStream, pauseCont) = AsyncStream<Void>.makeStream()
        let enteredWorktree = LockCounter()

        var serializedRunner = ProcessRunner()
        serializedRunner.run = { _, args, _, _ in
            if args.contains("list-sessions") {
                let out = sessionCreatedFlag.value > 0 ? "team\n" : ""
                return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            }
            if args.contains("new-session") {
                sessionCreatedFlag.increment()
                return ProcessResult(exitCode: 0, stdout: Data("100:1\u{1f}%9\n".utf8), stderr: Data())
            }
            if args.contains("display-message") {
                return ProcessResult(exitCode: 0, stdout: Data(captureLine.utf8), stderr: Data())
            }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }

        try await withDependencies {
            $0[ProcessRunner.self] = serializedRunner
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, req in
                worktreeCalls.increment()
                enteredWorktree.increment()
                for await _ in pauseStream {
                    break
                }
                return "/tmp/repo/.worktrees/\(req.name)"
            }
        } operation: {
            let tmux = TmuxService()
            let gate = AppCoordinator.RoomCreationGate()
            let paramsA: [String: JSONValue] = [
                "name": .string("team"),
                "path": .string("/tmp/repo"),
                "if_missing": .bool(true),
                "worktree": .object(["name": .string("feature-a"), "expected_head": .string("abc123")]),
            ]
            let paramsB: [String: JSONValue] = [
                "name": .string("team"),
                "path": .string("/tmp/repo"),
                "if_missing": .bool(true),
                "worktree": .object(["name": .string("feature-b"), "expected_head": .string("abc123")]),
            ]
            let taskA = Task { @MainActor in
                try await AppCoordinator.createLocalSessionExtended(
                    params: paramsA,
                    tmux: tmux,
                    gate: gate,
                    coreForPlugin: { _ in launchCore }
                )
            }
            for _ in 0..<100 where enteredWorktree.value == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(enteredWorktree.value == 1)
            let taskB = Task { @MainActor in
                try await AppCoordinator.createLocalSessionExtended(
                    params: paramsB,
                    tmux: tmux,
                    gate: gate,
                    coreForPlugin: { _ in launchCore }
                )
            }
            try await Task.sleep(for: .milliseconds(30))
            pauseCont.finish()
            let (outA, outB) = try await (taskA.value, taskB.value)
            #expect(outA.created && outA.sessionName == "team")
            #expect(!outB.created && outB.sessionName == "team")
            #expect(worktreeCalls.value == 1)
        }

        // --- Subtest 2: External race during `worktrees.create` fails explicitly on BOTH local & remote ---
        func makeExternalRaceRunner(externalAppeared: LockCounter) -> ProcessRunner {
            var runner = ProcessRunner()
            runner.run = { _, args, _, _ in
                if args.contains("list-sessions") {
                    let out = externalAppeared.value > 0 ? "team\n" : ""
                    return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
                }
                if args.contains("new-session") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("duplicate session: team\n".utf8))
                }
                if args.contains("display-message") {
                    return ProcessResult(exitCode: 0, stdout: Data(captureLine.utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
            return runner
        }

        let localExternalAppeared = LockCounter()
        await withDependencies {
            $0[ProcessRunner.self] = makeExternalRaceRunner(externalAppeared: localExternalAppeared)
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, req in
                // External process creates room `team` while worktree creation runs
                localExternalAppeared.increment()
                return "/tmp/repo/.worktrees/\(req.name)"
            }
        } operation: {
            let tmux = TmuxService()
            let gate = AppCoordinator.RoomCreationGate()
            do {
                _ = try await AppCoordinator.createLocalSessionExtended(
                    params: [
                        "name": .string("team"),
                        "path": .string("/tmp/repo"),
                        "if_missing": .bool(true),
                        "worktree": .object(["name": .string("feature-ext"), "expected_head": .string("abc123")]),
                    ],
                    tmux: tmux,
                    gate: gate,
                    coreForPlugin: { _ in launchCore }
                )
                Issue.record("Expected local external-race worktree creation to throw explicit conflict error")
            } catch {
                let message = error.localizedDescription
                #expect(message.contains("team"))
                #expect(message.contains("feature-ext"))
                #expect(message.contains("/tmp/repo/.worktrees/feature-ext"))
            }
        }

        let remoteExternalAppeared = LockCounter()
        try await withDependencies {
            $0[ProcessRunner.self] = makeExternalRaceRunner(externalAppeared: remoteExternalAppeared)
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[RoomDirectoryClient.self].resolve = { $0 }
            $0[AgentForkWorktreeClient.self].create = { _, req in
                remoteExternalAppeared.increment()
                return "/tmp/repo/.worktrees/\(req.name)"
            }
        } operation: {
            let tmux = TmuxService()
            let gate = AppCoordinator.RoomCreationGate()
            let spec = CreateTmuxSession(
                sessionName: "team",
                width: 200,
                height: 50,
                workingDirectory: "/tmp/repo",
                pluginID: "codex",
                requireAgentLaunch: true,
                worktree: .init(name: "feature-remote", expectedHead: "abc123"),
                ifMissing: true
            )
            let resp = try await AppCoordinator.executeRemoteCreateSession(
                command: CommandMessage(paneId: "", command: .createTmuxSession(spec)),
                spec: spec,
                gate: gate,
                tmuxService: tmux,
                core: launchCore,
                defaultCommand: "codex",
                modelShortcutDefaults: { nil },
                modelPreferences: nil,
                hostID: UUID()
            )
            #expect(!resp.success)
            let err = try #require(resp.error)
            #expect(err.contains("team"))
            #expect(err.contains("feature-remote"))
            #expect(err.contains("/tmp/repo/.worktrees/feature-remote"))
        }

        // --- Subtest 3 (Control): Non-worktree `--if-missing` external race cleanly returns `created == false` ---
        let plainRaceCalls = LockCounter()
        var plainRaceRunner = ProcessRunner()
        plainRaceRunner.run = { _, args, _, _ in
            if args.contains("list-sessions") {
                plainRaceCalls.increment()
                // Initial pre-check sees nothing; createSession sees duplicate/existing `team`
                let out = plainRaceCalls.value <= 2 ? "" : "team\n"
                return ProcessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            }
            if args.contains("new-session") {
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("duplicate session: team\n".utf8))
            }
            if args.contains("display-message") {
                return ProcessResult(exitCode: 0, stdout: Data(captureLine.utf8), stderr: Data())
            }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        try await withDependencies {
            $0[ProcessRunner.self] = plainRaceRunner
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
        } operation: {
            let tmux = TmuxService()
            let gate = AppCoordinator.RoomCreationGate()
            let outcome = try await AppCoordinator.createLocalSessionExtended(
                params: [
                    "name": .string("team"),
                    "path": .string("/tmp"),
                    "if_missing": .bool(true),
                ],
                tmux: tmux,
                gate: gate,
                coreForPlugin: { _ in nil }
            )
            #expect(!outcome.created && outcome.sessionName == "team")
        }
    }

    // MARK: - Round 5 Regression Coverage (R46, R52, R61, R62)

    @Test
    @MainActor
    func remoteRelayCommandFailedENOENTRoundTripsThroughHostFileBrowserAndUnwrapCommandResult() async throws {
        // R46: End-to-end conversion from real HostFileBrowser ENOENT -> CommandResponseMessage(success: false)
        // -> ViewerRelayClientError.commandFailed -> CLIRemoteHostBridge.unwrapCommandResult -> lookupDestination -> upload.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r46-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let targetPath = tmpDir.appendingPathComponent("fresh.txt").standardizedFileURL.path

        func relayInspect(_ path: String) async throws -> FileBrowserResponse {
            // Simulate Host returning CommandResponseMessage.failure from real HostFileBrowser.info
            let hostResponse: CommandResponseMessage
            do {
                let fb = try await HostFileBrowser.shared.request(.info(path: path))
                hostResponse = CommandResponseMessage(commandId: UUID(), success: true, fileBrowser: fb)
            } catch {
                hostResponse = .failure(for: UUID(), error: error.localizedDescription)
            }
            // Simulate ViewerRelayClient converting success == false into .failure(.commandFailed)
            let relayResult: Result<CommandResponseMessage, any Error> = hostResponse.success
                ? .success(hostResponse)
                : .failure(ViewerRelayClientError.commandFailed(hostResponse.error ?? "Unknown error"))
            let unwrapped = try CLIRemoteHostBridge.unwrapCommandResult(relayResult)
            guard let fb = unwrapped.fileBrowser else {
                throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Missing metadata")
            }
            return fb
        }

        var beginDir = ""
        var beginName = ""
        let uploaded = try await FilesCLIService.streamUpload(
            params: ["local_file": .string("/tmp/sample.txt"), "to": .string(targetPath)],
            inspectDestination: { path in
                try await FilesCLIService.lookupDestination {
                    try await relayInspect(path)
                }
            },
            sendUpload: { op in
                if case let .begin(_, directory, name, _) = op {
                    beginDir = directory
                    beginName = name
                }
                return .uploaded(offset: 4, path: targetPath)
            },
            openStream: { _, _ in
                let sent = LockCounter()
                return .init(size: 4, readChunk: { _ in
                    if sent.value > 0 {
                        return nil
                    }
                    sent.increment()
                    return Data("abcd".utf8)
                }, close: { })
            }
        )
        #expect(beginDir == tmpDir.standardizedFileURL.path && beginName == "fresh.txt")
        if case let .uploaded(offset, path) = uploaded {
            #expect(offset == 4 && path == targetPath)
        } else {
            Issue.record("Expected .uploaded for new remote filename through Relay commandFailed conversion")
        }

        // Trailing-slash missing directory, permission denied, and genuine transport failures all abort with 0 begin calls
        let zeroBegins = LockCounter()
        await #expect(throws: FileBrowserError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string(tmpDir.path + "/missing/")],
                inspectDestination: { path in
                    try await FilesCLIService.lookupDestination { try await relayInspect(path) }
                },
                sendUpload: { _ in
                    zeroBegins.increment()
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        await #expect(throws: CLIRemoteHostBridge.BridgeError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/secret.txt")],
                inspectDestination: { path in
                    try await FilesCLIService.lookupDestination {
                        _ = try CLIRemoteHostBridge.unwrapCommandResult(
                            .failure(ViewerRelayClientError.commandFailed("Permission denied: \(path)"))
                        )
                        return .uploaded(offset: 0, path: "")
                    }
                },
                sendUpload: { _ in
                    zeroBegins.increment()
                    return .uploaded(offset: 0, path: "")
                }
            )
        }
        for transportErr: ViewerRelayClientError in [.timeout, .notConnected] {
            await #expect(throws: CLIRemoteHostBridge.BridgeError.self) {
                _ = try await FilesCLIService.streamUpload(
                    params: ["local_file": .string("/tmp/sample.txt"), "to": .string("/dst/fresh.txt")],
                    inspectDestination: { _ in
                        try await FilesCLIService.lookupDestination {
                            _ = try CLIRemoteHostBridge.unwrapCommandResult(.failure(transportErr))
                            return .uploaded(offset: 0, path: "")
                        }
                    },
                    sendUpload: { _ in
                        zeroBegins.increment()
                        return .uploaded(offset: 0, path: "")
                    }
                )
            }
        }
        #expect(zeroBegins.value == 0)
    }

    @Test
    @MainActor
    func streamingUploadBeginDisconnectReleasesRealHostUploadSlotsImmediately() async throws {
        // R52: Disconnecting after the remote Host executes `HostFileUploads.begin` but before the
        // receipt returns must still send `.cancel(id:)` so 4 consecutive disconnects leave 0 staging
        // files and the 5th upload succeeds immediately without hitting the 4-slot limit.
        let dstDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r52-begin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dstDir) }
        let uploads = HostFileUploads()

        func stagingFileCount() -> Int {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dstDir.path)) ?? []
            return names.filter { $0.hasPrefix(".ctrlx-upload-") }.count
        }

        // 4 consecutive disconnects during in-flight `.begin` receipt delivery
        for attempt in 1...4 {
            var fds: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            let serverFD = fds[0]
            let clientFD = fds[1]
            var clientClosed = false
            defer {
                close(serverFD)
                if !clientClosed {
                    close(clientFD)
                }
            }
            let writer = APISocketStreamWriter(fd: serverFD)
            let cancelCount = LockCounter()
            let req = JSONRPCRequest(
                id: "r52-begin-\(attempt)",
                method: "files.upload.stream",
                params: ["local_file": .string("/tmp/f\(attempt).txt"), "to": .string(dstDir.path)]
            )
            await FilesCLIService.runStreamingUpload(
                request: req,
                writer: writer,
                inspectDestination: {
                    .existing(FileBrowserEntry(path: $0, name: "dst", kind: .directory, size: 0, revision: "r1"))
                },
                sendUpload: { op in
                    switch op {
                    case .begin:
                        // Remote Host accepts `.begin` and creates the real staging slot immediately.
                        let resp = try await uploads.request(op)
                        // Client disconnects before the receipt arrives back at Viewer.
                        clientClosed = true
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                            close(clientFD)
                        }
                        try await Task.sleep(for: .milliseconds(250))
                        return resp
                    case .cancel:
                        cancelCount.increment()
                        return try await uploads.request(op)
                    default:
                        return try await uploads.request(op)
                    }
                },
                openStream: { _, _ in
                    let sent = LockCounter()
                    return .init(size: 4, readChunk: { _ in
                        if sent.value > 0 {
                            return nil
                        }
                        sent.increment()
                        return Data("test".utf8)
                    }, close: { })
                }
            )
            #expect(cancelCount.value == 1)
            #expect(stagingFileCount() == 0)
        }

        // 5th healthy upload succeeds immediately (all 4 slots were released by `.cancel`)
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        let clientFD = fds[1]
        defer {
            close(serverFD)
            close(clientFD)
        }
        let writer = APISocketStreamWriter(fd: serverFD)
        let readerTask = Task.detached {
            var buf = [UInt8](repeating: 0, count: 4_096)
            while Darwin.read(clientFD, &buf, buf.count) > 0 { }
        }
        await FilesCLIService.runStreamingUpload(
            request: JSONRPCRequest(
                id: "r52-5th",
                method: "files.upload.stream",
                params: ["local_file": .string("/tmp/final.txt"), "to": .string(dstDir.path)]
            ),
            writer: writer,
            inspectDestination: {
                .existing(FileBrowserEntry(path: $0, name: "dst", kind: .directory, size: 0, revision: "r1"))
            },
            sendUpload: { op in
                try await uploads.request(op)
            },
            openStream: { _, _ in
                let sent = LockCounter()
                return .init(size: 5, readChunk: { _ in
                    if sent.value > 0 {
                        return nil
                    }
                    sent.increment()
                    return Data("hello".utf8)
                }, close: { })
            }
        )
        _ = shutdown(serverFD, SHUT_RDWR)
        await readerTask.value
        #expect(stagingFileCount() == 0)
        let saved = try Data(contentsOf: dstDir.appendingPathComponent("final.txt"))
        #expect(saved == Data("hello".utf8))
        await uploads.shutdown()
    }

    @Test
    @MainActor
    func orbiterDraftUsesHostVerifiedReplyMetadataAcrossPreviewTruncationAndLegacyHosts() async throws {
        // R61: `AgentMessagePresentation.make` sets `isVerifiedBotReply` from `AgentMessage.verifiedBotReply`,
        // preview/frame truncation preserves it, `orbiter.draft` counts truncated verified replies (both
        // same-page and cross-page), ignores unverified visible text, and fails closed on legacy Hosts (`nil`).
        let hostID = UUID()
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 985, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })
        let instance = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 1_234,
            processRuntimeID: "r1",
            workspacePane: WorkspacePaneIdentity(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "t1",
            displayName: "Codex",
            workingDirectory: "/tmp",
            capabilities: nil,
            readiness: .ready
        )

        func makeAgentMessage(answer: String?, verified: Bool) -> AgentMessage {
            var message = AgentMessage(instance: instance, text: "q")
            message.status = verified ? AgentWorkflowInvocationStatus.succeeded : .failed
            message.nativeEvent = verified
                ? PluginWorkflowEvent(
                    kind: .stopCandidate,
                    nativeTurnID: "turn-1",
                    transcriptPath: "/tmp/t1.jsonl",
                    text: answer ?? "",
                    hasPendingWork: false
                )
                : nil
            message.answer = answer
            return message
        }

        // Reproduce the Host snapshot truncation for >512 KiB preview and >1 MiB encrypted frame
        func presentAndTruncate(_ message: AgentMessage, encryptedFrameStrip: Bool = false) -> RichChatMessage {
            let presented = AgentMessagePresentation.make(message, agentTitles: [:], offersGiveToOrbie: false)
            if let answer = presented.answer, answer.utf8.count > OrbieChatWire.maximumAnswerBytes {
                return RichChatMessage(
                    id: presented.id,
                    text: presented.text,
                    answer: nil,
                    activity: presented.activity,
                    pending: presented.pending,
                    issue: "This reply exceeds the chat preview limit. Open the Agent tab to read its full reply.",
                    actions: presented.actions.filter { $0.id != "copy" },
                    activityIDs: presented.activityIDs,
                    source: presented.source,
                    completionTurn: presented.completionTurn,
                    recovery: presented.recovery,
                    delegationReports: presented.delegationReports,
                    isVerifiedBotReply: presented.isVerifiedBotReply
                )
            }
            if encryptedFrameStrip {
                return RichChatMessage(
                    id: presented.id,
                    text: presented.text,
                    answer: nil,
                    pending: presented.pending,
                    issue: "This reply exceeds the encrypted preview limit. Open the Agent tab to read its full reply.",
                    actions: presented.actions.filter { $0.id != "copy" },
                    isVerifiedBotReply: presented.isVerifiedBotReply
                )
            }
            return presented
        }

        let normalMsg = presentAndTruncate(makeAgentMessage(answer: "short verified reply", verified: true))
        let over512KMsg = presentAndTruncate(makeAgentMessage(answer: String(repeating: "a", count: 512 * 1_024 + 1), verified: true))
        let quotes512KMsg = presentAndTruncate(makeAgentMessage(answer: String(repeating: "\"", count: 512 * 1_024), verified: true), encryptedFrameStrip: true)
        let unverifiedWithText = presentAndTruncate(makeAgentMessage(answer: "partial unverified text", verified: false))

        #expect(normalMsg.isVerifiedBotReply == true)
        #expect(over512KMsg.answer == nil && over512KMsg.issue != nil && over512KMsg.isVerifiedBotReply == true)
        #expect(quotes512KMsg.answer == nil && quotes512KMsg.issue != nil && quotes512KMsg.isVerifiedBotReply == true)
        #expect(unverifiedWithText.answer == "partial unverified text" && unverifiedWithText.isVerifiedBotReply == false)

        // 1. Same-page normal + >512 KiB verified -> ambiguous, 0 `.orbiterDraft` calls
        let draftCalls = LockCounter()
        let samePageOver = await OrbiterCLIService.handle(
            .init(id: "r61-same-over", method: "orbiter.draft", params: ["id": .string("bot/x")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case .snapshot:
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.messages = [normalMsg, over512KMsg]
                    resp.snapshot = snap
                case .orbiterDraft:
                    draftCalls.increment()
                default:
                    break
                }
                return resp
            }
        )
        #expect(!samePageOver.ok && draftCalls.value == 0)

        // 2. Cross-page normal + 512 KiB quotes verified -> ambiguous, 0 `.orbiterDraft` calls
        let crossPageQuotes = await OrbiterCLIService.handle(
            .init(id: "r61-cross-quotes", method: "orbiter.draft", params: ["id": .string("bot/x")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case let .snapshot(_, endingAt):
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    if endingAt == nil {
                        snap.messages = [normalMsg]
                        snap.olderPageEndID = quotes512KMsg.id
                    } else {
                        snap.messages = [quotes512KMsg]
                        snap.olderPageEndID = nil
                    }
                    resp.snapshot = snap
                case .orbiterDraft:
                    draftCalls.increment()
                default:
                    break
                }
                return resp
            }
        )
        #expect(!crossPageQuotes.ok && draftCalls.value == 0)

        // 3. Single oversized verified reply (plus unverified text reply) -> auto-selects oversized verified reply
        let selectedIDs = LockArray<UUID>()
        let singleOver = await OrbiterCLIService.handle(
            .init(id: "r61-only-over", method: "orbiter.draft", params: ["id": .string("bot/x")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case .snapshot:
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.messages = [unverifiedWithText, over512KMsg]
                    resp.snapshot = snap
                case let .orbiterDraft(_, messageID):
                    selectedIDs.append(messageID)
                    var bot = OrbiterBot(id: messageID)
                    bot.sourceMessageID = messageID
                    resp.bot = bot
                default:
                    break
                }
                return resp
            }
        )
        #expect(singleOver.ok && selectedIDs.snapshot == [over512KMsg.id])

        // 4. Legacy Host omitting `isVerifiedBotReply` (`nil`) -> fails closed with 0 `.orbiterDraft` calls
        let legacyMsg = RichChatMessage(id: UUID(), text: "legacy", answer: "visible", isVerifiedBotReply: nil)
        let legacyAuto = await OrbiterCLIService.handle(
            .init(id: "r61-legacy", method: "orbiter.draft", params: ["id": .string("bot/old")]),
            peer: operatorPeer,
            authorizer: authorizer,
            resolveHostID: { hostID },
            perform: { command in
                var resp = OrbieChatResponse(hostID: hostID)
                switch command.operation {
                case .snapshot:
                    var snap = OrbieChatSnapshot(hostID: hostID)
                    snap.messages = [legacyMsg]
                    resp.snapshot = snap
                case .orbiterDraft:
                    draftCalls.increment()
                default:
                    break
                }
                return resp
            }
        )
        #expect(!legacyAuto.ok && draftCalls.value == 0)
    }

    @Test
    @MainActor
    func orbiterHistoryBoundsSingleOversizedEscapedMessageAndPreservesPagination() async throws {
        // R62: A single 512 KiB slash or quote reply escapes above 1 MiB under default JSON encoding.
        // Both default query and `--limit 1` must emit a `< 1 MiB` bounded stub keeping ID,
        // verification flag, issue, and `olderPageEndID` so callers can paginate past it cleanly.
        let hostID = UUID()
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 986, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let olderNormal = RichChatMessage(id: UUID(), text: "q1", answer: "normal older reply", isVerifiedBotReply: true)
        let slash512K = RichChatMessage(
            id: UUID(),
            text: "q2",
            answer: String(repeating: "/", count: 512 * 1_024),
            actions: [.init(id: "copy", title: "Copy Reply"), .init(id: "save-bot", title: "Save as Orbiter…")],
            isVerifiedBotReply: true
        )
        let quote512K = RichChatMessage(
            id: UUID(),
            text: "q3",
            answer: String(repeating: "\"", count: 512 * 1_024),
            isVerifiedBotReply: true
        )

        for oversized in [slash512K, quote512K] {
            for limitParam: Int? in [nil, 1] {
                var params: [String: JSONValue] = ["id": .string("bot/slash")]
                if let limitParam {
                    params["limit"] = .int(limitParam)
                }
                let perform: @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse = { command in
                    var resp = OrbieChatResponse(hostID: hostID)
                    if case let .snapshot(_, endingAt) = command.operation {
                        var snap = OrbieChatSnapshot(hostID: hostID)
                        snap.conversationID = "bot/slash"
                        if endingAt == nil {
                            snap.messages = [olderNormal, oversized]
                            snap.olderPageEndID = nil
                        } else if endingAt == olderNormal.id {
                            snap.messages = [olderNormal]
                            snap.olderPageEndID = nil
                        }
                        resp.snapshot = snap
                    }
                    return resp
                }

                let page1 = await OrbiterCLIService.handle(
                    .init(id: "r62-s1", method: "orbiter.history", params: params),
                    peer: operatorPeer,
                    authorizer: authorizer,
                    resolveHostID: { hostID },
                    perform: perform
                )
                #expect(page1.ok)
                // Simulate remote_host metadata appended by CLIRemoteHostBridge and verify < 1 MiB
                var withRemote = page1
                if var result = withRemote.result {
                    result["remote_host"] = .object(["pair_id": .string("pair-1"), "name": .string("Remote Mac")])
                    withRemote = JSONRPCResponse(id: page1.id, result: result)
                }
                #expect(try JSONEncoder().encode(withRemote).count < 1_024 * 1_024)

                guard
                    case let .object(snap1) = page1.result?["snapshot"],
                    case let .array(msgs1) = snap1["messages"],
                    msgs1.count == 1,
                    case let .object(msg1) = msgs1[0] else {
                    Issue.record("Expected single bounded message on page 1")
                    continue
                }
                #expect(msg1["id"]?.stringValue == oversized.id.uuidString)
                #expect(msg1["answer"] == nil || msg1["answer"] == .null)
                #expect(msg1["issue"]?.stringValue?.isEmpty == false)
                #expect(msg1["isVerifiedBotReply"]?.boolValue == true)
                let nextCursor = try #require(snap1["olderPageEndID"]?.stringValue)
                #expect(nextCursor == olderNormal.id.uuidString)

                // Following `olderPageEndID` advances to `olderNormal` with full answer and nil cursor
                var page2Params = params
                page2Params["ending_at"] = .string(nextCursor)
                let page2 = await OrbiterCLIService.handle(
                    .init(id: "r62-s2", method: "orbiter.history", params: page2Params),
                    peer: operatorPeer,
                    authorizer: authorizer,
                    resolveHostID: { hostID },
                    perform: perform
                )
                #expect(page2.ok)
                if
                    case let .object(snap2) = page2.result?["snapshot"],
                    case let .array(msgs2) = snap2["messages"],
                    msgs2.count == 1,
                    case let .object(msg2) = msgs2[0] {
                    #expect(msg2["id"]?.stringValue == olderNormal.id.uuidString)
                    #expect(msg2["answer"]?.stringValue == "normal older reply")
                    #expect(snap2["olderPageEndID"] == nil || snap2["olderPageEndID"] == .null)
                } else {
                    Issue.record("Expected older normal message on page 2")
                }
            }
        }
    }

    // MARK: - Round 6 Regression Coverage (R64, R65)

    @Test
    @MainActor
    func workflowAttachmentUploadSwitchesLargeImagesToChunksDetectsMediaTypesAndCleansUpFailures() async throws {
        // R64 & R65: Real AgentWorkflowStore + AgentWorkflowService integration verifying:
        // - 458,815-byte PNG exceeds 576 KiB encoded limit -> automatically uses chunked upload
        // - 47,159-byte PNG fits encoded limit -> keeps single-shot `.image` path
        // - Mid-stream chunk failure triggers `.cancel(id:)` + `.discardAttachments([id])` cleanup
        // - Omitting `--media-type` infers `video/mp4`, `text/markdown`, audio/video types via
        //   `AgentWorkflowEndpoint.attachmentMediaType(for:)`, honors explicit overrides, and
        //   rejects unknown extensions cleanly with 0 service calls.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r64-r65-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { _ in })
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 990, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let opsLog = LockArray<String>()
        let failSecondAppend = LockCounter()
        let appendSeen = LockCounter()

        func upload(params: [String: JSONValue]) async -> JSONRPCResponse {
            await withDependencies {
                $0[CLIFileReader.self] = .liveValue
            } operation: {
                await WorkflowOperatorCLIService.handle(
                    .init(id: "r64-65", method: "workflow.attachment.upload", params: params),
                    peer: operatorPeer,
                    authorizer: authorizer,
                    hostLabel: nil,
                    resolveHostID: { hostID },
                    perform: { command, operatorName in
                        switch command.operation {
                        case let .uploadAttachment(op):
                            switch op {
                            case .image: opsLog.append("image")
                            case .begin: opsLog.append("begin")
                            case .append:
                                opsLog.append("append")
                                appendSeen.increment()
                                if failSecondAppend.value > 0, appendSeen.value == 2 {
                                    throw AgentWorkflowError("Simulated chunk upload interruption")
                                }
                            case .finish: opsLog.append("finish")
                            case .cancel: opsLog.append("cancel")
                            }
                        case .discardAttachments:
                            opsLog.append("discard")
                        default:
                            break
                        }
                        return try await service.handle(command, operatorName: operatorName)
                    }
                )
            }
        }

        // 1. R64: Large PNG (458,815 bytes -> >600 KiB encoded) switches to chunked upload and succeeds
        var largePNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        largePNGBytes.append(Data(repeating: 0xAB, count: 458_815 - largePNGBytes.count))
        let largePNGURL = dir.appendingPathComponent("large.png")
        try largePNGBytes.write(to: largePNGURL)
        let largeSHA = SHA256.hash(data: largePNGBytes).map { String(format: "%02x", $0) }.joined()

        let largeResp = await upload(params: ["path": .string(largePNGURL.path)])
        #expect(largeResp.ok)
        let largeOps = opsLog.snapshot
        #expect(!largeOps.contains("image"))
        #expect(largeOps.first == "begin" && largeOps.last == "finish")
        #expect(largeOps.filter { $0 == "append" }.count == 8) // ceil(458,815 / 65,536) == 8
        let largeID = try #require(largeResp.result?["attachment_id"]?.stringValue)
        let storedLarge = try #require(await store.snapshot().attachments?.first { $0.id.uuidString == largeID })
        #expect(storedLarge.mediaType == "image/png" && storedLarge.byteCount == 458_815 && storedLarge.sha256 == largeSHA)
        let diskLarge = dir.appendingPathComponent("attachments").appendingPathComponent(largeID).appendingPathComponent("content.png")
        #expect(try Data(contentsOf: diskLarge) == largePNGBytes)

        // 2. R64: Small PNG (47,159 bytes -> fits 576 KiB encoded limit) keeps single-shot `.image` path
        let smallBefore = opsLog.snapshot.count
        var smallPNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        smallPNGBytes.append(Data(repeating: 0xCD, count: 47_159 - smallPNGBytes.count))
        let smallPNGURL = dir.appendingPathComponent("small.png")
        try smallPNGBytes.write(to: smallPNGURL)
        let smallSHA = SHA256.hash(data: smallPNGBytes).map { String(format: "%02x", $0) }.joined()

        let smallResp = await upload(params: ["path": .string(smallPNGURL.path)])
        #expect(smallResp.ok)
        let smallOps = Array(opsLog.snapshot.dropFirst(smallBefore))
        #expect(smallOps == ["image"])
        let smallID = try #require(smallResp.result?["attachment_id"]?.stringValue)
        let storedSmall = try #require(await store.snapshot().attachments?.first { $0.id.uuidString == smallID })
        #expect(storedSmall.mediaType == "image/png" && storedSmall.byteCount == 47_159 && storedSmall.sha256 == smallSHA)

        // 3. R64: Mid-stream chunk failure runs `.cancel` + `.discardAttachments` cleanup
        let countBeforeFail = try await store.snapshot().attachments?.count ?? 0
        let failOpsStart = opsLog.snapshot.count
        appendSeen.add(-appendSeen.value)
        failSecondAppend.increment()
        let failedResp = await upload(params: ["path": .string(largePNGURL.path)])
        #expect(!failedResp.ok)
        let failOps = Array(opsLog.snapshot.dropFirst(failOpsStart))
        #expect(failOps.contains("begin") && failOps.contains("cancel") && failOps.contains("discard"))
        #expect(!failOps.contains("finish"))
        let countAfterFail = try await store.snapshot().attachments?.count ?? 0
        #expect(countAfterFail == countBeforeFail)
        // Reset failure injection and verify store remains clean for subsequent uploads
        failSecondAppend.add(-1)

        // 4. R65: Omitted `--media-type` infers real MIME types via `AgentWorkflowEndpoint.attachmentMediaType(for:)`
        let mediaSamples: [(filename: String, expectedMediaType: String, expectedExt: String)] = [
            ("clip.mp4", "video/mp4", "mp4"),
            ("notes.md", "text/markdown", "txt"),
            ("voice.wav", "audio/wav", "wav"),
            ("audio.mp3", "audio/mpeg", "mp3"),
            ("memo.m4a", "audio/mp4", "m4a"),
            ("demo.mov", "video/quicktime", "mov"),
        ]
        for sample in mediaSamples {
            let payload = Data("sample-\(sample.filename)".utf8)
            let url = dir.appendingPathComponent(sample.filename)
            try payload.write(to: url)
            let resp = await upload(params: ["path": .string(url.path)])
            #expect(resp.ok)
            let id = try #require(resp.result?["attachment_id"]?.stringValue)
            let meta = try #require(await store.snapshot().attachments?.first { $0.id.uuidString == id })
            #expect(meta.mediaType == sample.expectedMediaType)
            let savedFile = dir.appendingPathComponent("attachments").appendingPathComponent(id).appendingPathComponent("content.\(sample.expectedExt)")
            #expect(FileManager.default.fileExists(atPath: savedFile.path))
        }

        // 5. R65: Explicit `--media-type` override still works
        let customURL = dir.appendingPathComponent("stream.dat")
        try Data("mp4-bytes".utf8).write(to: customURL)
        let explicitResp = await upload(params: ["path": .string(customURL.path), "media_type": .string("video/mp4")])
        #expect(explicitResp.ok)
        let explicitID = try #require(explicitResp.result?["attachment_id"]?.stringValue)
        let storedExplicit = try #require(await store.snapshot().attachments?.first { $0.id.uuidString == explicitID })
        #expect(storedExplicit.mediaType == "video/mp4")

        // 6. R65: Unknown extension with omitted `--media-type` fails cleanly with 0 service calls
        let opsBeforeUnknown = opsLog.snapshot.count
        let unknownURL = dir.appendingPathComponent("archive.bin")
        try Data([0x00, 0x01, 0x02]).write(to: unknownURL)
        let unknownResp = await upload(params: ["path": .string(unknownURL.path)])
        #expect(!unknownResp.ok)
        #expect(unknownResp.error?.message.contains("MP4") == true)
        #expect(opsLog.snapshot.count == opsBeforeUnknown)
    }

    // MARK: - Round 7 Regression Coverage (R66, R67)

    @Test
    @MainActor
    func workflowAttachmentUploadStreamsMultiMegabytePNGToStartAndEnforcesOneGiBLimit() async throws {
        // R66: Files > 2 MiB (e.g. a real 2–20 MiB PNG or >2 MiB WAV) stream directly in
        // 64 KiB chunks up to 1 GiB instead of failing under the 2 MiB text cap; the uploaded
        // large PNG passes real `AgentWorkflowAttachmentReader` validation on `workflow.start`,
        // >1 GiB fails before `.begin`, and mid-stream failures clean up with `.cancel` + `.discard`.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r66-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 88,
            processRuntimeID: "501:88:100:0",
            workspacePane: .init(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%8",
            conversationID: "conv-r66",
            displayName: "Vision",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["text/plain", "image/png"]),
            readiness: .ready
        )
        let instance = try #require(await store.reconcile([obs]).first)
        let service = AgentWorkflowService(store: store, scan: { _ in [obs] }, schedule: { _ in })
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 991, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        // Build a valid > 2 MiB PNG via CGImageDestination so AgentWorkflowAttachmentReader validates it.
        let width = 1_024
        let height = 820
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var rng: UInt64 = 0x123456789ABCDEF0
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[idx] = UInt8(truncatingIfNeeded: rng >> 56)
            pixels[idx + 1] = UInt8(truncatingIfNeeded: rng >> 48)
            pixels[idx + 2] = UInt8(truncatingIfNeeded: rng >> 40)
            pixels[idx + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ))
        let cgImage = try #require(context.makeImage())
        let pngBuf = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(pngBuf, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        let bigPNG = pngBuf as Data
        #expect(bigPNG.count > 2 * 1_024 * 1_024 && bigPNG.count < 20 * 1_024 * 1_024)
        let bigPNGURL = dir.appendingPathComponent("palette-3mb.png")
        try bigPNG.write(to: bigPNGURL)
        let bigPNGSHA = SHA256.hash(data: bigPNG).map { String(format: "%02x", $0) }.joined()

        let opsLog = LockArray<String>()
        let failAppendCount = LockCounter()
        let appendCounter = LockCounter()

        func call(
            _ method: String,
            _ params: [String: JSONValue],
            openStream: @escaping (String, Int) throws -> FilesCLIService.UploadStream = FilesCLIService.openRegularUploadStream
        ) async -> JSONRPCResponse {
            await WorkflowOperatorCLIService.handle(
                .init(id: "r66", method: method, params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    switch command.operation {
                    case let .uploadAttachment(op):
                        switch op {
                        case .image: opsLog.append("image")
                        case .begin: opsLog.append("begin")
                        case .append:
                            opsLog.append("append")
                            appendCounter.increment()
                            if failAppendCount.value > 0, appendCounter.value == 3 {
                                throw AgentWorkflowError("Simulated stream interruption")
                            }
                        case .finish: opsLog.append("finish")
                        case .cancel: opsLog.append("cancel")
                        }
                    case .discardAttachments:
                        opsLog.append("discard")
                    default:
                        break
                    }
                    return try await service.handle(command, operatorName: operatorName)
                },
                openAttachmentStream: openStream
            )
        }

        // 1. Upload valid >2 MiB PNG -> succeeds via chunked streaming and starts a real workflow run
        let uploadBigResp = await call("workflow.attachment.upload", ["path": .string(bigPNGURL.path)])
        #expect(uploadBigResp.ok)
        let bigOps = opsLog.snapshot
        #expect(!bigOps.contains("image"))
        #expect(bigOps.first == "begin" && bigOps.last == "finish")
        let bigID = try #require(uploadBigResp.result?["attachment_id"]?.stringValue)
        let bigUUID = try #require(UUID(uuidString: bigID))
        let storedBig = try #require(await store.snapshot().attachments?.first { $0.id == bigUUID })
        #expect(storedBig.mediaType == "image/png" && storedBig.byteCount == Int64(bigPNG.count) && storedBig.sha256 == bigPNGSHA)

        // Validate real workflow start with the >2 MiB PNG attachment (runs AgentWorkflowAttachmentReader)
        let node = AgentWorkflowNode(
            name: "Inspect",
            agentInstanceID: instance.id,
            input: .init(text: "Analyze image")
        )
        let def = AgentWorkflowDefinition(
            name: "Vision Check",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            initialInput: .init(text: "Check high-res screenshot")
        )
        let saved = try await call("workflow.save", ["definition": JSONValue(encoding: def)])
        #expect(saved.ok)
        let rev = try #require(saved.result?["definition"]?.objectValue?["revision"]?.intValue)
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        let started = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(bigID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(started.ok)
        let runID = try #require(started.result?["run"]?.objectValue?["summary"]?.objectValue?["id"]?.stringValue)
        let storedRun = try #require(await store.snapshot().runs.first { $0.id.uuidString == runID })
        #expect(storedRun.definition.initialInput.attachmentIDs == [bigUUID])
        #expect(storedRun.definition.initialInput.text == "Check high-res screenshot")

        // 2. 2 MiB + 4 bytes WAV crosses the old 2 MiB cap and succeeds via streaming chunks
        let wavBytes = Data(repeating: 0x11, count: 2 * 1_024 * 1_024 + 4)
        let wavURL = dir.appendingPathComponent("long.wav")
        try wavBytes.write(to: wavURL)
        let wavResp = await call("workflow.attachment.upload", ["path": .string(wavURL.path)])
        #expect(wavResp.ok)
        let wavID = try #require(wavResp.result?["attachment_id"]?.stringValue)
        let storedWav = try #require(await store.snapshot().attachments?.first { $0.id.uuidString == wavID })
        #expect(storedWav.mediaType == "audio/wav" && storedWav.byteCount == Int64(wavBytes.count))

        // 3. > 1 GiB boundary fails before `.begin` with 0 service calls
        let opsBeforeLimit = opsLog.snapshot.count
        let overLimitResp = await call(
            "workflow.attachment.upload",
            ["path": .string(bigPNGURL.path)],
            openStream: { _, maxBytes in
                #expect(maxBytes == FileBrowserLimits.maximumUploadBytes)
                throw FileBrowserError.message("File exceeds the upload limit (\(maxBytes) bytes).")
            }
        )
        #expect(!overLimitResp.ok && opsLog.snapshot.count == opsBeforeLimit)

        // 4. Mid-stream interruption on >2 MiB streaming path runs `.cancel` + `.discard` cleanly
        let countBeforeFail = try await store.snapshot().attachments?.count ?? 0
        let failOpsStart = opsLog.snapshot.count
        appendCounter.add(-appendCounter.value)
        failAppendCount.increment()
        let interruptedResp = await call("workflow.attachment.upload", ["path": .string(bigPNGURL.path)])
        #expect(!interruptedResp.ok)
        let failOps = Array(opsLog.snapshot.dropFirst(failOpsStart))
        #expect(failOps.contains("begin") && failOps.contains("cancel") && failOps.contains("discard"))
        #expect(!failOps.contains("finish"))
        let countAfterFail = try await store.snapshot().attachments?.count ?? 0
        #expect(countAfterFail == countBeforeFail)
    }

    @Test
    @MainActor
    func workflowStartAttachmentOnlyPreservesSavedTaskTextAcrossRetriesAndOverrides() async throws {
        // R67: Starting a workflow with `--attachment` only (no `--task` / `--task-file`) must
        // preserve the saved definition's `initialInput.text` (and preset attachments), keep
        // idempotent retries consistent, reject conflicting retries, and still honor explicit
        // `--task ""` or `--task "Override"` overrides.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r67-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)

        func makeObs(pid: Int32, pane: String, conv: String) -> AgentWorkflowObservation {
            AgentWorkflowObservation(
                pluginID: "codex",
                processID: pid,
                processRuntimeID: "501:\(pid):100:0",
                workspacePane: .init(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: pane,
                conversationID: conv,
                displayName: "Designer-\(pane)",
                workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["text/plain", "image/png"]),
                readiness: .ready
            )
        }

        let obs1 = makeObs(pid: 91, pane: "%11", conv: "c1")
        let obs2 = makeObs(pid: 92, pane: "%12", conv: "c2")
        let obs3 = makeObs(pid: 93, pane: "%13", conv: "c3")
        let obs4 = makeObs(pid: 94, pane: "%14", conv: "c4")
        let instances = try await store.reconcile([obs1, obs2, obs3, obs4])
        let service = AgentWorkflowService(store: store, scan: { _ in [obs1, obs2, obs3, obs4] }, schedule: { _ in })
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 992, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        func call(_ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
            await WorkflowOperatorCLIService.handle(
                .init(id: "r67", method: method, params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    try await service.handle(command, operatorName: operatorName)
                }
            )
        }

        // Upload preset attachment and two extra PNGs
        let presetFile = dir.appendingPathComponent("preset.txt")
        try Data("preset spec".utf8).write(to: presetFile)
        let pngAFile = dir.appendingPathComponent("a.png")
        try makeSolidPNG(width: 16, height: 16, r: 200, g: 50, b: 50).write(to: pngAFile)
        let pngBFile = dir.appendingPathComponent("b.png")
        try makeSolidPNG(width: 16, height: 16, r: 50, g: 200, b: 50).write(to: pngBFile)

        let presetID = try #require(await call("workflow.attachment.upload", ["path": .string(presetFile.path)]).result?["attachment_id"]?.stringValue)
        let pngAID = try #require(await call("workflow.attachment.upload", ["path": .string(pngAFile.path)]).result?["attachment_id"]?.stringValue)
        let pngBID = try #require(await call("workflow.attachment.upload", ["path": .string(pngBFile.path)]).result?["attachment_id"]?.stringValue)
        let presetUUID = try #require(UUID(uuidString: presetID))
        let pngAUUID = try #require(UUID(uuidString: pngAID))

        func saveDefinition(for inst: AgentWorkflowInstance, name: String) async throws -> (def: AgentWorkflowDefinition, rev: Int) {
            let node = AgentWorkflowNode(
                name: "Review",
                agentInstanceID: inst.id,
                input: .init(text: "Review the palette")
            )
            let def = AgentWorkflowDefinition(
                name: name,
                hostID: hostID,
                nodes: [node],
                edges: [],
                entryNodeID: node.id,
                initialInput: .init(text: "Check the color palette", attachmentIDs: [presetUUID])
            )
            let saved = try await call("workflow.save", ["definition": JSONValue(encoding: def)])
            #expect(saved.ok)
            let rev = try #require(saved.result?["definition"]?.objectValue?["revision"]?.intValue)
            return (def, rev)
        }

        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))

        // 1. Attachment-only start preserves saved task text + preset attachments and composes full prompt
        let (def1, rev1) = try await saveDefinition(for: instances[0], name: "Palette-AttachOnly")
        let reqID1 = UUID().uuidString
        let attachOnly = await call("workflow.start", [
            "id": .string(def1.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID1),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(pngAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(attachOnly.ok)
        let run1 = try #require(await store.snapshot().runs.first { $0.id.uuidString == reqID1 })
        #expect(run1.definition.initialInput.text == "Check the color palette")
        #expect(run1.definition.initialInput.attachmentIDs == [presetUUID, pngAUUID])
        let composed1 = try AgentWorkflowPrompt.compose(
            definition: run1.definition,
            node: #require(run1.definition.nodes.first),
            answers: [],
            invocationReference: "inv-1"
        )
        #expect(composed1.text.contains("Initial task:\nCheck the color palette"))
        #expect(composed1.attachmentIDs == [presetUUID, pngAUUID])

        // 2. Idempotent retry with same request_id + same attachment_ids succeeds and returns frozen run
        let retrySame = await call("workflow.start", [
            "id": .string(def1.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID1),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(pngAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(retrySame.ok)

        // 3. Conflicting retry with same request_id + DIFFERENT attachment_ids is rejected
        let retryDifferent = await call("workflow.start", [
            "id": .string(def1.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID1),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(pngBID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!retryDifferent.ok)

        // 4. No overrides preserves saved task text + preset attachment
        let (def2, rev2) = try await saveDefinition(for: instances[1], name: "Palette-Default")
        let reqID2 = UUID().uuidString
        let noOverrides = await call("workflow.start", [
            "id": .string(def2.id.uuidString),
            "revision": .int(rev2),
            "request_id": .string(reqID2),
            "expires_at": .string(expires),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(noOverrides.ok)
        let run2 = try #require(await store.snapshot().runs.first { $0.id.uuidString == reqID2 })
        #expect(run2.definition.initialInput.text == "Check the color palette")
        #expect(run2.definition.initialInput.attachmentIDs == [presetUUID])

        // 5. Explicit `--task ""` + `--attachment` clears task text while carrying attachment
        let (def3, rev3) = try await saveDefinition(for: instances[2], name: "Palette-ExplicitEmpty")
        let reqID3 = UUID().uuidString
        let explicitEmpty = await call("workflow.start", [
            "id": .string(def3.id.uuidString),
            "revision": .int(rev3),
            "request_id": .string(reqID3),
            "expires_at": .string(expires),
            "initial_input": .object(["text": .string(""), "attachmentIDs": .array([.string(pngAID)])]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(explicitEmpty.ok)
        let run3 = try #require(await store.snapshot().runs.first { $0.id.uuidString == reqID3 })
        #expect(run3.definition.initialInput.text.isEmpty)
        #expect(run3.definition.initialInput.attachmentIDs == [pngAUUID])

        // 6. Explicit `--task "Custom override"` + `--attachment` uses override text + attachment
        let (def4, rev4) = try await saveDefinition(for: instances[3], name: "Palette-Override")
        let reqID4 = UUID().uuidString
        let explicitOverride = await call("workflow.start", [
            "id": .string(def4.id.uuidString),
            "revision": .int(rev4),
            "request_id": .string(reqID4),
            "expires_at": .string(expires),
            "initial_input": .object(["text": .string("Focus on contrast only"), "attachmentIDs": .array([.string(pngAID)])]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(explicitOverride.ok)
        let run4 = try #require(await store.snapshot().runs.first { $0.id.uuidString == reqID4 })
        #expect(run4.definition.initialInput.text == "Focus on contrast only")
        #expect(run4.definition.initialInput.attachmentIDs == [pngAUUID])

        // 7. Stale revision with attachment-only start and fresh request_id fails cleanly
        let staleStart = await call("workflow.start", [
            "id": .string(def4.id.uuidString),
            "revision": .int(rev4 + 99),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(pngAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!staleStart.ok)
    }

    // MARK: - Round 8 Regression Coverage (R68, R69, R70)

    @Test
    @MainActor
    func uploadRejectsEqualLengthInPlaceOverwriteDuringStreaming() async throws {
        // R68: Both `workflow.attachment.upload` and `files.upload` must detect equal-length
        // in-place mutations via fstat (size + mtime + ctime) before reading subsequent chunks
        // and before `.finish`, cancelling/discarding partial transfers instead of committing
        // mixed old/new bytes.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r68-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let service = AgentWorkflowService(store: store, scan: { _ in [] }, schedule: { _ in })
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 993, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        let size256K = 256 * 1_024
        let v1 = Data(repeating: UInt8(ascii: "A"), count: size256K)
        let v2 = Data(repeating: UInt8(ascii: "B"), count: size256K)
        let mdURL = dir.appendingPathComponent("notes.md")
        try v1.write(to: mdURL)

        let wfOps = LockArray<String>()
        let wfAppends = LockCounter()
        let mutateOnFirstAppend = LockCounter()
        mutateOnFirstAppend.increment()

        func uploadAttachment(_ path: String) async -> JSONRPCResponse {
            await WorkflowOperatorCLIService.handle(
                .init(id: "r68-wf", method: "workflow.attachment.upload", params: ["path": .string(path)]),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    switch command.operation {
                    case .uploadAttachment(.begin): wfOps.append("begin")
                    case .uploadAttachment(.append): wfOps.append("append")
                    case .uploadAttachment(.finish): wfOps.append("finish")
                    case .uploadAttachment(.cancel): wfOps.append("cancel")
                    case .discardAttachments: wfOps.append("discard")
                    default: break
                    }
                    let resp = try await service.handle(command, operatorName: operatorName)
                    if case .uploadAttachment(.append) = command.operation {
                        wfAppends.increment()
                        if mutateOnFirstAppend.value == 1, wfAppends.value == 1 {
                            // Pause slightly so APFS mtime/ctime strictly advances, then overwrite in place with identical byte length.
                            try await Task.sleep(for: .milliseconds(15))
                            let writer = try FileHandle(forWritingTo: mdURL)
                            defer { try? writer.close() }
                            try writer.seek(toOffset: 0)
                            try writer.write(contentsOf: v2)
                            try writer.synchronize()
                        }
                    }
                    return resp
                }
            )
        }

        // 1. Equal-length in-place overwrite mid-upload aborts workflow.attachment.upload cleanly
        let mutatedWFResp = await uploadAttachment(mdURL.path)
        #expect(!mutatedWFResp.ok)
        let mutatedOps = wfOps.snapshot
        #expect(mutatedOps.contains("begin") && mutatedOps.contains("append") && mutatedOps.contains("cancel") && mutatedOps.contains("discard"))
        #expect(!mutatedOps.contains("finish"))
        #expect(try (await store.snapshot().attachments ?? []).isEmpty)

        // 2. Unmodified control upload succeeds with exact byte count & SHA-256
        mutateOnFirstAppend.add(-1)
        let controlURL = dir.appendingPathComponent("stable.md")
        try v2.write(to: controlURL)
        let expectedV2SHA = SHA256.hash(data: v2).map { String(format: "%02x", $0) }.joined()
        let okWFResp = await uploadAttachment(controlURL.path)
        #expect(okWFResp.ok)
        let committedID = try #require(okWFResp.result?["attachment_id"]?.stringValue)
        let committed = try #require(await store.snapshot().attachments?.first { $0.id.uuidString == committedID })
        #expect(committed.byteCount == Int64(v2.count) && committed.sha256 == expectedV2SHA)

        // 3. `files.upload` also rejects equal-length in-place overwrite during multi-chunk streaming
        let size640K = 640 * 1_024
        let f1 = Data(repeating: UInt8(ascii: "X"), count: size640K)
        let f2 = Data(repeating: UInt8(ascii: "Y"), count: size640K)
        let binURL = dir.appendingPathComponent("payload.bin")
        try f1.write(to: binURL)

        let fileOps = LockArray<String>()
        let fileAppends = LockCounter()
        await #expect(throws: FileBrowserError.self) {
            _ = try await FilesCLIService.streamUpload(
                params: ["local_file": .string(binURL.path), "to": .string("/dst")],
                inspectDestination: {
                    .existing(FileBrowserEntry(path: $0, name: "dst", kind: .directory, size: 0, revision: "r1"))
                },
                sendUpload: { op in
                    switch op {
                    case .begin:
                        fileOps.append("begin")
                        return .uploaded(offset: 0, path: "")
                    case let .append(_, offset, data):
                        fileOps.append("append")
                        fileAppends.increment()
                        if fileAppends.value == 1 {
                            try await Task.sleep(for: .milliseconds(15))
                            let writer = try FileHandle(forWritingTo: binURL)
                            defer { try? writer.close() }
                            try writer.seek(toOffset: 0)
                            try writer.write(contentsOf: f2)
                            try writer.synchronize()
                        }
                        return .uploaded(offset: offset + data.count, path: "")
                    case .finish:
                        fileOps.append("finish")
                        return .uploaded(offset: size640K, path: "/dst/payload.bin")
                    case .cancel:
                        fileOps.append("cancel")
                        return .uploaded(offset: 0, path: "")
                    }
                }
            )
        }
        let recordedFileOps = fileOps.snapshot
        #expect(recordedFileOps.contains("begin") && recordedFileOps.contains("append") && recordedFileOps.contains("cancel"))
        #expect(!recordedFileOps.contains("finish"))

        // 4. Unmodified `files.upload` control succeeds with matching SHA-256
        let stableBinURL = dir.appendingPathComponent("stable.bin")
        try f2.write(to: stableBinURL)
        let expectedF2SHA = SHA256.hash(data: f2).map { String(format: "%02x", $0) }.joined()
        var finishedSHA: String?
        let okFileResp = try await FilesCLIService.streamUpload(
            params: ["local_file": .string(stableBinURL.path), "to": .string("/dst")],
            inspectDestination: {
                .existing(FileBrowserEntry(path: $0, name: "dst", kind: .directory, size: 0, revision: "r1"))
            },
            sendUpload: { op in
                switch op {
                case .begin: return .uploaded(offset: 0, path: "")
                case let .append(_, offset, data): return .uploaded(offset: offset + data.count, path: "")
                case let .finish(_, sha):
                    finishedSHA = sha
                    return .uploaded(offset: size640K, path: "/dst/stable.bin")
                case .cancel: return .uploaded(offset: 0, path: "")
                }
            }
        )
        #expect(finishedSHA == expectedF2SHA)
        if case let .uploaded(offset, path) = okFileResp {
            #expect(offset == size640K && path == "/dst/stable.bin")
        } else {
            Issue.record("Expected .uploaded response for stable files.upload control")
        }
    }

    @Test
    @MainActor
    func workflowStartAttachmentOnlyRetriesIdempotentlyAfterDefinitionUpdateAndDeletion() async throws {
        // R69: When a workflow definition with preset attachments `[P]` is started with
        // `--attachment A` only, the Host atomically merges `[P, A]` and records `[A]` on
        // `requestID`. Subsequent retries with `[A]` stay idempotent even after the definition
        // is updated to a new revision or deleted completely, while retries with `[B]`, `[P]`,
        // `[A, B]`, or no attachments are rejected.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r69-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hostID = UUID()
        let store = AgentWorkflowStore(fileURL: dir.appendingPathComponent("ledger.json"), hostID: hostID)
        let obs = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 95,
            processRuntimeID: "501:95:100:0",
            workspacePane: .init(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%15",
            conversationID: "c-r69",
            displayName: "Designer-R69",
            workingDirectory: dir.path,
            capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["text/plain", "image/png"]),
            readiness: .ready
        )
        let instances = try await store.reconcile([obs])
        let instance = try #require(instances.first)
        let service = AgentWorkflowService(store: store, scan: { _ in [obs] }, schedule: { _ in })
        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 994, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        func call(_ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
            await WorkflowOperatorCLIService.handle(
                .init(id: "r69", method: method, params: params),
                peer: operatorPeer,
                authorizer: authorizer,
                hostLabel: nil,
                resolveHostID: { hostID },
                perform: { command, operatorName in
                    try await service.handle(command, operatorName: operatorName)
                },
                supportsStartAttachmentMerge: true
            )
        }

        let presetURL = dir.appendingPathComponent("preset.txt")
        try Data("preset spec".utf8).write(to: presetURL)
        let extraAURL = dir.appendingPathComponent("a.png")
        try makeSolidPNG(width: 16, height: 16, r: 220, g: 40, b: 40).write(to: extraAURL)
        let extraBURL = dir.appendingPathComponent("b.png")
        try makeSolidPNG(width: 16, height: 16, r: 40, g: 40, b: 220).write(to: extraBURL)

        let presetID = try #require(await call("workflow.attachment.upload", ["path": .string(presetURL.path)]).result?["attachment_id"]?.stringValue)
        let extraAID = try #require(await call("workflow.attachment.upload", ["path": .string(extraAURL.path)]).result?["attachment_id"]?.stringValue)
        let extraBID = try #require(await call("workflow.attachment.upload", ["path": .string(extraBURL.path)]).result?["attachment_id"]?.stringValue)
        let presetUUID = try #require(UUID(uuidString: presetID))
        let extraAUUID = try #require(UUID(uuidString: extraAID))
        let extraBUUID = try #require(UUID(uuidString: extraBID))

        let node = AgentWorkflowNode(name: "Review", agentInstanceID: instance.id, input: .init(text: "Review"))
        var def = AgentWorkflowDefinition(
            name: "Palette-R69",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            initialInput: .init(text: "Check palette", attachmentIDs: [presetUUID])
        )
        let saved1 = try await call("workflow.save", ["definition": JSONValue(encoding: def)])
        #expect(saved1.ok)
        let rev1 = try #require(saved1.result?["definition"]?.objectValue?["revision"]?.intValue)

        let reqID = UUID()
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        let started = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(extraAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(started.ok)
        let initialRun = try #require(await store.snapshot().runs.first { $0.id == reqID })
        #expect(initialRun.definition.initialInput == .init(text: "Check palette", attachmentIDs: [presetUUID, extraAUUID]))
        #expect(try await store.snapshot().startAppendedAttachmentIDs?[reqID] == [extraAUUID])

        // Update definition to rev 2 with different text and preset attachment
        def.initialInput = .init(text: "Updated palette v2", attachmentIDs: [extraBUUID])
        let saved2 = try await call("workflow.save", ["definition": JSONValue(encoding: def), "revision": .int(rev1)])
        #expect(saved2.ok)
        let rev2 = try #require(saved2.result?["definition"]?.objectValue?["revision"]?.intValue)
        #expect(rev2 > rev1)

        // Subcase A: After definition update, retry with [A] succeeds; [B], [P], [A, B], or omitted attachments fail
        let retryAfterUpdateOK = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(extraAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(retryAfterUpdateOK.ok)
        #expect(retryAfterUpdateOK.result?["run"]?.objectValue?["summary"]?.objectValue?["id"]?.stringValue == reqID.uuidString)

        for conflicting in [[extraBID], [presetID], [extraAID, extraBID]] {
            let rejected = await call("workflow.start", [
                "id": .string(def.id.uuidString),
                "revision": .int(rev1),
                "request_id": .string(reqID.uuidString),
                "expires_at": .string(expires),
                "attachment_ids": .array(conflicting.map(JSONValue.string)),
                "room_id": .string("00000000-0000-0000-0000-000000000001"),
            ])
            #expect(!rejected.ok)
        }
        let droppedAttachments = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID.uuidString),
            "expires_at": .string(expires),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!droppedAttachments.ok)

        // Subcase B: After definition deletion, retry with [A] still succeeds; [B] and omitted fail
        let deletedDef = await call("workflow.delete", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev2),
        ])
        #expect(deletedDef.ok)
        let retryAfterDeleteOK = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(extraAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(retryAfterDeleteOK.ok)
        let retryAfterDeleteConflict = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(reqID.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(extraBID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!retryAfterDeleteConflict.ok)

        // Subcase C: Fresh request_id against stale rev 1 fails cleanly
        let staleFresh = await call("workflow.start", [
            "id": .string(def.id.uuidString),
            "revision": .int(rev1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(extraAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!staleFresh.ok)

        // Subcase D: Deleting the finished run cleans up startAppendedAttachmentIDs
        let currentRunRev = try #require(await store.snapshot().runs.first { $0.id == reqID }?.revision)
        let ended = await call("workflow.end", ["id": .string(reqID.uuidString), "revision": .int(currentRunRev)])
        #expect(ended.ok)
        let endedRunRev = try #require(await store.snapshot().runs.first { $0.id == reqID }?.revision)
        let deletedRun = await call("workflow.delete_run", ["id": .string(reqID.uuidString), "revision": .int(endedRunRev)])
        #expect(deletedRun.ok)
        #expect(try await store.snapshot().startAppendedAttachmentIDs?[reqID] == nil)
    }

    @Test
    @MainActor
    func workflowStartRemoteCapabilityGateRejectsUnsupportedLegacyStartExtensionsAndPreservesCompatibleCalls() async throws {
        // R69 + R70 + R71:
        // - Baseline v13 remote Hosts (missing `supportsWorkflowStartAttachmentMerge` /
        //   `supportsWorkflowStartNotify`) must reject both attachment-only merge starts
        //   and `--notify` overrides BEFORE sending any RPC (`unsupported_on_remote_host`,
        //   0 runs created), while preserving compatible standard starts and explicit
        //   `--task ... --attachment` starts.
        // - Updated remote Hosts advertising both capabilities (verified across JSON
        //   round-trip and `SessionStateMessage.withPairId`) apply both `notify: true` and
        //   preset+appended attachment merge atomically and keep retries idempotent across
        //   definition updates and deletions.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r69-r71-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeObs(pid: Int32, pane: String, conv: String) -> AgentWorkflowObservation {
            AgentWorkflowObservation(
                pluginID: "codex",
                processID: pid,
                processRuntimeID: "501:\(pid):100:0",
                workspacePane: .init(serverID: "100:1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: pane,
                conversationID: conv,
                displayName: "Designer-\(pane)",
                workingDirectory: dir.path,
                capabilities: .init(maximumInputBytes: 100_000, mediaTypes: ["text/plain", "image/png"]),
                readiness: .ready
            )
        }

        let operatorPeer = try #require(makePeer(chain: [
            .init(processID: 995, parentProcessID: 1, userID: 501, startSeconds: 10, startMicroseconds: 0),
        ]))
        let authorizer = CLICallerAuthorizer(isOperatorCLIEnabled: { true }, managedAgents: { .init(agents: []) })

        func makeHostFixture(
            name: String,
            pairID: String,
            supportsMerge: Bool?,
            supportsNotify: Bool?,
            simulateBaselineV13Decoder: Bool
        ) async throws -> (
            hostID: UUID,
            store: AgentWorkflowStore,
            instances: [AgentWorkflowInstance],
            rpcCount: LockCounter,
            call: @MainActor (String, [String: JSONValue]) async -> JSONRPCResponse
        ) {
            let hostID = UUID()
            let subDir = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            let store = AgentWorkflowStore(fileURL: subDir.appendingPathComponent("ledger.json"), hostID: hostID)
            let obs1 = makeObs(pid: 101, pane: "%21", conv: "\(name)-c1")
            let obs2 = makeObs(pid: 102, pane: "%22", conv: "\(name)-c2")
            let obs3 = makeObs(pid: 103, pane: "%23", conv: "\(name)-c3")
            let instances = try await store.reconcile([obs1, obs2, obs3])
            let service = AgentWorkflowService(store: store, scan: { _ in [obs1, obs2, obs3] }, schedule: { _ in })

            let rawState = SessionStateMessage(
                pairId: "origin-\(pairID)",
                paneStates: [:],
                agentWorkflowVersion: AgentWorkflowWire.version,
                workspaceIdentity: .init(hostID: hostID, serverID: "100:1"),
                supportsWorkflowStartAttachmentMerge: supportsMerge,
                supportsWorkflowStartNotify: supportsNotify,
                roomWorkflowProtocolVersion: simulateBaselineV13Decoder ? nil : AgentWorkflowWire.roomWorkflowVersion,
                supportsWorkflowEnhancements: simulateBaselineV13Decoder ? nil : true,
                supportsRequiredStartRoomID: simulateBaselineV13Decoder ? nil : true
            )
            // Verify wire Codable round-trip + withPairId preserves capability flags accurately.
            let decodedState = try JSONDecoder().decode(
                SessionStateMessage.self,
                from: JSONEncoder().encode(rawState)
            ).withPairId(pairID)
            #expect(decodedState.supportsWorkflowStartAttachmentMerge == supportsMerge)
            #expect(decodedState.supportsWorkflowStartNotify == supportsNotify)

            let rpcCount = LockCounter()
            let transport = CLIRemoteHostBridge.Transport(
                pairID: pairID,
                hostName: name,
                state: decodedState,
                hasReceivedState: { true },
                rooms: { [] },
                roomNamed: { _ in nil },
                windows: { [] },
                panes: { [] },
                paneState: { _ in nil },
                projects: { [] },
                sendCommand: { commandType, _, _ in
                    rpcCount.increment()
                    guard case let .manageAgentWorkflows(wireCommand) = commandType else {
                        throw CLIRemoteHostBridge.BridgeError(code: "remote_host_error", message: "Unexpected command type")
                    }
                    let encoded = try JSONEncoder().encode(wireCommand)
                    var received = try JSONDecoder().decode(ManageAgentWorkflows.self, from: encoded)
                    if
                        simulateBaselineV13Decoder,
                        case let .start(defID, rev, reqID, exp, input, bindings, _, _, _, _, _, _, _) = received.operation {
                        // Baseline v13 decoder has no `notifyOnAgentCompletion` or `additionalAttachmentIDs`.
                        received = ManageAgentWorkflows(
                            .start(
                                definitionID: defID,
                                expectedRevision: rev,
                                requestID: reqID,
                                authorizationExpiresAt: exp,
                                initialInput: input,
                                roleBindings: bindings,
                                notifyOnAgentCompletion: nil,
                                additionalAttachmentIDs: nil,
                                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
                            ),
                            expectedHostID: received.expectedHostID,
                            version: received.version
                        )
                    }
                    let wf = try await service.handle(received, operatorName: "CLI")
                    return CommandResponseMessage(commandId: UUID(), success: true, agentWorkflow: wf)
                },
                submitAgentResponse: { _, _, _, _ in false },
                revealRemotePane: { _ in }
            )

            let call: @MainActor (String, [String: JSONValue]) async -> JSONRPCResponse = { method, params in
                await CLIRemoteHostBridge.handle(
                    .init(id: "\(name)-\(method)", method: method, params: params),
                    transport: transport,
                    peer: operatorPeer,
                    authorizer: authorizer
                )
            }
            return (hostID, store, instances, rpcCount, call)
        }

        let presetURL = dir.appendingPathComponent("preset.txt")
        try Data("preset spec".utf8).write(to: presetURL)
        let extraAURL = dir.appendingPathComponent("a.png")
        try makeSolidPNG(width: 16, height: 16, r: 220, g: 40, b: 40).write(to: extraAURL)
        let extraBURL = dir.appendingPathComponent("b.png")
        try makeSolidPNG(width: 16, height: 16, r: 40, g: 220, b: 40).write(to: extraBURL)
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))

        // MARK: Scenario 1 — Baseline v13 remote Host (no start-extension capability flags)

        let legacy = try await makeHostFixture(
            name: "legacy-v13",
            pairID: "pair-legacy",
            supportsMerge: nil,
            supportsNotify: nil,
            simulateBaselineV13Decoder: true
        )
        let legacyPresetID = try #require(await legacy.call("workflow.attachment.upload", ["path": .string(presetURL.path)]).result?["attachment_id"]?.stringValue)
        let legacyAID = try #require(await legacy.call("workflow.attachment.upload", ["path": .string(extraAURL.path)]).result?["attachment_id"]?.stringValue)
        let legacyPresetUUID = try #require(UUID(uuidString: legacyPresetID))
        let legacyAUUID = try #require(UUID(uuidString: legacyAID))

        let legacyNode1 = AgentWorkflowNode(name: "Review", agentInstanceID: legacy.instances[0].id, input: .init(text: "Review"))
        let legacyDefPreset = AgentWorkflowDefinition(
            name: "Legacy-WithPreset",
            hostID: legacy.hostID,
            nodes: [legacyNode1],
            edges: [],
            entryNodeID: legacyNode1.id,
            initialInput: .init(text: "Check palette", attachmentIDs: [legacyPresetUUID])
        )
        let legacySaved1 = try await legacy.call("workflow.save", ["definition": JSONValue(encoding: legacyDefPreset)])
        #expect(legacySaved1.ok)
        let legacyRev1 = try #require(legacySaved1.result?["definition"]?.objectValue?["revision"]?.intValue)

        let legacyNode2 = AgentWorkflowNode(name: "Inspect", agentInstanceID: legacy.instances[1].id, input: .init(text: "Inspect"))
        let legacyDefPlain = AgentWorkflowDefinition(
            name: "Legacy-NoPreset",
            hostID: legacy.hostID,
            nodes: [legacyNode2],
            edges: [],
            entryNodeID: legacyNode2.id,
            initialInput: .init(text: "Plain task", attachmentIDs: [])
        )
        let legacySaved2 = try await legacy.call("workflow.save", ["definition": JSONValue(encoding: legacyDefPlain)])
        #expect(legacySaved2.ok)
        let legacyRev2 = try #require(legacySaved2.result?["definition"]?.objectValue?["revision"]?.intValue)

        // 1a. Attachment-only start (with preset [P]) fails closed with 0 RPCs & 0 runs (R69)
        let rpcsBeforeAttachPreset = legacy.rpcCount.value
        let legacyAttachPreset = await legacy.call("workflow.start", [
            "id": .string(legacyDefPreset.id.uuidString),
            "revision": .int(legacyRev1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(legacyAID)]),
        ])
        #expect(!legacyAttachPreset.ok)
        #expect(legacyAttachPreset.error?.code == "unsupported_on_remote_host")
        #expect(legacy.rpcCount.value == rpcsBeforeAttachPreset)
        #expect(try await legacy.store.snapshot().runs.isEmpty)

        // 1b. Attachment-only start (without preset) also fails closed with 0 RPCs & 0 runs (R69/R70)
        let rpcsBeforeAttachPlain = legacy.rpcCount.value
        let legacyAttachPlain = await legacy.call("workflow.start", [
            "id": .string(legacyDefPlain.id.uuidString),
            "revision": .int(legacyRev2),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(legacyAID)]),
        ])
        #expect(!legacyAttachPlain.ok)
        #expect(legacyAttachPlain.error?.code == "unsupported_on_remote_host")
        #expect(legacy.rpcCount.value == rpcsBeforeAttachPlain)
        #expect(try await legacy.store.snapshot().runs.isEmpty)

        // 1c. `--notify` (true or false) fails closed BEFORE `.start` with 0 RPCs & 0 runs (R71)
        for notifyVal in [true, false] {
            let rpcsBeforeNotify = legacy.rpcCount.value
            let legacyNotify = await legacy.call("workflow.start", [
                "id": .string(legacyDefPreset.id.uuidString),
                "revision": .int(legacyRev1),
                "request_id": .string(UUID().uuidString),
                "expires_at": .string(expires),
                "notify": .bool(notifyVal),
            ])
            #expect(!legacyNotify.ok)
            #expect(legacyNotify.error?.code == "unsupported_on_remote_host")
            #expect(legacy.rpcCount.value == rpcsBeforeNotify)
            #expect(try await legacy.store.snapshot().runs.isEmpty)
        }

        // 1d. Under D1, a new workflow start on a baseline v13 Host lacking Room support fails closed:
        // omitting `room_id` fails with `invalid_params` (0 runs), and passing `room_id` fails with
        // `unsupported_on_remote_host` (0 RPCs).
        let legacyStdReq = UUID()
        let legacyStdResp = await legacy.call("workflow.start", [
            "id": .string(legacyDefPreset.id.uuidString),
            "revision": .int(legacyRev1),
            "request_id": .string(legacyStdReq.uuidString),
            "expires_at": .string(expires),
        ])
        #expect(!legacyStdResp.ok)
        #expect(legacyStdResp.error?.code == "invalid_params")
        #expect(try await legacy.store.snapshot().runs.isEmpty)

        let rpcsBeforeLegacyRoom = legacy.rpcCount.value
        let legacyWithRoomResp = await legacy.call("workflow.start", [
            "id": .string(legacyDefPreset.id.uuidString),
            "revision": .int(legacyRev1),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!legacyWithRoomResp.ok)
        #expect(legacyWithRoomResp.error?.code == "unsupported_on_remote_host")
        #expect(legacy.rpcCount.value == rpcsBeforeLegacyRoom)
        #expect(try await legacy.store.snapshot().runs.isEmpty)

        // 1e. Round 5 #3: On baseline v13 Host lacking `supportsRequiredStartRoomID`, omitted `room_id`
        // fails closed with `invalid_params` and 0 RPCs even for an existing `request_id` (cannot verify
        // full start-request idempotency safely without risking Room-less creation).
        let legacyExplicitReq = UUID()
        _ = try await legacy.store.start(
            definitionID: legacyDefPlain.id,
            expectedRevision: legacyRev2,
            requestID: legacyExplicitReq,
            now: Date(),
            authorizationExpiresAt: Date().addingTimeInterval(3_600),
            initialInput: .init(text: "Explicit override", attachmentIDs: [legacyAUUID]),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        let rpcsBeforeLegacyReplay = legacy.rpcCount.value
        let legacyExplicitResp = await legacy.call("workflow.start", [
            "id": .string(legacyDefPlain.id.uuidString),
            "revision": .int(legacyRev2),
            "request_id": .string(legacyExplicitReq.uuidString),
            "expires_at": .string(expires),
            "initial_input": .object(["text": .string("Explicit override"), "attachmentIDs": .array([.string(legacyAID)])]),
        ])
        #expect(!legacyExplicitResp.ok)
        #expect(legacyExplicitResp.error?.code == "invalid_params")
        #expect(legacy.rpcCount.value == rpcsBeforeLegacyReplay)

        // MARK: Scenario 2 — Updated remote Host (both capability flags advertised)

        let updated = try await makeHostFixture(
            name: "updated-v13",
            pairID: "pair-updated",
            supportsMerge: true,
            supportsNotify: true,
            simulateBaselineV13Decoder: false
        )
        let updPresetID = try #require(await updated.call("workflow.attachment.upload", ["path": .string(presetURL.path)]).result?["attachment_id"]?.stringValue)
        let updAID = try #require(await updated.call("workflow.attachment.upload", ["path": .string(extraAURL.path)]).result?["attachment_id"]?.stringValue)
        let updBID = try #require(await updated.call("workflow.attachment.upload", ["path": .string(extraBURL.path)]).result?["attachment_id"]?.stringValue)
        let updPresetUUID = try #require(UUID(uuidString: updPresetID))
        let updAUUID = try #require(UUID(uuidString: updAID))
        let updBUUID = try #require(UUID(uuidString: updBID))

        let updNode = AgentWorkflowNode(name: "Review", agentInstanceID: updated.instances[0].id, input: .init(text: "Review"))
        var updDef = AgentWorkflowDefinition(
            name: "Updated-WithPreset",
            hostID: updated.hostID,
            nodes: [updNode],
            edges: [],
            entryNodeID: updNode.id,
            initialInput: .init(text: "Check palette", attachmentIDs: [updPresetUUID])
        )
        let updSaved1 = try await updated.call("workflow.save", ["definition": JSONValue(encoding: updDef)])
        #expect(updSaved1.ok)
        let updRev1 = try #require(updSaved1.result?["definition"]?.objectValue?["revision"]?.intValue)

        let updReq = UUID()
        let updStarted = await updated.call("workflow.start", [
            "id": .string(updDef.id.uuidString),
            "revision": .int(updRev1),
            "request_id": .string(updReq.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(updAID)]),
            "notify": .bool(true),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(updStarted.ok)
        let updRun = try #require(await updated.store.snapshot().runs.first { $0.id == updReq })
        #expect(updRun.definition.initialInput == .init(text: "Check palette", attachmentIDs: [updPresetUUID, updAUUID]))
        #expect(updRun.definition.notifyOnAgentCompletion == true)

        // Update definition to rev 2 and delete it; retry with same [A] + notify: true stays idempotent
        updDef.initialInput = .init(text: "Updated v2", attachmentIDs: [updBUUID])
        let updSaved2 = try await updated.call("workflow.save", ["definition": JSONValue(encoding: updDef), "revision": .int(updRev1)])
        #expect(updSaved2.ok)
        let updRev2 = try #require(updSaved2.result?["definition"]?.objectValue?["revision"]?.intValue)
        let updRetryAfterEdit = await updated.call("workflow.start", [
            "id": .string(updDef.id.uuidString),
            "revision": .int(updRev1),
            "request_id": .string(updReq.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(updAID)]),
            "notify": .bool(true),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(updRetryAfterEdit.ok)

        let updDeleted = await updated.call("workflow.delete", ["id": .string(updDef.id.uuidString), "revision": .int(updRev2)])
        #expect(updDeleted.ok)
        let updRetryAfterDelete = await updated.call("workflow.start", [
            "id": .string(updDef.id.uuidString),
            "revision": .int(updRev1),
            "request_id": .string(updReq.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(updAID)]),
            "notify": .bool(true),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(updRetryAfterDelete.ok)

        // Conflicting retries (different attachment, dropped attachment, or flipped notify) are rejected
        let updConflictB = await updated.call("workflow.start", [
            "id": .string(updDef.id.uuidString),
            "revision": .int(updRev1),
            "request_id": .string(updReq.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(updBID)]),
            "notify": .bool(true),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!updConflictB.ok)
        let updConflictNotify = await updated.call("workflow.start", [
            "id": .string(updDef.id.uuidString),
            "revision": .int(updRev1),
            "request_id": .string(updReq.uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(updAID)]),
            "notify": .bool(false),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!updConflictNotify.ok)
        #expect(try await updated.store.snapshot().runs.count == 1)

        // MARK: Scenario 3 — Independent capability check (merge supported, notify unsupported)

        let partial = try await makeHostFixture(
            name: "partial-v13",
            pairID: "pair-partial",
            supportsMerge: true,
            supportsNotify: nil,
            simulateBaselineV13Decoder: false
        )
        let partialAID = try #require(await partial.call("workflow.attachment.upload", ["path": .string(extraAURL.path)]).result?["attachment_id"]?.stringValue)
        let partialNode = AgentWorkflowNode(name: "Review", agentInstanceID: partial.instances[0].id, input: .init(text: "Review"))
        let partialDef = AgentWorkflowDefinition(
            name: "Partial-Host",
            hostID: partial.hostID,
            nodes: [partialNode],
            edges: [],
            entryNodeID: partialNode.id,
            initialInput: .init(text: "Check palette", attachmentIDs: [])
        )
        let partialSaved = try await partial.call("workflow.save", ["definition": JSONValue(encoding: partialDef)])
        #expect(partialSaved.ok)
        let partialRev = try #require(partialSaved.result?["definition"]?.objectValue?["revision"]?.intValue)

        let partialRPCs = partial.rpcCount.value
        let partialNotifyRejected = await partial.call("workflow.start", [
            "id": .string(partialDef.id.uuidString),
            "revision": .int(partialRev),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(partialAID)]),
            "notify": .bool(true),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(!partialNotifyRejected.ok)
        #expect(partialNotifyRejected.error?.code == "unsupported_on_remote_host")
        #expect(partial.rpcCount.value == partialRPCs)

        let partialAttachOnlyOK = await partial.call("workflow.start", [
            "id": .string(partialDef.id.uuidString),
            "revision": .int(partialRev),
            "request_id": .string(UUID().uuidString),
            "expires_at": .string(expires),
            "attachment_ids": .array([.string(partialAID)]),
            "room_id": .string("00000000-0000-0000-0000-000000000001"),
        ])
        #expect(partialAttachOnlyOK.ok)
    }

    // MARK: - Helpers

    private func makeTmuxPaneLine(
        paneID: String,
        sessionName: String,
        tmuxWindowID: String = "@1",
        serverID: String,
        sessionUUID: UUID,
        windowUUID: UUID,
        paneUUID: UUID
    ) -> String {
        [
            paneID, sessionName, "0", "0", "zsh", "/tmp", "80", "24", "1",
            "", "", "main", "1", "", "", "", tmuxWindowID,
            serverID, sessionUUID.uuidString, windowUUID.uuidString, paneUUID.uuidString,
        ].joined(separator: String(PaneInfo.fieldSeparator))
    }

    private func makePeer(chain: [PluginIngressPeer.Process]) -> PluginIngressPeer? {
        guard let leaf = chain.first else { return nil }
        let byPID = Dictionary(uniqueKeysWithValues: chain.map { ($0.processID, $0) })
        return PluginIngressPeer.capture(peerPID: leaf.processID, userID: leaf.userID) { byPID[$0] }
    }

    private func makeSolidPNG(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            pixels[idx] = r
            pixels[idx + 1] = g
            pixels[idx + 2] = b
            pixels[idx + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ))
        let cgImage = try #require(context.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func readStreamLines(socketPath: String, request: JSONRPCRequest) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                    guard fd >= 0 else { throw POSIXError(.EIO) }
                    defer { close(fd) }
                    var addr = sockaddr_un()
                    addr.sun_family = sa_family_t(AF_UNIX)
                    socketPath.withCString { ptr in
                        withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
                            UnsafeMutableRawPointer(sunPath).copyMemory(from: ptr, byteCount: socketPath.utf8.count + 1)
                        }
                    }
                    let rc = withUnsafePointer(to: &addr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                        }
                    }
                    guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
                    var payload = try JSONEncoder().encode(request)
                    payload.append(10)
                    payload.withUnsafeBytes { raw in
                        _ = Darwin.write(fd, raw.baseAddress, raw.count)
                    }
                    _ = shutdown(fd, SHUT_WR)
                    var collected = Data()
                    var buf = [UInt8](repeating: 0, count: 4_096)
                    while true {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n <= 0 {
                            break
                        }
                        collected.append(contentsOf: buf.prefix(n))
                    }
                    let lines = String(decoding: collected, as: UTF8.self)
                        .split(separator: "\n", omittingEmptySubsequences: true)
                        .map(String.init)
                    continuation.resume(returning: lines)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

final private class LockCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func add(_ delta: Int) {
        lock.lock()
        count += delta
        lock.unlock()
    }
}

final private class LockArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    var snapshot: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }
}
