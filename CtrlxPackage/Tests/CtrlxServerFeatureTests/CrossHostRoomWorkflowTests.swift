@testable import CtrlxCore
import AppKit
import Clocks
import CodexPluginCore
import CryptoKit
import CSQLite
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

struct CrossHostRoomWorkflowTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private actor RecordedSubmissions {
        var countByAgent: [AgentID: Int] = [:]
        var lastTextByAgent: [AgentID: String] = [:]

        func record(agentID: AgentID, text: String) {
            countByAgent[agentID, default: 0] += 1
            lastTextByAgent[agentID] = text
        }

        func count(for agentID: AgentID) -> Int {
            countByAgent[agentID, default: 0]
        }
    }

    private func makePeer(pid: Int32, startSeconds: UInt64 = 1_700_000_000) -> (peer: PluginIngressPeer, runtimeID: String) {
        let proc = PluginIngressPeer.Process(
            processID: pid,
            parentProcessID: 1,
            userID: 501,
            startSeconds: startSeconds,
            startMicroseconds: 123
        )
        let peer = PluginIngressPeer.capture(peerPID: pid, userID: 501) { query in
            query == pid ? proc : nil
        }!
        return (peer, proc.runtimeID)
    }

    private func makeObservation(
        pid: Int32,
        runtimeID: String,
        paneID: String,
        paneUUID: UUID = UUID(),
        displayName: String,
        workingDirectory: String
    ) -> AgentWorkflowObservation {
        AgentWorkflowObservation(
            pluginID: "codex",
            processID: pid,
            processRuntimeID: runtimeID,
            workspacePane: WorkspacePaneIdentity(
                serverID: "srv-\(paneID)",
                sessionID: UUID(),
                windowID: UUID(),
                paneID: paneUUID
            ),
            paneID: paneID,
            conversationID: "conv-\(paneUUID.uuidString)",
            displayName: displayName,
            workingDirectory: workingDirectory,
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"]),
            readiness: .ready
        )
    }

    @Test
    @MainActor
    func delegationAuthorizationDefaultOffAndKeyBound() {
        let projectA = UUID()
        let projectB = UUID()
        var viewer = PairedViewer(
            id: "pair-coord-a",
            deviceName: "Coordinator Mac",
            partnerPublicKey: "pubkey-v1",
            partnerPublicKeyId: "kid-v1",
            pairingOrigin: .standard
        )

        // Default OFF
        #expect(!viewer.isRoomWorkflowAuthorizedForAnyRoom)
        #expect(!viewer.isRoomWorkflowAuthorized(for: projectA, livePublicKey: "pubkey-v1", liveKeyID: "kid-v1"))

        // Explicit single-project authorization
        viewer.roomWorkflowAuthorization = ViewerRoomWorkflowAuthorization(
            partnerPublicKey: "pubkey-v1",
            partnerPublicKeyId: "kid-v1",
            allowsAllRooms: false,
            allowedRoomIDs: [projectA]
        )
        #expect(viewer.isRoomWorkflowAuthorized(for: projectA, livePublicKey: "pubkey-v1", liveKeyID: "kid-v1"))
        #expect(!viewer.isRoomWorkflowAuthorized(for: projectB, livePublicKey: "pubkey-v1", liveKeyID: "kid-v1"))

        // Key mismatch / rotation invalidates immediately
        #expect(!viewer.isRoomWorkflowAuthorized(for: projectA, livePublicKey: "pubkey-v2", liveKeyID: "kid-v2"))

        // Review invitation is never eligible
        var reviewViewer = PairedViewer(
            id: "pair-review",
            deviceName: "Review Mac",
            partnerPublicKey: "pubkey-r1",
            partnerPublicKeyId: "kid-r1",
            pairingOrigin: .reviewInvitation
        )
        reviewViewer.roomWorkflowAuthorization = ViewerRoomWorkflowAuthorization(
            partnerPublicKey: "pubkey-r1",
            partnerPublicKeyId: "kid-r1",
            allowsAllRooms: true
        )
        #expect(!reviewViewer.isRoomWorkflowAuthorized(for: projectA, livePublicKey: "pubkey-r1", liveKeyID: "kid-r1"))
    }

    @Test
    func wireCompatibilityPreservesV16AndBlocksLegacyClientsFromProjectWorkflows() async throws {
        #expect(AgentWorkflowWire.version == 16)
        #expect(AgentWorkflowWire.roomWorkflowVersion == 1)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-compat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let projectID = UUID()
        let store = AgentWorkflowStore(fileURL: root.appendingPathComponent("ledger.json"), hostID: hostID)
        let (_, runtimeID) = makePeer(pid: 201)
        let obs = makeObservation(pid: 201, runtimeID: runtimeID, paneID: "%1", displayName: "Local A", workingDirectory: "/work")
        let service = AgentWorkflowService(
            store: store,
            scan: { _ in [obs] },
            schedule: { _ in },
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let instances = try await service.refreshInstancesCatalog()

        // 1. Legacy v16 client (roomWorkflowVersion == nil) still works for single-Host definitions.
        let singleNode = AgentWorkflowNode(name: "Solo", agentInstanceID: instances[0].id, input: .init(text: "Do work"))
        let singleDef = AgentWorkflowDefinition(
            name: "Single Host",
            hostID: hostID,
            nodes: [singleNode],
            edges: [],
            entryNodeID: singleNode.id,
            initialInput: .init(text: "Go")
        )
        let savedSingle = try await service.handle(
            ManageAgentWorkflows(.save(singleDef, expectedRevision: nil), expectedHostID: hostID, roomWorkflowVersion: nil)
        )
        #expect(savedSingle.definition?.legacyRoomID == nil)

        // 2. D1: Configurations do not own Rooms and cannot save cross-Host bindings (even with roomWorkflowVersion).
        let remoteHostID = UUID()
        let singleRoleID = try #require(singleNode.agentInstanceID)
        let remoteAgentID = AgentID(hostID: remoteHostID, paneID: UUID())
        var crossSaveDef = AgentWorkflowDefinition(
            id: UUID(),
            name: "Cross Host",
            hostID: hostID,
            nodes: [singleNode],
            edges: [],
            entryNodeID: singleNode.id,
            initialInput: .init(text: "Go"),
            participants: [.init(agentInstanceID: singleRoleID, name: "Solo")]
        )
        crossSaveDef.usesRoles = true
        crossSaveDef.agentTargets = [
            singleRoleID: AgentWorkflowTarget(
                hostID: remoteHostID,
                windowID: UUID(),
                paneID: remoteAgentID.paneID
            ),
        ]
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(
                ManageAgentWorkflows(.save(crossSaveDef, expectedRevision: nil), expectedHostID: hostID, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
            )
        }

        // 3. Updated client starts a single-Host Room Run (visible to legacy v16) and a cross-Host Room Run (gated from legacy v16).
        let savedDef = try #require(savedSingle.definition)
        let singleRoomRun = try #require(
            try await service.handle(
                ManageAgentWorkflows(
                    .start(
                        definitionID: savedDef.id,
                        expectedRevision: savedDef.revision,
                        requestID: UUID(),
                        authorizationExpiresAt: now.addingTimeInterval(3_600),
                        startRoomID: projectID
                    ),
                    expectedHostID: hostID,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            ).run
        )
        #expect(singleRoomRun.summary.roomID == projectID)
        #expect(singleRoomRun.summary.isCrossHost != true)
        // Single-Host Room Run stays readable by legacy v16 clients!
        let legacySingleRead = try await service.handle(
            ManageAgentWorkflows(.run(singleRoomRun.summary.id), expectedHostID: hostID, roomWorkflowVersion: nil)
        )
        #expect(legacySingleRead.run?.summary.id == singleRoomRun.summary.id)

        // End single-Host run, then start a genuinely cross-Host Run on the same Room-agnostic definition.
        _ = try await service.end(runID: singleRoomRun.summary.id, expectedRevision: singleRoomRun.summary.revision)
        let remoteObs = makeObservation(pid: 99, runtimeID: "rt-rem", paneID: "%9", paneUUID: remoteAgentID.paneID, displayName: "Remote B", workingDirectory: "/work/b")
        let remoteInst = remoteObs.instance(hostID: remoteHostID, id: UUID())
        var roleDef = AgentWorkflowDefinition(
            id: UUID(),
            name: "Role Flow",
            hostID: hostID,
            nodes: [AgentWorkflowNode(name: "Run", agentInstanceID: singleRoleID, input: .init(text: "Go"))],
            edges: [],
            entryNodeID: UUID(),
            participants: [.init(agentInstanceID: singleRoleID, name: "Worker")]
        )
        roleDef.entryNodeID = roleDef.nodes[0].id
        roleDef.usesRoles = true
        let savedRoleDef = try await store.saveDefinition(roleDef, expectedRevision: nil)
        _ = try await store.reconcileRemote(hostID: remoteHostID, roomID: projectID, instances: [remoteInst])
        let crossRun = try await store.start(
            definitionID: savedRoleDef.id,
            expectedRevision: savedRoleDef.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [singleRoleID: remoteInst.target],
            startRoomID: projectID
        )
        #expect(crossRun.isCrossHost)
        // Legacy v16 client MUST be blocked from inspecting or controlling the cross-Host Run!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(
                ManageAgentWorkflows(.run(crossRun.id), expectedHostID: hostID, roomWorkflowVersion: nil)
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await service.handle(
                ManageAgentWorkflows(.pause(crossRun.id, expectedRevision: crossRun.revision), expectedHostID: hostID, roomWorkflowVersion: nil)
            )
        }
        let legacyRuns = try await service.handle(
            ManageAgentWorkflows(.runs(offset: 0), expectedHostID: hostID, roomWorkflowVersion: nil)
        )
        #expect(legacyRuns.runs?.items.contains { $0.id == crossRun.id } == false)
        let modernRuns = try await service.handle(
            ManageAgentWorkflows(.runs(offset: 0), expectedHostID: hostID, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        )
        #expect(modernRuns.runs?.items.contains { $0.id == crossRun.id && $0.isCrossHost == true } == true)
    }

    @Test
    func perHostDirectoryGuardAvoidsCrossHostFalsePositivesWhileCatchingSameHostMismatch() {
        let hostA = UUID()
        let hostB = UUID()
        let projectID = UUID()
        let roleA = UUID()
        let roleB = UUID()
        let roleA2 = UUID()

        let instA1 = AgentWorkflowInstance(
            id: roleA,
            hostID: hostA,
            pluginID: "codex",
            processID: 101,
            processRuntimeID: "r-a1",
            workspacePane: .init(serverID: "sA", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "c-a1",
            displayName: "Agent A1",
            workingDirectory: "/Users/alice/repo",
            capabilities: .init(maximumInputBytes: 65_536),
            readiness: .ready
        )
        let instB1 = AgentWorkflowInstance(
            id: roleB,
            hostID: hostB,
            pluginID: "codex",
            processID: 102,
            processRuntimeID: "r-b1",
            workspacePane: .init(serverID: "sB", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "c-b1",
            displayName: "Agent B1",
            workingDirectory: "/Users/bob/repo",
            capabilities: .init(maximumInputBytes: 65_536),
            readiness: .ready
        )
        let instA2 = AgentWorkflowInstance(
            id: roleA2,
            hostID: hostA,
            pluginID: "codex",
            processID: 103,
            processRuntimeID: "r-a2",
            workspacePane: .init(serverID: "sA", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2",
            conversationID: "c-a2",
            displayName: "Agent A2",
            workingDirectory: "/Users/alice/other-repo",
            capabilities: .init(maximumInputBytes: 65_536),
            readiness: .ready
        )

        // Different hosts with different user home paths -> NO false mismatch
        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: roleA)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: roleB)
        var crossDef = AgentWorkflowDefinition(
            name: "Cross",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [AgentWorkflowEdge(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            initialInput: .init(text: "Ship"),
            participants: [
                AgentWorkflowParticipant(agentInstanceID: roleA, name: "Dev"),
                AgentWorkflowParticipant(agentInstanceID: roleB, name: "Rev"),
            ]
        )
        crossDef.template = .init(scenarioID: "review-loop", version: 1)
        crossDef.usesRoles = true
        crossDef.agentTargets = [roleA: instA1.target, roleB: instB1.target]
        let crossResult = AgentWorkflowDirectoryCheck.evaluate(
            definition: crossDef,
            instances: [instA1, instB1],
            homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"]
        )
        #expect(!crossResult.blocksStart)
        #expect(!crossResult.hasCrossRoleMismatch)
        #expect(crossResult.roles.filter(\.differsFromPeers).isEmpty)

        // Two roles on Host A in different directories -> MUST block start
        let n3 = AgentWorkflowNode(name: "Dev2", agentInstanceID: roleA2)
        var sameHostDef = AgentWorkflowDefinition(
            name: "SameHostMismatch",
            hostID: hostA,
            nodes: [n1, n3, n2],
            edges: [
                AgentWorkflowEdge(source: n1.id, target: n3.id),
                AgentWorkflowEdge(source: n3.id, target: n2.id),
            ],
            entryNodeID: n1.id,
            initialInput: .init(text: "Ship"),
            participants: [
                AgentWorkflowParticipant(agentInstanceID: roleA, name: "Dev"),
                AgentWorkflowParticipant(agentInstanceID: roleA2, name: "Dev2"),
                AgentWorkflowParticipant(agentInstanceID: roleB, name: "Rev"),
            ]
        )
        sameHostDef.template = .init(scenarioID: "review-loop", version: 1)
        sameHostDef.usesRoles = true
        sameHostDef.agentTargets = [roleA: instA1.target, roleA2: instA2.target, roleB: instB1.target]
        let mismatchResult = AgentWorkflowDirectoryCheck.evaluate(
            definition: sameHostDef,
            instances: [instA1, instA2, instB1],
            homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"]
        )
        let mismatchedRoleIDs = Set(mismatchResult.roles.filter(\.differsFromPeers).map(\.roleID))
        #expect(mismatchResult.blocksStart)
        #expect(mismatchResult.hasCrossRoleMismatch)
        #expect(mismatchedRoleIDs.contains(roleA))
        #expect(mismatchedRoleIDs.contains(roleA2))
        #expect(!mismatchedRoleIDs.contains(roleB))
        _ = projectID
    }

    @Test
    func crossHostTwoRoleWorkflowEndToEndAndRemoteCompleteStepAndMoveRace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-e2e-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectID = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let paneA = UUID()
        let paneB = UUID()
        let (_, runtimeA) = makePeer(pid: 301)
        let (peerB, runtimeB) = makePeer(pid: 401)
        let obsA = makeObservation(pid: 301, runtimeID: runtimeA, paneID: "%1", paneUUID: paneA, displayName: "Dev Mac A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 401, runtimeID: runtimeB, paneID: "%1", paneUUID: paneB, displayName: "Rev Mac B", workingDirectory: "/work/b")

        // Participant Host B setup
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("hostB-ledger.json"), hostID: hostB)
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedStoreB = AgentWorkflowDelegatedStore(
            fileURL: root.appendingPathComponent("hostB-delegated.json"),
            hostID: hostB,
            inputGate: gateB,
            now: { now }
        )
        let submissions = RecordedSubmissions()
        let serviceBInstances = try await storeB.reconcile([obsB])
        let instB = serviceBInstances[0]

        // Authoritative Project membership oracle
        let membershipBox = MembershipBox(members: [
            WorkspaceRoomMember(hostID: hostA, paneID: paneA),
            WorkspaceRoomMember(hostID: hostB, paneID: paneB),
        ])

        let allowedProjectsBox = AllowedProjectsBox(allowed: [projectID])
        let delegatedRuntimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedStoreB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("hostB-input"),
            isAuthorized: { caller, requestedProjectID in
                guard caller.pairID == "pair-A-to-B", caller.publicKey == "key-A" else { return false }
                return await allowedProjectsBox.contains(requestedProjectID)
            },
            roomMembers: { requestedProjectID in
                guard requestedProjectID == projectID else { return [] }
                return await membershipBox.allMembers()
            },
            localOccupiedAgents: {
                let archive = try await storeB.snapshot()
                return Set(archive.runs.filter { !$0.status.isTerminal }.flatMap { $0.instances.map(\.agentID) })
            },
            refreshCatalog: { try await storeB.reconcile([obsB]) },
            inspectInput: { _ in instB },
            submit: { live, file, _, beforeWrite, _ in
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                try beforeWrite { }
                await submissions.record(agentID: live.agentID, text: text)
            },
            verifyReplyOverride: { event, _ in event.text },
            homeDirectory: { "/Users/bob" },
            now: { now }
        )
        let agentServiceB = AgentWorkflowAgentService(
            store: storeB,
            delegatedStore: delegatedStoreB,
            inspect: { _ in instB },
            synchronizeEvents: { _ in },
            now: { now }
        )

        // In-memory encrypted peer bridge from Coordinator Host A -> Participant Host B
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A-to-B", publicKey: "key-A", keyID: "kid-A")
        let peerClientA = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in
                try await delegatedRuntimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA)
            },
            reserve: { _, pid, runID, agentIDs, expiresAt in
                _ = try await delegatedRuntimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: expiresAt), caller: callerA)
            },
            releaseReservation: { _, runID in
                _ = try await delegatedRuntimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in
                try #require(try await delegatedRuntimeB.handle(.dispatchInvocation(req), caller: callerA).invocation)
            },
            invocationStatus: { _, runID, invID in
                try #require(try await delegatedRuntimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation)
            },
            invocationResultText: { _, runID, invID, offset in
                try #require(try await delegatedRuntimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText)
            },
            controlInvocation: { _, pid, runID, invID, action in
                try #require(try await delegatedRuntimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation)
            },
            provisionRole: { _, req in
                let res = try await delegatedRuntimeB.handle(.provisionRole(req), caller: callerA)
                return AgentWorkflowProvisionedResult(instance: try #require(res.provisionedInstance), launchedModelSelection: res.launchedModelSelection)
            },
            verifyCandidate: { _, pid, dir, manifest in
                _ = try await delegatedRuntimeB.handle(.verifyCandidate(roomID: pid, directory: dir, manifestText: manifest), caller: callerA)
            }
        )

        // Coordinator Host A setup
        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("hostA-ledger.json"), hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let localTransportA = AgentWorkflowTransport(
            inspect: { _ in instA },
            prepare: { _, _ in },
            write: { invocation, instance in
                await submissions.record(agentID: instance.agentID, text: invocation.delivery.input.text)
            }
        )
        let composedTransportA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: localTransportA,
            remote: peerClientA,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(
            store: storeA,
            transport: composedTransportA,
            now: { now },
            onFailure: { Issue.record("Runner A failure: \($0)") }
        )
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClientA,
            verifyRoomMembership: { pid, required in
                guard pid == projectID else { throw AgentWorkflowError("Project not found") }
                for member in required {
                    guard await membershipBox.contains(member) else {
                        throw AgentWorkflowError("Agent was moved out of this Project.")
                    }
                }
            },
            roomCatalogProvider: { pid in
                let remote = try await peerClientA.catalog(hostB, pid, nil)
                return AgentWorkflowRoomCatalog(
                    roomID: pid,
                    instances: [instA] + (remote.instances ?? []),
                    hosts: [
                        .init(hostID: hostA, hostName: "Mac A", homeDirectory: "/Users/alice", isConnected: true, isAuthorized: true),
                        .init(hostID: hostB, hostName: "Mac B", homeDirectory: remote.homeDirectory, isConnected: true, isAuthorized: true),
                    ]
                )
            },
            hostDisplayNames: { [hostA: "Mac A", hostB: "Mac B"] },
            now: { now }
        )

        // 1. Mobile Viewer paired only to Coordinator Host A fetches `.roomCatalog(roomID:)`
        let catalogResp = try await serviceA.handle(
            ManageAgentWorkflows(.roomCatalog(roomID: projectID), expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        )
        let roomCatalog = try #require(catalogResp.roomCatalog)
        #expect(roomCatalog.instances.count == 2)
        #expect(roomCatalog.hostNamesByHostID[hostB] == "Mac B")

        // 2. Define 2-role cross-Host workflow: Step 1 on Host A -> Step 2 (explicit completion) on Host B
        let roleA = UUID()
        let roleB = UUID()
        let step1 = AgentWorkflowNode(name: "Implement", agentInstanceID: roleA, input: .init(text: "Build feature"))
        let step2 = AgentWorkflowNode(name: "Review", agentInstanceID: roleB, input: .init(text: "Review feature"), completion: .explicit)
        var def = AgentWorkflowDefinition(
            name: "Cross-Host Review",
            hostID: hostA,
            nodes: [step1, step2],
            edges: [AgentWorkflowEdge(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Ship Project feature"),
            participants: [
                AgentWorkflowParticipant(agentInstanceID: roleA, name: "Dev A"),
                AgentWorkflowParticipant(agentInstanceID: roleB, name: "Rev B"),
            ]
        )
        def.usesRoles = true
        let savedDef = try #require(
            try await serviceA.handle(
                ManageAgentWorkflows(.save(def, expectedRevision: nil), expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
            ).definition
        )

        // 3. Start cross-Host Run via Coordinator Host A (mobile Viewer path)
        let runID = UUID()
        let startedRun = try #require(
            try await serviceA.handle(
                ManageAgentWorkflows(
                    .start(
                        definitionID: savedDef.id,
                        expectedRevision: savedDef.revision,
                        requestID: runID,
                        authorizationExpiresAt: now.addingTimeInterval(3_600),
                        roleBindings: [roleA: instA.target, roleB: instB.target],
                        startRoomID: projectID
                    ),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            ).run
        )
        #expect(startedRun.hostNamesByHostID?[hostB] == "Mac B")

        // Participant Host B has reserved instB for runID (and inputGate marks it reserved)
        #expect(gateB.isWorkflowReserved(instB.agentID))

        // Wait for Step 1 dispatch on Host A (including Coordinator ledger transition to `.awaitingAcceptance`)
        try await waitUntil {
            guard await submissions.count(for: instA.agentID) == 1 else { return false }
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == step1.id })?.status == .awaitingAcceptance
        }
        let runAfterStep1Dispatch = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let call1 = try #require(runAfterStep1Dispatch.invocations.first { $0.nodeID == step1.id })

        // Complete Step 1 on Host A -> Runner A automatically dispatches Step 2 to Participant Host B
        try await runnerA.accepted(runID: runID, invocationID: call1.id, instance: instA, nativeTurnID: "turn-a-1", transcriptPath: "/tmp/a.jsonl")
        try await runnerA.succeeded(
            runID: runID,
            result: AgentWorkflowResult(invocationID: call1.id, nativeTurnID: "turn-a-1", text: "Implementation ready", completedAt: now),
            instance: instA
        )

        // Wait for Step 2 dispatch to Host B (including Coordinator ledger transition to `.awaitingAcceptance`)
        try await waitUntil {
            guard await submissions.count(for: instB.agentID) == 1 else { return false }
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == step2.id })?.status == .awaitingAcceptance
        }
        let runAfterStep2Dispatch = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let call2 = try #require(runAfterStep2Dispatch.invocations.first { $0.nodeID == step2.id })

        // Move Agent B OUT of the Project mid-run -> active Run MUST still continue, while a NEW start is blocked!
        await membershipBox.remove(WorkspaceRoomMember(hostID: hostB, paneID: paneB))
        await #expect(throws: Error.self) {
            _ = try await serviceA.start(
                definitionID: savedDef.id,
                expectedRevision: savedDef.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }

        // Participant Host B receives native `.submitted` event for Step 2
        let submittedB = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .working,
            tmuxPane: instB.paneID,
            workflow: PluginWorkflowEvent(kind: .submitted, nativeTurnID: "turn-b-1", transcriptPath: "/tmp/b.jsonl", text: call2.delivery.input.text)
        )
        #expect(await delegatedRuntimeB.receivePluginEvent(submittedB, peer: peerB))

        // Participant Host B Agent runs `ctrlx workflow complete-step --invocation <call2.id>` locally via PluginIngressPeer
        let rpcResp = await agentServiceB.handle(
            JSONRPCRequest(id: "rpc-1", method: "workflow.completeStep", params: ["invocationId": .string(call2.id.uuidString)]),
            peer: peerB
        )
        #expect(rpcResp.error == nil)

        // Spoofed peer with wrong PID is denied on Participant Host B
        let (wrongPeer, _) = makePeer(pid: 999)
        let deniedResp = await agentServiceB.handle(
            JSONRPCRequest(id: "rpc-2", method: "workflow.completeStep", params: ["invocationId": .string(call2.id.uuidString)]),
            peer: wrongPeer
        )
        #expect(deniedResp.error != nil)

        // Participant Host B receives final `.stopCandidate` with answer
        let stopB = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .idle,
            tmuxPane: instB.paneID,
            workflow: PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "turn-b-1", transcriptPath: "/tmp/b.jsonl", text: "LGTM from Host B")
        )
        #expect(await delegatedRuntimeB.receivePluginEvent(stopB, peer: peerB))

        // Coordinator reconciles remote runs -> Run completes and releases reservation on Participant Host B!
        try await serviceA.reconcileRemoteRuns()
        let finalRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(finalRun.status == .completed)
        #expect(finalRun.invocations.first(where: { $0.id == call2.id })?.result?.text == "LGTM from Host B")
        #expect(!gateB.isWorkflowReserved(instB.agentID))

        // Mobile Viewer reads the completed Run result from Coordinator Host A (with roomWorkflowVersion #19)
        let textResp = try await serviceA.handle(
            ManageAgentWorkflows(
                .text(runID: runID, invocationID: call2.id, part: .result, offset: 0),
                expectedHostID: hostA,
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            )
        )
        #expect(textResp.text?.text == "LGTM from Host B")

        // Legacy v16 client (roomWorkflowVersion == nil) MUST be blocked from reading Project Run text (#19)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(.text(runID: runID, invocationID: call2.id, part: .result, offset: 0), expectedHostID: hostA, roomWorkflowVersion: nil)
            )
        }

        await runnerA.shutdown()
    }
    @Test
    func twoCoordinatorsContendingForSameAgentAndRollbackOnPartialFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectID = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB, inputGate: gateB, now: { now })
        let agentB = AgentID(hostID: hostB, paneID: UUID())

        // Coordinator 1 reserves Agent B
        let run1 = UUID()
        _ = try await delegatedB.reserve(
            runID: run1,
            coordinatorPairID: "coord-1",
            roomID: projectID,
            agentIDs: [agentB],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )

        // Coordinator 2 contending for same Agent B MUST be rejected
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await delegatedB.reserve(
                runID: UUID(),
                coordinatorPairID: "coord-2",
                roomID: projectID,
                agentIDs: [agentB],
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                localOccupiedAgents: []
            )
        }

        // Local workflow on Host B checking delegatedStore also detects the conflict
        let conflict = try await delegatedB.conflictingReservation(for: [agentB], at: now)
        #expect(conflict?.runID == run1)

        // Atomic rollback test: Coordinator reserves Host B, then Host C fails -> Host B reservation MUST be released!
        try await delegatedB.releaseReservation(runID: run1, coordinatorPairID: "coord-1")
        let hostA = UUID()
        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let (_, rB) = makePeer(pid: 501)
        let (_, rC) = makePeer(pid: 502)
        let instB = makeObservation(pid: 501, runtimeID: rB, paneID: "%1", displayName: "B", workingDirectory: "/b").instance(hostID: hostB, id: UUID())
        let instC = makeObservation(pid: 502, runtimeID: rC, paneID: "%2", displayName: "C", workingDirectory: "/c").instance(hostID: hostC, id: UUID())

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { hostID, _, _ in
                RemoteWorkflowResponse(instances: hostID == hostB ? [instB] : [instC])
            },
            reserve: { hostID, pid, runID, agentIDs, expiresAt in
                if hostID == hostB {
                    _ = try await delegatedB.reserve(runID: runID, coordinatorPairID: "coord-A", roomID: pid, agentIDs: agentIDs, authorizationExpiresAt: expiresAt, localOccupiedAgents: [])
                } else {
                    throw AgentWorkflowStartRejection("Host C Agent busy")
                }
            },
            releaseReservation: { hostID, runID in
                if hostID == hostB {
                    try await delegatedB.releaseReservation(runID: runID, coordinatorPairID: "coord-A")
                }
            },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        _ = try await storeA.reconcileRemote(hostID: hostB, instances: [instB])
        _ = try await storeA.reconcileRemote(hostID: hostC, instances: [instC])

        let roleB = UUID()
        let roleC = UUID()
        let nB = AgentWorkflowNode(name: "StepB", agentInstanceID: roleB)
        let nC = AgentWorkflowNode(name: "StepC", agentInstanceID: roleC)
        var rollbackDef = AgentWorkflowDefinition(
            name: "Multi-Host Rollback",
            hostID: hostA,
            nodes: [nB, nC],
            edges: [.init(source: nB.id, target: nC.id)],
            entryNodeID: nB.id,
            initialInput: .init(text: "Run"),
            participants: [.init(agentInstanceID: roleB, name: "B"), .init(agentInstanceID: roleC, name: "C")]
        )
        rollbackDef.usesRoles = true
        let def = try await serviceA.save(rollbackDef, expectedRevision: nil)
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(
                definitionID: def.id,
                expectedRevision: def.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleBindings: [roleB: instB.target, roleC: instC.target],
                startRoomID: projectID
            )
        }
        // Host B's reservation MUST have been rolled back!
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)
    }

    @Test
    func participantRestartMidWriteAndLostReplyEnterUncertainWithoutBlindResend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-crash-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let hostB = UUID()
        let projectID = UUID()
        let runID = UUID()
        let fileURL = root.appendingPathComponent("delegated.json")
        let (_, rB) = makePeer(pid: 601)
        let instB = makeObservation(pid: 601, runtimeID: rB, paneID: "%1", displayName: "B", workingDirectory: "/b").instance(hostID: hostB, id: UUID())

        // 1. Participant persists `.writing` and crashes before finishing submit
        let storeBeforeCrash = AgentWorkflowDelegatedStore(fileURL: fileURL, hostID: hostB, now: { now })
        _ = try await storeBeforeCrash.reserve(
            runID: runID,
            coordinatorPairID: "coord-A",
            roomID: projectID,
            agentIDs: [instB.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        let invID = UUID()
        let inv = AgentWorkflowInvocation(
            id: invID,
            nodeID: UUID(),
            round: 1,
            delivery: AgentWorkflowDelivery(runID: runID, round: 1, invocationID: invID, toAgentID: instB.id, sources: [], input: .init(text: "Deploy")),
            createdAt: now
        )
        let dispatchReq = RemoteWorkflowDispatchRequest(
            roomID: projectID,
            runID: runID,
            invocation: inv,
            instance: instB,
            nodeName: "Deploy",
            nodeCompletion: .replyEnded,
            allowsFinish: false,
            allowsLoopExit: false,
            modelSelection: nil,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )
        _ = try await storeBeforeCrash.beginDispatch(dispatchReq, coordinatorPairID: "coord-A")

        // 2. Participant restarts (fresh actor reading same file) -> `.writing` becomes `.uncertain`!
        let storeAfterRestart = AgentWorkflowDelegatedStore(fileURL: fileURL, hostID: hostB, now: { now })
        let snapshotAfterRestart = try await storeAfterRestart.invocationSnapshot(runID: runID, invocationID: invID, coordinatorPairID: "coord-A")
        #expect(snapshotAfterRestart.status == .uncertain)

        // 3. Re-dispatching the exact same invocationID returns `.existing` (.uncertain) instead of resending!
        let plan = try await storeAfterRestart.beginDispatch(dispatchReq, coordinatorPairID: "coord-A")
        if case let .existing(existing) = plan {
            #expect(existing.status == .uncertain)
        } else {
            Issue.record("Expected existing uncertain invocation instead of re-entering .writing")
        }
    }

    @Test("Participant enforces Project membership on catalog/reserve/control/verifyCandidate (#1)")
    func participantEnforcesProjectMembershipBoundaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-p1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let projectQ = UUID()
        let hostB = UUID()
        let (_, rtP) = makePeer(pid: 701)
        let (_, rtQ) = makePeer(pid: 702)
        let obsP = makeObservation(pid: 701, runtimeID: rtP, paneID: "%1", displayName: "Agent P", workingDirectory: "/work/p")
        let obsQ = makeObservation(pid: 702, runtimeID: rtQ, paneID: "%2", displayName: "Agent Q", workingDirectory: "/work/q")

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instances = try await storeB.reconcile([obsP, obsQ])
        let instP = instances.first { $0.displayName == "Agent P" }!
        let instQ = instances.first { $0.displayName == "Agent Q" }!

        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("d.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("tmp"),
            isAuthorized: { _, pid in pid == projectP },
            roomMembers: { pid in
                if pid == projectP { return [instP.agentID] }
                if pid == projectQ { return [instQ.agentID] }
                return []
            },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instP, instQ] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            now: { now }
        )

        // `.catalog(P)` returns ONLY Project P's Agent (never leaks Q's Agent)
        let catResp = try await runtimeB.handle(.catalog(roomID: projectP), caller: callerA)
        #expect(catResp.instances?.map(\.agentID) == [instP.agentID])

        // `.reserve(P)` rejects Agent belonging to Project Q
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await runtimeB.handle(
                .reserve(roomID: projectP, runID: UUID(), agentIDs: [instQ.agentID], authorizationExpiresAt: now.addingTimeInterval(3_600)),
                caller: callerA
            )
        }

        // `.verifyCandidate(P)` rejects unrelated directory `/work/q`
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtimeB.handle(
                .verifyCandidate(roomID: projectP, directory: "/work/q", manifestText: "[]"),
                caller: callerA
            )
        }
    }

    @Test("Revoking delegation or releasing reservation while inspectInput is suspended blocks terminal submit (#2)")
    func revocationMidInspectBlocksTerminalSubmit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-p2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostB = UUID()
        let runID = UUID()
        let (_, rtB) = makePeer(pid: 711)
        let obsB = makeObservation(pid: 711, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("d.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowedBox = AllowedProjectsBox(allowed: [projectP])
        let inspectEntered = LockIsolated(false)
        let releaseInspect = AsyncStream<Void>.makeStream()
        defer { releaseInspect.continuation.finish() }
        let submissions = RecordedSubmissions()

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("tmp"),
            isAuthorized: { _, pid in await allowedBox.contains(pid) },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { target in
                inspectEntered.setValue(true)
                for await _ in releaseInspect.stream {
                    break
                }
                return target
            },
            submit: { live, file, _, beforeWrite, _ in
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                try beforeWrite { }
                await submissions.record(agentID: live.agentID, text: text)
            },
            now: { now }
        )

        _ = try await runtimeB.handle(
            .reserve(roomID: projectP, runID: runID, agentIDs: [instB.agentID], authorizationExpiresAt: now.addingTimeInterval(3_600)),
            caller: callerA
        )

        let invID = UUID()
        let inv = AgentWorkflowInvocation(
            id: invID,
            nodeID: UUID(),
            round: 1,
            delivery: AgentWorkflowDelivery(runID: runID, round: 1, invocationID: invID, toAgentID: instB.id, sources: [], input: .init(text: "Sensitive")),
            createdAt: now
        )
        let req = RemoteWorkflowDispatchRequest(
            roomID: projectP,
            runID: runID,
            invocation: inv,
            instance: instB,
            nodeName: "Step",
            nodeCompletion: .replyEnded,
            allowsFinish: false,
            allowsLoopExit: false,
            modelSelection: nil,
            authorizationExpiresAt: now.addingTimeInterval(3_600)
        )

        let dispatchTask = Task {
            try await runtimeB.handle(.dispatchInvocation(req), caller: callerA)
        }
        try await waitUntil { inspectEntered.value }

        // Revoke authorization AND revoke coordinator in delegatedStore while inspectInput is suspended!
        await allowedBox.revokeAll()
        try await delegatedB.revokeCoordinator(pairID: callerA.pairID)

        releaseInspect.continuation.yield()
        releaseInspect.continuation.finish()
        let dispatchResp = try await dispatchTask.value
        #expect(dispatchResp.invocation?.inputNotWritten == true || dispatchResp.invocation?.status == .cancelled)
        #expect(await submissions.count(for: instB.agentID) == 0)
    }

    @Test("Atomic AgentWorkflowInputGate claim prevents local start and remote reserve double-booking (#3)")
    func atomicLocalVsDelegatedMutualExclusion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-p3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let hostB = UUID()
        let gateB = AgentWorkflowInputGate(now: { now })
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("local.json"), hostID: hostB, inputGate: gateB)
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated.json"), hostID: hostB, inputGate: gateB, now: { now })

        let (_, rtB) = makePeer(pid: 721)
        let obsB = makeObservation(pid: 721, runtimeID: rtB, paneID: "%1", displayName: "Shared", workingDirectory: "/work/shared")
        let instB = try await storeB.reconcile([obsB])[0]

        let node = AgentWorkflowNode(name: "Local", agentInstanceID: instB.id)
        let def = try await storeB.saveDefinition(
            AgentWorkflowDefinition(name: "Local WF", hostID: hostB, nodes: [node], edges: [], entryNodeID: node.id),
            expectedRevision: nil
        )

        // Delegated reservation claims Agent B first -> local store.start MUST fail with AgentWorkflowStartRejection
        // even without consulting `delegatedStore.conflictingReservation` directly!
        let remoteRunID = UUID()
        _ = try await delegatedB.reserve(
            runID: remoteRunID,
            coordinatorPairID: "coord-A",
            roomID: UUID(),
            agentIDs: [instB.agentID],
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            localOccupiedAgents: []
        )
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await storeB.start(
                definitionID: def.id,
                expectedRevision: def.revision,
                requestID: UUID(),
                now: now,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }

        // Release delegated -> local start succeeds -> subsequent remote reserve MUST fail even with empty `localOccupiedAgents` snapshot!
        try await delegatedB.releaseReservation(runID: remoteRunID, coordinatorPairID: "coord-A")
        _ = try await storeB.start(
            definitionID: def.id,
            expectedRevision: def.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await delegatedB.reserve(
                runID: UUID(),
                coordinatorPairID: "coord-A",
                roomID: UUID(),
                agentIDs: [instB.agentID],
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                localOccupiedAgents: []
            )
        }
    }

    @Test("Production verifyReplyText fails closed on unreadable transcript and ignores mismatched turnID Stops (#4)")
    func failClosedTranscriptVerificationAndTurnMatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-p4-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let hostB = UUID()
        let projectP = UUID()
        let runID = UUID()
        let (peerB, rtB) = makePeer(pid: 731)
        let obsB = makeObservation(pid: 731, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("d.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        // Production runtime: NO `verifyReplyOverride`!
        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )
        _ = try await runtimeB.handle(
            .reserve(roomID: projectP, runID: runID, agentIDs: [instB.agentID], authorizationExpiresAt: now.addingTimeInterval(3_600)),
            caller: callerA
        )
        let invID = UUID()
        let inv = AgentWorkflowInvocation(
            id: invID,
            nodeID: UUID(),
            round: 1,
            delivery: AgentWorkflowDelivery(runID: runID, round: 1, invocationID: invID, toAgentID: instB.id, sources: [], input: .init(text: "Check")),
            createdAt: now
        )
        _ = try await runtimeB.handle(
            .dispatchInvocation(RemoteWorkflowDispatchRequest(
                roomID: projectP,
                runID: runID,
                invocation: inv,
                instance: instB,
                nodeName: "Check",
                nodeCompletion: .replyEnded,
                allowsFinish: false,
                allowsLoopExit: false,
                modelSelection: nil,
                authorizationExpiresAt: now.addingTimeInterval(3_600)
            )),
            caller: callerA
        )

        // Accept T1
        let subT1 = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .working,
            tmuxPane: instB.paneID,
            workflow: PluginWorkflowEvent(kind: .submitted, nativeTurnID: "T1", transcriptPath: "/nonexistent/t1.jsonl", text: "Check")
        )
        #expect(await runtimeB.receivePluginEvent(subT1, peer: peerB))

        // Stale Stop with wrong turnID T0 MUST be ignored (stays `.running`)
        let wrongTurnStop = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .idle,
            tmuxPane: instB.paneID,
            workflow: PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "T0", transcriptPath: "/nonexistent/t0.jsonl", text: "Spoofed answer")
        )
        #expect(await runtimeB.receivePluginEvent(wrongTurnStop, peer: peerB))
        let afterWrongTurn = try await delegatedB.invocationSnapshot(runID: runID, invocationID: invID, coordinatorPairID: callerA.pairID)
        #expect(afterWrongTurn.status == .running)

        // Matching T1 Stop with missing transcript MUST fail closed to `.uncertain` (NEVER adopt raw `event.text`!)
        let unverifiedStop = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .idle,
            tmuxPane: instB.paneID,
            workflow: PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "T1", transcriptPath: "/nonexistent/t1.jsonl", text: "Unverified raw text")
        )
        #expect(await runtimeB.receivePluginEvent(unverifiedStop, peer: peerB))
        let afterUnverified = try await delegatedB.invocationSnapshot(runID: runID, invocationID: invID, coordinatorPairID: callerA.pairID)
        #expect(afterUnverified.status == .uncertain)
    }

    @Test("Remote multi-turn explicit step T1->T2 completion, remindStep/checkInStep, image staging + model config, and B->A release retry (#5, #6, #7, #8, #9, #14, #15, #19)")
    func multiTurnRemoteControlAttachmentsModelsReleaseAndCatalogIsolation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-full-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let projectQ = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (peerA, rtA) = makePeer(pid: 741)
        let (peerB, rtB) = makePeer(pid: 742)
        let (_, rtBQ) = makePeer(pid: 743)
        let obsA = makeObservation(pid: 741, runtimeID: rtA, paneID: "%1", displayName: "Dev A", workingDirectory: "/work/a")
        let obsBP = makeObservation(pid: 742, runtimeID: rtB, paneID: "%1", displayName: "Rev B-P", workingDirectory: "/work/bp")
        let obsBQ = makeObservation(pid: 743, runtimeID: rtBQ, paneID: "%2", displayName: "Rev B-Q", workingDirectory: "/work/bq")

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let bInstances = try await storeB.reconcile([obsBP, obsBQ])
        let instBP = bInstances.first { $0.displayName == "Rev B-P" }!
        let instBQ = bInstances.first { $0.displayName == "Rev B-Q" }!

        let submittedImageCount = LockIsolated(0)
        let configuredModels = LockIsolated<[AgentModelSelection]>([])
        let controlPromptCount = LockIsolated(0)
        let submittedDirs = LockIsolated<[String]>([])
        let dropControlReplyOnce = LockIsolated(false)
        let clock = LockIsolated(now)
        let releaseShouldFailOnce = LockIsolated(true)
        let provisionedBindIDs = LockIsolated<[UUID]>([])
        let liveBPDirBox = LockIsolated(instBP.workingDirectory)
        let inspectBPDirOverrideBox = LockIsolated<String?>(nil)
        let inspectBPReadinessOverrideBox = LockIsolated<AgentWorkflowReadiness?>(nil)
        let inspectBPThrowsUnavailableBox = LockIsolated(false)

        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")
        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("b-tmp"),
            isAuthorized: { _, pid in pid == projectP || pid == projectQ },
            roomMembers: { pid in
                pid == projectP ? [instBP.agentID] : (pid == projectQ ? [instBQ.agentID] : [])
            },
            bindProvisionedMember: { pid, _ in
                provisionedBindIDs.withValue { $0.append(pid) }
            },
            localOccupiedAgents: { [] },
            refreshCatalog: {
                var liveBP = instBP
                liveBP.workingDirectory = liveBPDirBox.value
                return [liveBP, instBQ]
            },
            inspectInput: { input in
                if input.agentID == instBP.agentID, inspectBPThrowsUnavailableBox.value {
                    throw AgentWorkflowInspectionUnavailable()
                }
                var inspected = input
                if inspected.agentID == instBP.agentID {
                    inspected.workingDirectory = inspectBPDirOverrideBox.value ?? liveBPDirBox.value
                    if let readiness = inspectBPReadinessOverrideBox.value {
                        inspected.readiness = readiness
                        inspected.inputIssue = readiness == .unavailable ? "The Agent's input cursor is not visible." : nil
                    }
                }
                return inspected
            },
            inspectForFollowUp: { input in
                if input.agentID == instBP.agentID, inspectBPThrowsUnavailableBox.value {
                    throw AgentWorkflowInspectionUnavailable()
                }
                var inspected = input
                if inspected.agentID == instBP.agentID {
                    inspected.workingDirectory = inspectBPDirOverrideBox.value ?? liveBPDirBox.value
                    if let readiness = inspectBPReadinessOverrideBox.value {
                        inspected.readiness = readiness
                        inspected.inputIssue = readiness == .unavailable ? "The Agent's input cursor is not visible." : nil
                    }
                }
                return inspected
            },
            loadModels: { inst, _ in
                AgentModelSnapshot(
                    runtimeID: inst.processRuntimeID,
                    models: [],
                    selection: AgentModelSelection(model: "default-model", effort: nil),
                    unavailableReason: nil,
                    conversationID: inst.conversationID
                )
            },
            configureModel: { _, selection, _ in
                configuredModels.withValue { $0.append(selection) }
            },
            submit: { live, file, images, beforeWrite, _ in
                try beforeWrite { }
                submittedDirs.withValue { $0.append(live.workingDirectory) }
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                if text.contains("complete-step") || text.contains("progress") || text.contains("Continue") {
                    controlPromptCount.withValue { $0 += 1 }
                }
                if !images.isEmpty {
                    submittedImageCount.withValue { $0 += images.count }
                }
            },
            provisionRole: { _, _, verifyBeforeLaunch, _ in
                try await verifyBeforeLaunch()
                return AgentWorkflowProvisionedResult(instance: instBP, launchedModelSelection: nil)
            },
            verifyReplyOverride: { event, _ in event.text },
            now: { clock.value }
        )
        let agentServiceB = AgentWorkflowAgentService(
            store: storeB,
            delegatedStore: delegatedB,
            inspect: { _ in instBP },
            synchronizeEvents: { _ in },
            now: { clock.value }
        )

        // #6: Remote `.provisionRole` succeeds, reserves agent, and binds member to Project P
        let provRoleID = UUID()
        let provResp = try await runtimeB.handle(
            .provisionRole(RemoteWorkflowProvisionRequest(
                roomID: projectP,
                runID: UUID(),
                roleID: provRoleID,
                roleName: "AutoB",
                spec: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/bp", hostID: hostB),
                record: AgentWorkflowProvisionedRole(
                    roleID: provRoleID,
                    creationID: UUID(),
                    pluginID: "codex",
                    workingDirectory: "/work/bp",
                    startedAt: now,
                    hostID: hostB
                ),
                authorizationExpiresAt: now.addingTimeInterval(1_800)
            )),
            caller: callerA
        )
        #expect(provResp.provisionedInstance?.agentID == instBP.agentID)
        #expect(provisionedBindIDs.value == [projectP])
        try await delegatedB.releaseReservation(runID: try #require(try await delegatedB.snapshot().reservations.keys.first), coordinatorPairID: callerA.pairID)

        // Coordinator A setup
        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]

        // Import a real 1x1 PNG attachment on Coordinator A (#7)
        let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        let pngSHA = SHA256.hash(data: pngData).map { String(format: "%02x", $0) }.joined()
        let attachmentID = UUID()
        let uploadStart = try await storeA.uploadAttachment(
            .begin(id: attachmentID, name: "ui.png", mediaType: "image/png", size: pngData.count)
        )
        #expect(uploadStart.offset == 0)
        let uploadChunk = try await storeA.uploadAttachment(.append(id: attachmentID, offset: 0, data: pngData))
        #expect(uploadChunk.offset == pngData.count)
        let uploadFinish = try await storeA.uploadAttachment(.finish(id: attachmentID, sha256: pngSHA))
        #expect(uploadFinish.attachment?.id == attachmentID)

        let peerClientA = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, expiresAt in
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: expiresAt), caller: callerA)
            },
            releaseReservation: { _, runID in
                let shouldFail = releaseShouldFailOnce.withValue { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldFail {
                    throw AgentWorkflowError("Transient disconnect during release")
                }
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            stageAttachmentChunk: { _, chunk in
                try await runtimeB.handle(.stageAttachmentChunk(chunk), caller: callerA).stagedAttachmentComplete ?? false
            },
            dispatchInvocation: { _, req in
                try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation)
            },
            invocationStatus: { _, runID, invID in
                try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation)
            },
            invocationResultText: { _, runID, invID, offset in
                try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText)
            },
            controlInvocation: { _, pid, runID, invID, action in
                // Round 8 #1: Route through production-equivalent `CommandResponseMessage` JSON
                // encode/decode (`AppCoordinator.swift` + `AppCoordinator+RoomWorkflows.swift`) so
                // thrown Swift error types are flattened while structured `inputNotWrittenReason`
                // survives wire serialization.
                let wireMessage: CommandResponseMessage
                do {
                    if dropControlReplyOnce.withValue({ flag -> Bool in
                        if flag {
                            flag = false
                            return true
                        }
                        return false
                    }) {
                        _ = try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA)
                        throw AgentWorkflowError("Simulated disconnect after Participant Host wrote follow-up.")
                    }
                    let remote = try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA)
                    var workflow = AgentWorkflowResponse(hostID: hostB)
                    workflow.remoteWorkflow = remote
                    wireMessage = CommandResponseMessage(commandId: UUID(), success: true, agentWorkflow: workflow)
                } catch {
                    wireMessage = .failure(for: UUID(), error: error.localizedDescription)
                }
                let decoded = try JSONDecoder().decode(CommandResponseMessage.self, from: JSONEncoder().encode(wireMessage))
                guard decoded.success, let workflow = decoded.agentWorkflow, let remote = workflow.remoteWorkflow else {
                    throw AgentWorkflowError(decoded.error ?? "Participant Host rejected the delegated workflow request.")
                }
                return try RemoteAgentWorkflowTransport.decodeControlInvocationResponse(remote)
            },
            provisionRole: { _, req in
                let res = try await runtimeB.handle(.provisionRole(req), caller: callerA)
                return AgentWorkflowProvisionedResult(instance: try #require(res.provisionedInstance), launchedModelSelection: res.launchedModelSelection)
            },
            verifyCandidate: { _, pid, dir, manifest in
                _ = try await runtimeB.handle(.verifyCandidate(roomID: pid, directory: dir, manifestText: manifest), caller: callerA)
            }
        )

        let submissionsA = RecordedSubmissions()
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(
                inspect: { _ in instA },
                prepare: { _, _ in },
                write: { inv, inst in await submissionsA.record(agentID: inst.agentID, text: inv.delivery.input.text) }
            ),
            remote: peerClientA,
            now: { clock.value }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClientA,
            verifyRoomMembership: { pid, required in
                let allowed: Set<AgentID> = pid == projectP
                    ? [instA.agentID, instBP.agentID]
                    : [instA.agentID, instBQ.agentID]
                for m in required where !allowed.contains(m.agentID) {
                    throw AgentWorkflowError("Agent does not belong to Project.")
                }
            },
            roomCatalogProvider: { pid in
                let remote = try await peerClientA.catalog(hostB, pid, nil)
                return AgentWorkflowRoomCatalog(
                    roomID: pid,
                    instances: [instA] + (remote.instances ?? []),
                    hosts: [
                        .init(hostID: hostA, hostName: "Mac A", isConnected: true, isAuthorized: true),
                        .init(hostID: hostB, hostName: "Mac B", isConnected: true, isAuthorized: true),
                    ]
                )
            },
            now: { clock.value }
        )

        // #14: `save` rejects binding an Agent from Project Q inside a Project P workflow!
        let roleB = UUID()
        let roleA = UUID()
        let stepB = AgentWorkflowNode(
            name: "RemoteB",
            agentInstanceID: roleB,
            input: .init(text: "Inspect image", attachmentIDs: [attachmentID]),
            completion: .explicit,
            modelSelection: AgentModelSelection(model: "gpt-5.4", effort: "high")
        )
        let stepA = AgentWorkflowNode(name: "LocalA", agentInstanceID: roleA, input: .init(text: "Finalize"))
        var badSaveDef = AgentWorkflowDefinition(
            name: "Bad Save",
            hostID: hostA,
            nodes: [stepB, stepA],
            edges: [AgentWorkflowEdge(source: stepB.id, target: stepA.id)],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B"), .init(agentInstanceID: roleA, name: "A")]
        )
        badSaveDef.usesRoles = true
        badSaveDef.agentTargets = [roleB: instBQ.target, roleA: instA.target]
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.save(badSaveDef, expectedRevision: nil)
        }

        // #15: Starting with a moved-out Agent returns structured `startRejection`, NOT generic error!
        var goodDef = badSaveDef
        goodDef.name = "B to A Multi-turn"
        goodDef.agentTargets = [roleA: instA.target]
        let savedDef = try await serviceA.save(goodDef, expectedRevision: nil)

        let rejectStartResp = try await serviceA.handle(
            ManageAgentWorkflows(
                .start(
                    definitionID: savedDef.id,
                    expectedRevision: savedDef.revision,
                    requestID: UUID(),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    roleBindings: [roleB: instBQ.target, roleA: instA.target],
                    startRoomID: projectP
                ),
                expectedHostID: hostA,
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            )
        )
        #expect(rejectStartResp.startRejection != nil)

        // Start real B -> A workflow (with PNG attachment + modelSelection + explicit completion on B!)
        let runID = UUID()
        _ = try await serviceA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: runID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: instBP.target, roleA: instA.target],
            startRoomID: projectP
        )

        // #9: Refreshing Project Q's catalog on Host B MUST NOT wipe Project P's running remote Agent!
        _ = try await serviceA.handle(
            ManageAgentWorkflows(.roomCatalog(roomID: projectQ), expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        )
        let afterQCatalog = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(afterQCatalog.instances.first(where: { $0.agentID == instBP.agentID })?.readiness == .ready)

        // Wait for Step B dispatch -> verify image staged + model configured (#7)
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == stepB.id })?.status == .awaitingAcceptance
        }
        let callB = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first { $0.nodeID == stepB.id })
        #expect(submittedImageCount.value == 1)
        #expect(configuredModels.value == [AgentModelSelection(model: "gpt-5.4", effort: "high")])

        // T1 submitted on B -> verify delegated `workflow.attachments` RPC works via PluginIngressPeer (#7)
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: instBP.conversationID,
                state: .working,
                tmuxPane: instBP.paneID,
                workflow: PluginWorkflowEvent(kind: .submitted, nativeTurnID: "T1", transcriptPath: "/tmp/t1.jsonl", text: callB.delivery.input.text)
            ),
            peer: peerB
        ))
        let attResp = await agentServiceB.handle(
            JSONRPCRequest(id: "att-1", method: "workflow.attachments", params: ["invocationId": .string(callB.id.uuidString)]),
            peer: peerB
        )
        #expect(attResp.error == nil)

        // Round 7 & 8 #1: Host B's sole role legitimately `cd`s `/work/bp` -> `/work/bp-switched` while T1 is running.
        // Over the production-equivalent `CommandResponseMessage` wire path:
        // 1. Final inspect drift MUST block remote `checkInStep` (0 writes) AND roll back check-in state so immediate retry succeeds.
        // 2. A dropped reply after Host B writes MUST NOT roll back `checkInPending`, blocking blind duplicate resends.
        try await serviceA.reconcileRemoteRuns()
        liveBPDirBox.setValue("/work/bp-switched")
        let beforeCheckInCount = controlPromptCount.value
        #expect(submittedDirs.value == ["/work/bp"])
        let runDuringT1 = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        inspectBPDirOverrideBox.setValue("/work/bp-drifted-at-checkin")
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await serviceA.checkInStep(runID: runID, invocationID: callB.id, expectedRevision: runDuringT1.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount)
        #expect(submittedDirs.value == ["/work/bp"])
        let runAfterDriftedCheckIn = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let callAfterDriftedCheckIn = try #require(runAfterDriftedCheckIn.invocations.first { $0.id == callB.id })
        #expect(callAfterDriftedCheckIn.checkInPending != true)
        #expect(callAfterDriftedCheckIn.pendingCheckInPrompt == nil)
        #expect((callAfterDriftedCheckIn.checkInCount ?? 0) == 0)

        // Bugfix Round 1 #3: Return-value `.unavailable` and thrown `AgentWorkflowInspectionUnavailable`
        // during remote `checkInStep` MUST roll back check-in state cleanly with 0 writes over the wire path.
        inspectBPDirOverrideBox.setValue(nil)
        inspectBPReadinessOverrideBox.setValue(.unavailable)
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await serviceA.checkInStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterDriftedCheckIn.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount)
        let runAfterUnavailableCheckIn = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let callAfterUnavailableCheckIn = try #require(runAfterUnavailableCheckIn.invocations.first { $0.id == callB.id })
        #expect(callAfterUnavailableCheckIn.checkInPending != true)
        #expect(callAfterUnavailableCheckIn.pendingCheckInPrompt == nil)
        #expect((callAfterUnavailableCheckIn.checkInCount ?? 0) == 0)

        inspectBPReadinessOverrideBox.setValue(nil)
        inspectBPThrowsUnavailableBox.setValue(true)
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await serviceA.checkInStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterUnavailableCheckIn.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount)
        let runAfterThrownCheckIn = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let callAfterThrownCheckIn = try #require(runAfterThrownCheckIn.invocations.first { $0.id == callB.id })
        #expect(callAfterThrownCheckIn.checkInPending != true)
        #expect((callAfterThrownCheckIn.checkInCount ?? 0) == 0)

        inspectBPThrowsUnavailableBox.setValue(false)
        _ = try await serviceA.checkInStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterThrownCheckIn.revision)
        #expect(controlPromptCount.value == beforeCheckInCount + 1)
        #expect(submittedDirs.value == ["/work/bp", "/work/bp-switched"])

        // Advance past the 30s manual check-in throttle and drop the wire reply after Host B writes:
        // Coordinator A receives a plain `AgentWorkflowError` and MUST keep `checkInPending == true`
        // so an immediate duplicate check-in is blocked with 0 extra writes.
        clock.withValue { $0 = $0.addingTimeInterval(60) }
        dropControlReplyOnce.setValue(true)
        let runBeforeDroppedCheckIn = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.checkInStep(runID: runID, invocationID: callB.id, expectedRevision: runBeforeDroppedCheckIn.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 2)
        #expect(submittedDirs.value == ["/work/bp", "/work/bp-switched", "/work/bp-switched"])
        let runAfterDroppedCheckIn = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let callAfterDroppedCheckIn = try #require(runAfterDroppedCheckIn.invocations.first { $0.id == callB.id })
        #expect(callAfterDroppedCheckIn.checkInPending == true)
        #expect(callAfterDroppedCheckIn.checkInCount == 2)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.checkInStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterDroppedCheckIn.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 2)

        // #5: T1 stops WITHOUT complete-step -> Coordinator reconciles stopped T1 -> `remindStep` sends remote controlInvocation!
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: instBP.conversationID,
                state: .idle,
                tmuxPane: instBP.paneID,
                workflow: PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "T1", transcriptPath: "/tmp/t1.jsonl", text: "Need follow up")
            ),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let runAfterT1Stop = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runAfterT1Stop.invocations.first(where: { $0.id == callB.id })?.stepTurn?.stopped == true)

        // #4: Repeated polling of the stopped explicit step (before T2) must NOT bump `run.revision`!
        let revAfterFirstT1Stop = runAfterT1Stop.revision
        try await serviceA.reconcileRemoteRuns()
        let runAfterSecondT1Stop = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runAfterSecondT1Stop.revision == revAfterFirstT1Stop)

        // Round 7 & 8 #1: Final inspect drift blocks remote `remindStep` (0 writes) AND rolls back
        // `continuationTurnID` over the real wire path; aligned inspect at `/work/bp-switched` succeeds!
        inspectBPDirOverrideBox.setValue("/work/bp-drifted-at-remind")
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await serviceA.remindStep(runID: runID, invocationID: callB.id, expectedRevision: revAfterFirstT1Stop)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 2)
        #expect(submittedDirs.value == ["/work/bp", "/work/bp-switched", "/work/bp-switched"])
        let runAfterDriftedRemind = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runAfterDriftedRemind.invocations.first(where: { $0.id == callB.id })?.continuationTurnID == nil)

        // Bugfix Round 1 #3: Return-value `.unavailable` and thrown `AgentWorkflowInspectionUnavailable`
        // during remote `remindStep` MUST roll back `continuationTurnID` cleanly with 0 writes over wire.
        inspectBPDirOverrideBox.setValue(nil)
        inspectBPReadinessOverrideBox.setValue(.unavailable)
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await serviceA.remindStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterDriftedRemind.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 2)
        let runAfterUnavailableRemind = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runAfterUnavailableRemind.invocations.first(where: { $0.id == callB.id })?.continuationTurnID == nil)

        inspectBPReadinessOverrideBox.setValue(nil)
        inspectBPThrowsUnavailableBox.setValue(true)
        await #expect(throws: AgentWorkflowInputNotWritten.self) {
            _ = try await serviceA.remindStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterUnavailableRemind.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 2)
        let runAfterThrownRemind = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runAfterThrownRemind.invocations.first(where: { $0.id == callB.id })?.continuationTurnID == nil)

        inspectBPThrowsUnavailableBox.setValue(false)
        _ = try await serviceA.remindStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterThrownRemind.revision)
        #expect(controlPromptCount.value == beforeCheckInCount + 3)
        #expect(submittedDirs.value == ["/work/bp", "/work/bp-switched", "/work/bp-switched", "/work/bp-switched"])

        // Round 8 #1: T2 stops WITHOUT complete-step, then remote `remindStep` writes on Host B
        // and drops its reply over the wire: `continuationTurnID` MUST stay `"T2"` so a duplicate
        // reminder is blocked with 0 extra writes.
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: instBP.conversationID,
                state: .working,
                tmuxPane: instBP.paneID,
                workflow: PluginWorkflowEvent(kind: .submitted, nativeTurnID: "T2", transcriptPath: "/tmp/t2.jsonl", text: "Continue")
            ),
            peer: peerB
        ))
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: instBP.conversationID,
                state: .idle,
                tmuxPane: instBP.paneID,
                workflow: PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "T2", transcriptPath: "/tmp/t2.jsonl", text: "Still verifying")
            ),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let runAfterT2Stop = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        dropControlReplyOnce.setValue(true)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.remindStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterT2Stop.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 4)
        #expect(submittedDirs.value == ["/work/bp", "/work/bp-switched", "/work/bp-switched", "/work/bp-switched", "/work/bp-switched"])
        let runAfterDroppedRemind = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runAfterDroppedRemind.invocations.first(where: { $0.id == callB.id })?.continuationTurnID == "T2")
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.remindStep(runID: runID, invocationID: callB.id, expectedRevision: runAfterDroppedRemind.revision)
        }
        #expect(controlPromptCount.value == beforeCheckInCount + 4)

        // T3 submitted -> complete-step -> T3 Stop -> Coordinator reconciles T3 and advances to local Step A (#5)!
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: instBP.conversationID,
                state: .working,
                tmuxPane: instBP.paneID,
                workflow: PluginWorkflowEvent(kind: .submitted, nativeTurnID: "T3", transcriptPath: "/tmp/t3.jsonl", text: "Continue")
            ),
            peer: peerB
        ))
        let completeT3 = await agentServiceB.handle(
            JSONRPCRequest(id: "cs-3", method: "workflow.completeStep", params: ["invocationId": .string(callB.id.uuidString)]),
            peer: peerB
        )
        #expect(completeT3.error == nil)
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(
                pluginID: "codex",
                sessionID: instBP.conversationID,
                state: .idle,
                tmuxPane: instBP.paneID,
                workflow: PluginWorkflowEvent(kind: .stopCandidate, nativeTurnID: "T3", transcriptPath: "/tmp/t3.jsonl", text: "Verified on T3")
            ),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()

        // Step A (local final step) dispatches and completes locally!
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == stepA.id })?.status == .awaitingAcceptance
        }
        let callA = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first { $0.nodeID == stepA.id })
        try await runnerA.accepted(runID: runID, invocationID: callA.id, instance: instA, nativeTurnID: "turn-a-final", transcriptPath: "/tmp/af.jsonl")
        try await runnerA.succeeded(
            runID: runID,
            result: AgentWorkflowResult(invocationID: callA.id, nativeTurnID: "turn-a-final", text: "All done locally", completedAt: now),
            instance: instA
        )
        _ = peerA

        // #8: B -> A completed locally with 0 active runs left!
        // First `checkActiveRuns()` hits transient release failure -> reservation stays queued;
        // Second `checkActiveRuns()` retries BEFORE early return and releases Host B's reservation!
        try await serviceA.checkActiveRuns()
        #expect(gateB.isWorkflowReserved(instBP.agentID))
        try await serviceA.checkActiveRuns()
        #expect(!gateB.isWorkflowReserved(instBP.agentID))

        // #19 / R9 / D1: Legacy v16 client (no roomWorkflowVersion, no workflowEnhancementsVersion)
        // still sees Room-agnostic custom definitions (while built-ins and enhanced configs stay hidden),
        // and hides actual cross-Host runs across list/detail/delete endpoints.
        let legacyDefs = try await serviceA.handle(ManageAgentWorkflows(
            .definitions(offset: 0),
            expectedHostID: hostA,
            roomWorkflowVersion: nil,
            workflowEnhancementsVersion: nil
        ))
        #expect(legacyDefs.definitions?.items.map(\.id) == [savedDef.id])
        let legacyRuns = try await serviceA.handle(ManageAgentWorkflows(
            .runs(offset: 0),
            expectedHostID: hostA,
            roomWorkflowVersion: nil,
            workflowEnhancementsVersion: nil
        ))
        #expect(legacyRuns.runs?.items.isEmpty == true)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(ManageAgentWorkflows(.run(runID), expectedHostID: hostA, roomWorkflowVersion: nil))
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(ManageAgentWorkflows(.deleteRun(runID, expectedRevision: 1), expectedHostID: hostA, roomWorkflowVersion: nil))
        }

        await runnerA.shutdown()
    }

    @Test("Moving pending Agent B out of Project mid-run lets A->B complete while blocking new starts (#1/#9)")
    func movingPendingAgentMidRunCompletesExistingRunAndBlocksNewStart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-move-pending-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let paneA = UUID()
        let paneB = UUID()
        let (_, rtA) = makePeer(pid: 801)
        let (peerB, rtB) = makePeer(pid: 802)
        let obsA = makeObservation(pid: 801, runtimeID: rtA, paneID: "%1", paneUUID: paneA, displayName: "Dev A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 802, runtimeID: rtB, paneID: "%1", paneUUID: paneB, displayName: "Rev B", workingDirectory: "/work/b")

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let instB = try await storeB.reconcile([obsB])[0]

        let membersP = MembershipBox(members: [
            WorkspaceRoomMember(hostID: hostA, paneID: paneA),
            WorkspaceRoomMember(hostID: hostB, paneID: paneB),
        ])
        let submissions = RecordedSubmissions()
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")
        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("b-tmp"),
            isAuthorized: { _, pid in pid == projectP },
            roomMembers: { pid in pid == projectP ? await membersP.allMembers() : [] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { live, file, _, beforeWrite, _ in
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                try beforeWrite { }
                await submissions.record(agentID: live.agentID, text: text)
            },
            verifyReplyOverride: { event, _ in event.text },
            now: { now }
        )
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
            },
            releaseReservation: { _, runID in
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in
                try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation)
            },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(
                inspect: { _ in instA },
                prepare: { _, _ in },
                write: { inv, inst in await submissions.record(agentID: inst.agentID, text: inv.delivery.input.text) }
            ),
            remote: peerClient,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { pid, required in
                guard pid == projectP else { throw AgentWorkflowError("Wrong project") }
                for m in required where !(await membersP.contains(m)) {
                    throw AgentWorkflowError("Moved out")
                }
            },
            now: { now }
        )

        let roleA = UUID()
        let roleB = UUID()
        let n1 = AgentWorkflowNode(name: "A", agentInstanceID: roleA, input: .init(text: "Step 1"))
        let n2 = AgentWorkflowNode(name: "B", agentInstanceID: roleB, input: .init(text: "Step 2"))
        var def = AgentWorkflowDefinition(
            name: "Move Before B",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: roleA, name: "A"), .init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleA: instA.target, roleB: instB.target],
            startRoomID: projectP
        )

        // Wait for Step 1 to dispatch on A (Step 2 on B has NOT run yet!)
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == n1.id })?.status == .awaitingAcceptance
        }
        let call1 = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first { $0.nodeID == n1.id })

        // Move Agent B OUT of Project P BEFORE Step 1 completes (and also refresh Project P catalog)!
        await membersP.remove(WorkspaceRoomMember(hostID: hostB, paneID: paneB))
        let postMoveCatalog = try await runtimeB.handle(.catalog(roomID: projectP), caller: callerA)
        #expect(postMoveCatalog.instances?.isEmpty == true)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [])

        // Complete Step 1 -> Step 2 on B MUST still inspect, dispatch, and succeed via run-scoped snapshot!
        try await runnerA.accepted(runID: runID, invocationID: call1.id, instance: instA, nativeTurnID: "tA", transcriptPath: "/tmp/ta.jsonl")
        try await runnerA.succeeded(runID: runID, result: .init(invocationID: call1.id, nativeTurnID: "tA", text: "A done", completedAt: now), instance: instA)

        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == n2.id })?.status == .awaitingAcceptance
        }
        let call2 = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first { $0.nodeID == n2.id })
        #expect(await submissions.count(for: instB.agentID) == 1)

        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "tB", transcriptPath: "/tmp/tb.jsonl", text: "Step 2")),
            peer: peerB
        ))
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .idle, tmuxPane: instB.paneID, workflow: .init(kind: .stopCandidate, nativeTurnID: "tB", transcriptPath: "/tmp/tb.jsonl", text: "B done")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let doneRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(doneRun.status == .completed)
        #expect(doneRun.invocations.first(where: { $0.id == call2.id })?.result?.text == "B done")

        // New start using moved-out Agent B MUST still fail!
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            )
        }
        await runnerA.shutdown()
    }

    @Test("Revoking delegation mid-provision blocks launch and post-revoke reservation recreation (#2), and failed Project bind pauses Run (#6b)")
    func revokeMidProvisionAndFailedBindPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-prov-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 811)
        let obsB = makeObservation(pid: 811, runtimeID: rtB, paneID: "%1", displayName: "Auto B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        // 1. Revoke while suspended before `verifyBeforeLaunch` -> launch count MUST remain 0!
        let allowed = AllowedProjectsBox(allowed: [projectP])
        let entered = LockIsolated(false)
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let launchCount = LockIsolated(0)

        let runtimeRevoke = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("tmp1"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { _ in [] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, trustAuth, verifyBeforeLaunch, _ in
                entered.setValue(true)
                for await _ in release.stream {
                    break
                }
                #expect(throws: AgentWorkflowError.self) {
                    try trustAuth.perform { }
                }
                try await verifyBeforeLaunch()
                launchCount.withValue { $0 += 1 }
                return AgentWorkflowProvisionedResult(instance: instB, launchedModelSelection: nil)
            },
            now: { now }
        )

        let runRevoked = UUID()
        let roleID = UUID()
        let provReq = RemoteWorkflowProvisionRequest(
            roomID: projectP,
            runID: runRevoked,
            roleID: roleID,
            roleName: "Auto",
            spec: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/b", hostID: hostB),
            record: AgentWorkflowProvisionedRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/b", startedAt: now, hostID: hostB),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            resolvedWorkingDirectory: "/work/b"
        )
        let provTask = Task {
            try await runtimeRevoke.handle(.provisionRole(provReq), caller: callerA)
        }
        try await waitUntil { entered.value }
        await allowed.revokeAll()
        try await delegatedB.revokeCoordinator(pairID: callerA.pairID)
        release.continuation.yield()
        release.continuation.finish()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await provTask.value
        }
        #expect(launchCount.value == 0)

        // Post-revoke `addReservedAgent` MUST NOT recreate reservation for `runRevoked`!
        await #expect(throws: AgentWorkflowError.self) {
            try await delegatedB.addReservedAgent(
                instB.agentID,
                runID: runRevoked,
                coordinatorPairID: callerA.pairID,
                roomID: projectP,
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                isStillAuthorized: true
            )
        }
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)

        // 2. #6b: Bind to Project fails after creating Agent -> throws, does NOT reserve on Host B!
        let runtimeBindFail = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("tmp2"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [] },
            bindProvisionedMember: { _, _ in
                throw AgentWorkflowError("Project bind failed (offline).")
            },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, verifyBeforeLaunch, _ in
                try await verifyBeforeLaunch()
                return AgentWorkflowProvisionedResult(instance: instB, launchedModelSelection: nil)
            },
            now: { now }
        )
        let runBindFail = UUID()
        var req2 = provReq
        req2 = RemoteWorkflowProvisionRequest(
            roomID: projectP,
            runID: runBindFail,
            roleID: roleID,
            roleName: "Auto",
            spec: provReq.spec,
            record: provReq.record,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            resolvedWorkingDirectory: "/work/b"
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtimeBindFail.handle(.provisionRole(req2), caller: callerA)
        }
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)
    }

    @Test("Participant .running -> .uncertain pauses Coordinator with recoverable retry action (#4)")
    func participantRunningUncertainReconcilesToCoordinatorPausedAndRecoverable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-uncertain-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (peerB, rtB) = makePeer(pid: 821)
        let obsB = makeObservation(pid: 821, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        // Production runtime (no verifyReplyOverride): missing transcript forces `.running -> .uncertain`
        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { _, runID in _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClient,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "RemoteStep", agentInstanceID: roleB, input: .init(text: "Audit"))
        var def = AgentWorkflowDefinition(
            name: "Uncertain Sync",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: projectP
        )
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first?.status == .awaitingAcceptance
        }
        let callID = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first?.id)

        // Step 1: B accepts T1 -> Coordinator reconciles to `.running`!
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "T1", transcriptPath: "/missing/t1.jsonl", text: "Audit")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let runningOnA = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runningOnA.status == .running)
        #expect(runningOnA.invocations.first(where: { $0.id == callID })?.status == .running)

        // Step 2: B receives Stop with missing transcript -> B enters `.uncertain` -> Coordinator reconciles to `.paused` + `.uncertain`!
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .idle, tmuxPane: instB.paneID, workflow: .init(kind: .stopCandidate, nativeTurnID: "T1", transcriptPath: "/missing/t1.jsonl", text: "Raw")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let runResp = try await serviceA.handle(
            ManageAgentWorkflows(.run(runID), expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        )
        #expect(runResp.run?.summary.status == .paused)
        #expect(runResp.recoverableUncertainInvocationIDs == [callID])
        let pausedOnA = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(pausedOnA.invocations.first(where: { $0.id == callID })?.status == .uncertain)

        // #4: Repeated polling of the same `.uncertain` snapshot must be idempotent (zero revision bump)!
        let revBeforeSecondPoll = pausedOnA.revision
        try await serviceA.reconcileRemoteRuns()
        let afterSecondPoll = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(afterSecondPoll.revision == revBeforeSecondPoll)
        #expect(afterSecondPoll.status == .paused)

        await runnerA.shutdown()
    }

    @Test("Multi-chunk upload paused mid-flight aborts remote dispatch (#7a) and cleans up attachment files (#7b)")
    func midUploadPauseBlocksDispatchAndAttachmentFilesAreCleanedUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-att-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 831)
        let obsB = makeObservation(pid: 831, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let tempDirB = root.appendingPathComponent("b-tmp")
        let attachmentsRootB = tempDirB.appendingPathComponent("staged-attachments", isDirectory: true)
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: tempDirB,
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        // Create a real multi-chunk (> 64 KiB) PNG attachment on Coordinator A
        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let width = 256
        let height = 256
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ))
        if let base = bitmap.bitmapData {
            var state: UInt64 = 0x1234_5678_9ABC_DEF0
            for idx in 0..<(width * height * 4) {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                base[idx] = UInt8(truncatingIfNeeded: state >> 56)
            }
        }
        let bigPNG = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(bigPNG.count > AgentWorkflowWire.attachmentChunkBytes)
        let sha = SHA256.hash(data: bigPNG).map { String(format: "%02x", $0) }.joined()
        let attID = UUID()
        _ = try await storeA.uploadAttachment(.image(id: attID, name: "large.png", mediaType: "image/png", data: bigPNG, sha256: sha))

        let firstChunkSent = LockIsolated(false)
        let resumeAfterPause = AsyncStream<Void>.makeStream()
        defer { resumeAfterPause.continuation.finish() }
        let dispatchCount = LockIsolated(0)
        let chunkCount = LockIsolated(0)

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { _, runID in _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA) },
            stageAttachmentChunk: { _, chunk in
                let result = try await runtimeB.handle(.stageAttachmentChunk(chunk), caller: callerA).stagedAttachmentComplete ?? false
                let n = chunkCount.withValue { val -> Int in
                    val += 1
                    return val
                }
                if n == 1 {
                    firstChunkSent.setValue(true)
                    for await _ in resumeAfterPause.stream {
                        break
                    }
                }
                return result
            },
            dispatchInvocation: { _, req in
                dispatchCount.withValue { $0 += 1 }
                return try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation)
            },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClient,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])

        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "ImageStep", agentInstanceID: roleB, input: .init(text: "Analyze", attachmentIDs: [attID]))
        var def = AgentWorkflowDefinition(
            name: "Upload Pause",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        let started = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: projectP
        )

        // Wait until first chunk hits Host B, then pause Run on Coordinator A!
        try await waitUntil { firstChunkSent.value }
        let currentRev = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.pause(runID: runID, expectedRevision: currentRev)
        resumeAfterPause.continuation.yield()
        resumeAfterPause.continuation.finish()

        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.status == .paused && run?.invocations.first?.status == .pending
        }
        // #7a: Dispatch MUST NOT have been called after pausing mid-upload!
        #expect(dispatchCount.value == 0)

        // #7b: Ending the Run releases reservation and deletes partial staged attachment directory on Host B!
        let pausedRev = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.end(runID: runID, expectedRevision: pausedRev)
        let remainingDirs = (try? FileManager.default.contentsOfDirectory(at: attachmentsRootB, includingPropertiesForKeys: nil)) ?? []
        #expect(remainingDirs.isEmpty)
        _ = started
        await runnerA.shutdown()
    }

    @Test("Lost-reply reserve rolls back (#8a), expired ended Run releases Participant (#8b), and Renew & Continue renews Host B (#5)")
    func lostReplyRollbackExpiredEndReleaseAndRenewResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-rel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = LockIsolated(now)
        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (peerB, rtB) = makePeer(pid: 841)
        let obsB = makeObservation(pid: 841, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { clock.value })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { clock.value })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("b-tmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            verifyReplyOverride: { event, _ in event.text },
            now: { clock.value }
        )

        let dropReserveReplyOnce = LockIsolated(true)
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                // Host B persists reservation first...
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
                // ...then simulate dropped response back to Coordinator A (#8a)!
                let drop = dropReserveReplyOnce.withValue { flag -> Bool in
                    if flag { flag = false; return true }
                    return false
                }
                if drop {
                    throw AgentWorkflowError("Simulated lost reserve reply")
                }
            },
            releaseReservation: { _, runID in _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClient,
            now: { clock.value }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { clock.value }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { clock.value }
        )
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let roleB = UUID()
        let step1 = AgentWorkflowNode(name: "S1", agentInstanceID: roleB, input: .init(text: "First"))
        let step2 = AgentWorkflowNode(name: "S2", agentInstanceID: roleB, input: .init(text: "Second"))
        var def = AgentWorkflowDefinition(
            name: "Lifecycle",
            hostID: hostA,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)

        // #8a: First start loses reserve reply -> Host B MUST be rolled back immediately!
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: clock.value.addingTimeInterval(600),
                roleBindings: [roleB: instB.target],
                startRoomID: projectP
            )
        }
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: clock.value).isEmpty)

        // #5: Start succeeds -> pause -> advance clock PAST expiry -> Renew & Continue updates Host B too!
        let runID = UUID()
        let initialExp = clock.value.addingTimeInterval(600)
        _ = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: initialExp,
            roleBindings: [roleB: instB.target],
            startRoomID: projectP
        )
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == step1.id })?.status == .awaitingAcceptance
        }
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "T1", transcriptPath: "/tmp/t1.jsonl", text: "First")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let revBeforePause = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.pause(runID: runID, expectedRevision: revBeforePause)

        // Advance past expiry (700s > 600s)
        clock.withValue { $0 = $0.addingTimeInterval(700) }
        let renewedExp = clock.value.addingTimeInterval(1_800)
        let revBeforeRenew = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.resume(runID: runID, expectedRevision: revBeforeRenew, authorizationExpiresAt: renewedExp)

        // Verify Host B's reservation expiry was extended and Step 1 -> Step 2 can dispatch!
        let bRes = try #require(try await delegatedB.snapshot().reservations[runID])
        #expect(bRes.authorizationExpiresAt == renewedExp)

        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .idle, tmuxPane: instB.paneID, workflow: .init(kind: .stopCandidate, nativeTurnID: "T1", transcriptPath: "/tmp/t1.jsonl", text: "S1 done")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first(where: { $0.nodeID == step2.id })?.status == .awaitingAcceptance
        }
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "T2", transcriptPath: "/tmp/t2.jsonl", text: "Second")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()

        // #8b: Advance PAST renewed expiry while Step 2 is still `.running` on Host B,
        // let Runner deterministically observe expiry, then end Run on A!
        clock.withValue { $0 = $0.addingTimeInterval(2_000) }
        await runnerA.schedule(runID: runID)
        try await waitUntil {
            (try? await storeA.snapshot().runs.first { $0.id == runID }?.status) == .paused
        }
        let revBeforeEnd = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.end(runID: runID, expectedRevision: revBeforeEnd)
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: clock.value).isEmpty)

        await runnerA.shutdown()
    }

    @Test("Cross-Host exit-loop, remote sessionDirectories resolution (#6a), multi-pane drag guard (#17), and legacy batch ack isolation (#19)")
    @MainActor
    func crossHostExitLoopDirectoryContextDragGuardAndLegacyBatchAck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-misc-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. #17: Multi-pane drag safety in MacWorkspaceRoomRouteResolver
        let hostUUID = UUID()
        let paneA = UUID()
        let paneB = UUID()
        let projectDragA = WorkbenchTabDrag(
            workspaceID: nil,
            hostID: "pair-1",
            sessionName: "main",
            tab: .window("win-1"),
            agentID: AgentID(hostID: hostUUID, paneID: paneA)
        )
        #expect(
            MacWorkspaceRoomRouteResolver.resolveDraggedAgent(
                projectDragA,
                allowsHost: true,
                expectedHostUUID: hostUUID,
                windowPaneIDs: [paneA, paneB]
            ) == .resolved(AgentID(hostID: hostUUID, paneID: paneA))
        )
        let ambiguousRoomDrag = WorkbenchTabDrag(
            workspaceID: nil,
            hostID: "pair-1",
            sessionName: "main",
            tab: .window("win-1")
        )
        #expect(
            MacWorkspaceRoomRouteResolver.resolveDraggedAgent(
                ambiguousRoomDrag,
                allowsHost: true,
                expectedHostUUID: hostUUID,
                windowPaneIDs: [paneA, paneB]
            ) == .ambiguousMultiPane
        )
        #expect(
            MacWorkspaceRoomRouteResolver.resolveDraggedAgent(
                ambiguousRoomDrag,
                allowsHost: true,
                expectedHostUUID: hostUUID,
                windowPaneIDs: [paneA]
            ) == .resolved(AgentID(hostID: hostUUID, paneID: paneA))
        )

        // 2. #6a: Delegated provisioning context preserves resolved directory & followed session
        let remoteHost = UUID()
        let remoteSessionID = UUID()
        let remoteSessionIdentity = WorkspacePaneIdentity(serverID: "srv-b", sessionID: remoteSessionID, windowID: UUID(), paneID: UUID())
        let remotePane = PaneInfo(
            paneId: "%1",
            target: "backend:0.0",
            sessionName: "backend",
            windowIndex: 0,
            paneIndex: 0,
            command: "zsh",
            currentPath: "/Users/bob/backend",
            width: 80,
            height: 24,
            isActive: true,
            windowName: "api",
            workspaceIdentity: remoteSessionIdentity
        )
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let roleID = UUID()
            // Case A: `.newRoom` with Coordinator-resolved workflow default directory
            let newRoomReq = RemoteWorkflowProvisionRequest(
                roomID: UUID(),
                runID: UUID(),
                roleID: roleID,
                roleName: "RemoteAuto",
                spec: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, hostID: remoteHost),
                record: AgentWorkflowProvisionedRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/Users/bob/repo", startedAt: now, hostID: remoteHost),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                resolvedWorkingDirectory: "/Users/bob/repo"
            )
            let newCtx = coordinator.makeDelegatedProvisioningContext(newRoomReq, localHostID: remoteHost, panes: [remotePane])
            let newTarget = try? coordinator.resolveWorkflowLaunchDestination(run: newCtx.run, roleID: roleID, roleName: "RemoteAuto", spec: newCtx.spec, panes: [remotePane])
            #expect(newTarget?.workingDirectory == "/Users/bob/repo")
            #expect(newTarget?.session == nil)

            // Case B: `.followBoundRole` targeting a same-Host session on Host B resolves that session
            let followSameHostReq = RemoteWorkflowProvisionRequest(
                roomID: UUID(),
                runID: UUID(),
                roleID: roleID,
                roleName: "FollowB",
                spec: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .followBoundRole, hostID: remoteHost),
                record: AgentWorkflowProvisionedRole(roleID: roleID, creationID: UUID(), pluginID: "codex", workingDirectory: "/Users/bob/backend", startedAt: now, hostID: remoteHost),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                resolvedWorkingDirectory: "/Users/bob/backend",
                followedSession: AgentWorkflowSessionReference(remoteSessionIdentity)
            )
            let followCtx = coordinator.makeDelegatedProvisioningContext(followSameHostReq, localHostID: remoteHost, panes: [remotePane])
            let followTarget = try? coordinator.resolveWorkflowLaunchDestination(run: followCtx.run, roleID: roleID, roleName: "FollowB", spec: followCtx.spec, panes: [remotePane])
            #expect(followTarget?.session?.sessionName == "backend")
            #expect(followTarget?.workingDirectory == "/Users/bob/backend")
        }

        // 3. #19: Legacy v16 client `acknowledgeCompletedNotifications` skips genuinely cross-Host Runs!
        let hostA = UUID()
        let projectP = UUID()
        let (_, rtA) = makePeer(pid: 851)
        let obsA = makeObservation(pid: 851, runtimeID: rtA, paneID: "%1", displayName: "A", workingDirectory: "/work/a")
        let obsRemoteAck = makeObservation(pid: 852, runtimeID: "rt-rem-ack", paneID: "%2", displayName: "Remote", workingDirectory: "/work/b")
        let instRemoteAck = obsRemoteAck.instance(hostID: remoteHost, id: UUID())
        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("ack.json"), hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let runnerA = AgentWorkflowRunner(
            store: storeA,
            transport: AgentWorkflowTransport(inspect: { _ in instA }, prepare: { _, _ in }, write: { _, _ in }),
            now: { now },
            onFailure: { Issue.record("\($0)") }
        )
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { await runnerA.schedule(runID: $0) },
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let roleProjRemote = UUID()
        let nProjRemote = AgentWorkflowNode(name: "PR", agentInstanceID: roleProjRemote, input: .init(text: "PR"))
        var rawDefProj = AgentWorkflowDefinition(
            name: "CrossProj",
            hostID: hostA,
            nodes: [nProjRemote],
            edges: [],
            entryNodeID: nProjRemote.id,
            participants: [.init(agentInstanceID: roleProjRemote, name: "B")]
        )
        rawDefProj.usesRoles = true
        let defProj = try await serviceA.save(rawDefProj, expectedRevision: nil)
        _ = try await storeA.reconcileRemote(hostID: remoteHost, roomID: projectP, instances: [instRemoteAck])
        let projRun = try await storeA.start(
            definitionID: defProj.id,
            expectedRevision: defProj.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleProjRemote: instRemoteAck.target],
            startRoomID: projectP
        )
        #expect(projRun.isCrossHost)
        _ = try await storeA.update(runID: projRun.id) { execution in
            let call = try execution.prepareInvocation(nodeID: nProjRemote.id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: instRemoteAck, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: instRemoteAck, nativeTurnID: "tp", transcriptPath: "/tmp/tp.jsonl")
            _ = try execution.succeed(.init(invocationID: call.id, nativeTurnID: "tp", text: "Done cross-host", completedAt: now), instance: instRemoteAck, now: now)
        }

        let nReg = AgentWorkflowNode(name: "R", agentInstanceID: instA.id, input: .init(text: "R"))
        let defReg = try await serviceA.save(
            AgentWorkflowDefinition(name: "Reg", hostID: hostA, nodes: [nReg], edges: [], entryNodeID: nReg.id),
            expectedRevision: nil
        )
        let regRun = try await serviceA.start(
            definitionID: defReg.id,
            expectedRevision: defReg.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            startRoomID: projectP
        )
        #expect(!regRun.isCrossHost)
        try await waitUntil { (try? await storeA.snapshot().runs.first { $0.id == regRun.id }?.invocations.first?.status) == .awaitingAcceptance }
        let regCall = try #require(try await storeA.snapshot().runs.first { $0.id == regRun.id }?.invocations.first)
        try await runnerA.accepted(runID: regRun.id, invocationID: regCall.id, instance: instA, nativeTurnID: "tr", transcriptPath: "/tmp/tr.jsonl")
        try await runnerA.succeeded(runID: regRun.id, result: .init(invocationID: regCall.id, nativeTurnID: "tr", text: "Done R", completedAt: now), instance: instA)

        // Legacy v16 batch ack MUST acknowledge ONLY single-Host regRun and leave cross-Host projRun unread!
        let legacyAck = try await serviceA.handle(
            ManageAgentWorkflows(.acknowledgeCompletedNotifications(upToSequence: 999), expectedHostID: hostA, roomWorkflowVersion: nil)
        )
        #expect(legacyAck.acknowledgedNotificationCount == 1)
        let snapAfterLegacy = try await storeA.snapshot()
        #expect(snapAfterLegacy.notification(for: regRun.id)?.viewedAt != nil)
        #expect(snapAfterLegacy.notification(for: projRun.id)?.viewedAt == nil)

        // Modern v1 batch ack acknowledges the remaining cross-Host Room Run!
        let modernAck = try await serviceA.handle(
            ManageAgentWorkflows(.acknowledgeCompletedNotifications(upToSequence: 999), expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        )
        #expect(modernAck.acknowledgedNotificationCount == 1)
        #expect((try await storeA.snapshot()).notification(for: projRun.id)?.viewedAt != nil)

        // 4. #6a end-to-end: `AgentWorkflowService.start` resolves remote `.existingRoom` directory from remote `launchCatalog.sessions`
        let remoteRoomRef = AgentWorkflowSessionReference(remoteSessionIdentity)
        let peerWithSessions = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                RemoteWorkflowResponse(
                    instances: [],
                    homeDirectory: "/Users/bob",
                    launchCatalog: AgentWorkflowLaunchCatalog(
                        engines: [.init(id: "codex", name: "Codex")],
                        sessions: [.init(name: "backend", identity: remoteSessionIdentity, directory: "/Users/bob/backend")]
                    )
                )
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let roleAutoB = UUID()
        let serviceAutoDir = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { _ in },
            validateAutoCreateRoles: { _, _ in
                [roleAutoB: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024)]
            },
            remotePeerClient: peerWithSessions,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let nAuto = AgentWorkflowNode(name: "AutoExistingRoom", agentInstanceID: roleAutoB, input: .init(text: "Run"))
        var defAuto = AgentWorkflowDefinition(
            name: "Remote Existing Room Auto",
            hostID: hostA,
            nodes: [nAuto],
            edges: [],
            entryNodeID: nAuto.id,
            participants: [.init(agentInstanceID: roleAutoB, name: "AutoB")]
        )
        defAuto.usesRoles = true
        let remoteAutoSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .existingRoom,
            session: remoteRoomRef,
            workingDirectory: nil,
            hostID: remoteHost
        )
        let savedAuto = try await serviceAutoDir.save(defAuto, expectedRevision: nil)
        let startedAuto = try await serviceAutoDir.start(
            definitionID: savedAuto.id,
            expectedRevision: savedAuto.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [roleAutoB: remoteAutoSpec],
            startRoomID: projectP
        )
        #expect(startedAuto.pinnedAutoCreateDirectories?[roleAutoB] == "/Users/bob/backend")

        await runnerA.shutdown()
    }

    @Test("Cross-Host remote exit-loop and finish complete cleanly via Participant Host RPC (#20)")
    func crossHostExitLoopAndFinishEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-loop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (peerB, rtB) = makePeer(pid: 861)
        let obsB = makeObservation(pid: 861, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            verifyReplyOverride: { event, _ in event.text },
            now: { now }
        )
        let agentServiceB = AgentWorkflowAgentService(
            store: storeB,
            delegatedStore: delegatedB,
            inspect: { _ in instB },
            synchronizeEvents: { _ in },
            now: { now }
        )
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { _, runID in _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClient,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])

        // 1. Remote `exit-loop` advances from looping node -> after-loop finish node -> completes!
        let roleB = UUID()
        let reviewNode = AgentWorkflowNode(name: "Review", agentInstanceID: roleB, input: .init(text: "Review"), completion: .explicit)
        let deliverNode = AgentWorkflowNode(name: "Deliver", agentInstanceID: roleB, input: .init(text: "Deliver"), allowsFinish: true, completion: .explicit)
        var loopDef = AgentWorkflowDefinition(
            name: "Remote Loop Exit",
            hostID: hostA,
            nodes: [reviewNode, deliverNode],
            edges: [AgentWorkflowEdge(source: reviewNode.id, target: deliverNode.id)],
            entryNodeID: reviewNode.id,
            loop: AgentWorkflowLoop(finalNodeID: reviewNode.id, maximumRounds: 5, entryNodeID: reviewNode.id, exitNodeID: deliverNode.id),
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        loopDef.usesRoles = true
        let savedLoop = try await serviceA.save(loopDef, expectedRevision: nil)
        let loopRunID = UUID()
        _ = try await serviceA.start(
            definitionID: savedLoop.id,
            expectedRevision: savedLoop.revision,
            requestID: loopRunID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: projectP
        )
        try await waitUntil {
            (try? await storeA.snapshot().runs.first { $0.id == loopRunID }?.invocations.first(where: { $0.nodeID == reviewNode.id })?.status) == .awaitingAcceptance
        }
        let revCall = try #require(try await storeA.snapshot().runs.first { $0.id == loopRunID }?.invocations.first { $0.nodeID == reviewNode.id })
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "T-exit", transcriptPath: "/tmp/exit.jsonl", text: "Review")),
            peer: peerB
        ))
        let exitRPC = await agentServiceB.handle(
            JSONRPCRequest(id: "exit-1", method: "workflow.exitLoop", params: ["invocationId": .string(revCall.id.uuidString), "reason": .string("Approved")]),
            peer: peerB
        )
        #expect(exitRPC.error == nil)
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .idle, tmuxPane: instB.paneID, workflow: .init(kind: .stopCandidate, nativeTurnID: "T-exit", transcriptPath: "/tmp/exit.jsonl", text: "Approved to exit")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()

        // Delivery step dispatches after loop exit -> calls `workflow.finish` -> completes Run!
        try await waitUntil {
            (try? await storeA.snapshot().runs.first { $0.id == loopRunID }?.invocations.first(where: { $0.nodeID == deliverNode.id })?.status) == .awaitingAcceptance
        }
        let delivCall = try #require(try await storeA.snapshot().runs.first { $0.id == loopRunID }?.invocations.first { $0.nodeID == deliverNode.id })
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "T-fin", transcriptPath: "/tmp/fin.jsonl", text: "Deliver")),
            peer: peerB
        ))
        let finishRPC = await agentServiceB.handle(
            JSONRPCRequest(id: "fin-1", method: "workflow.finish", params: ["invocationId": .string(delivCall.id.uuidString), "reason": .string("Shipped")]),
            peer: peerB
        )
        #expect(finishRPC.error == nil)
        #expect(await runtimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .idle, tmuxPane: instB.paneID, workflow: .init(kind: .stopCandidate, nativeTurnID: "T-fin", transcriptPath: "/tmp/fin.jsonl", text: "Delivered")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()

        let finished = try #require(try await storeA.snapshot().runs.first { $0.id == loopRunID })
        #expect(finished.status == .completed)
        #expect(finished.loopExitRequest?.reason == "Approved")
        #expect(finished.finishRequest?.reason == "Shipped")
        #expect(!gateB.isWorkflowReserved(instB.agentID))

        await runnerA.shutdown()
    }

    @Test("Mac AppCoordinator recomputes Relay account Host scope after pairing and retries after transient probe failure (#12)")
    @MainActor
    func macNewPairingRecomputesHostedAccountScope() async {
        let quotaA = RelayQuotaStatus(
            accountID: "acct-mac",
            accountName: "MacAccount",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let quotaOther = RelayQuotaStatus(
            accountID: "acct-other",
            accountName: "Other",
            enabled: true,
            period: "2026-12",
            resetsAt: now.addingTimeInterval(3_600),
            baseBytes: 1_000,
            extraBytes: 0,
            usedBytes: 0,
            revision: 1
        )
        let failNewBOnce = LockIsolated(true)
        let snap = WorkspaceRoomsSnapshot(accountID: "acct-mac", revision: 1)
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[RelayAccessClient.self] = RelayAccessClient(
                status: { _, pairID, role in
                    if pairID == "pair-new-b" && role == "viewer" {
                        let shouldFail = failNewBOnce.withValue { flag -> Bool in
                            if flag {
                                flag = false
                                return true
                            }
                            return false
                        }
                        if shouldFail {
                            throw URLError(.timedOut)
                        }
                        return RelayAccessStatus(metered: true, quota: quotaA)
                    }
                    if pairID == "pair-other" && role == "viewer" {
                        return RelayAccessStatus(metered: true, quota: quotaOther)
                    }
                    return RelayAccessStatus(metered: true, quota: quotaA)
                },
                removePair: { _, _, _ in },
                validateKey: { _, _ in RelayAccessStatus(metered: true, quota: quotaA) }
            )
            $0[RelayRoomsClient.self] = RelayRoomsClient(
                list: { _ in snap },
                create: { _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                update: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                delete: { _, _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                assignMember: { _, _ in WorkspaceRoomsResponse(snapshot: snap) },
                reorder: { _, _ in WorkspaceRoomsResponse(snapshot: snap) }
            )
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.settings.externalServerURL = "https://relay.ctrlx.io"
            await coordinator.refreshWorkspaceRoomSource()
            #expect(coordinator.workspaceRoomStore.isAuthoritativeOnline)
            #expect(!coordinator.workspaceRoomStore.allowsRemoteHost(pairID: "pair-new-b"))

            // Pair a same-account Host B and an other-account Host C while already online
            coordinator.settings.addHostPairing(PairedHost(id: "pair-new-b", hostName: "Mac B", username: "bob", partnerPublicKey: "pk-b", partnerPublicKeyId: "kid-b"))
            coordinator.settings.addHostPairing(PairedHost(id: "pair-other", hostName: "Mac C", username: "eve", partnerPublicKey: "pk-c", partnerPublicKeyId: "kid-c"))
            #expect(coordinator.workspaceRoomStore.needsRemoteScopeProbe(pairID: "pair-new-b"))

            // First refresh hits transient timeout on pair-new-b: must NOT mark pair-new-b probed!
            await coordinator.refreshWorkspaceRoomSource()
            #expect(!coordinator.workspaceRoomStore.allowsRemoteHost(pairID: "pair-new-b"))
            #expect(coordinator.workspaceRoomStore.needsRemoteScopeProbe(pairID: "pair-new-b"))
            #expect(!coordinator.workspaceRoomStore.allowsRemoteHost(pairID: "pair-other"))
            #expect(!coordinator.workspaceRoomStore.needsRemoteScopeProbe(pairID: "pair-other"))

            // Retry after transient error clears -> pair-new-b is admitted and marked probed.
            await coordinator.refreshWorkspaceRoomSource()
            #expect(coordinator.workspaceRoomStore.allowsRemoteHost(pairID: "pair-new-b"))
            #expect(!coordinator.workspaceRoomStore.needsRemoteScopeProbe(pairID: "pair-new-b"))
            #expect(!coordinator.workspaceRoomStore.allowsRemoteHost(pairID: "pair-other"))
        }
    }

    @Test("Ending Run during remote Auto-create delivers releaseReservation and revokes Host B provisioning permit (#2a/#8b)")
    func endRunDuringRemoteAutoCreateRevokesProvisioningPermit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r3-2a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 901)
        let obsB = makeObservation(pid: 901, runtimeID: rtB, paneID: "%1", displayName: "AutoB", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let provisionEntered = LockIsolated(false)
        let releaseProvision = AsyncStream<Void>.makeStream()
        defer { releaseProvision.continuation.finish() }
        let launchCount = LockIsolated(0)
        let releaseCalledForHostB = LockIsolated(false)

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in pid == projectP },
            roomMembers: { _ in [] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, verifyBeforeLaunch, _ in
                provisionEntered.setValue(true)
                for await _ in releaseProvision.stream {
                    break
                }
                try await verifyBeforeLaunch()
                launchCount.withValue { $0 += 1 }
                return AgentWorkflowProvisionedResult(instance: instB, launchedModelSelection: nil)
            },
            now: { now }
        )

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { targetHost, runID in
                if targetHost == hostB {
                    releaseCalledForHostB.setValue(true)
                }
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, req in
                let res = try await runtimeB.handle(.provisionRole(req), caller: callerA)
                return AgentWorkflowProvisionedResult(instance: try #require(res.provisionedInstance), launchedModelSelection: res.launchedModelSelection)
            },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let runnerA = AgentWorkflowRunner(
            store: storeA,
            transport: RemoteAgentWorkflowTransport.compose(
                localHostID: hostA,
                store: storeA,
                local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
                remote: peerClient,
                now: { now }
            ),
            provisionRole: { run, roleID, spec, record, _, _ in
                let targetHost = try #require(spec.hostID)
                return try await peerClient.provisionRole(
                    targetHost,
                    RemoteWorkflowProvisionRequest(
                        roomID: projectP,
                        runID: run.id,
                        roleID: roleID,
                        roleName: run.definition.agents.first { $0.id == roleID }?.name ?? "AutoB",
                        spec: spec,
                        record: record,
                        authorizationExpiresAt: run.authorizationExpiresAt,
                        resolvedWorkingDirectory: record.workingDirectory
                    )
                )
            },
            now: { now },
            onFailure: { _ in }
        )
        let roleB = UUID()
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            validateAutoCreateRoles: { _, _ in
                [roleB: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024)]
            },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let stepB = AgentWorkflowNode(name: "AutoStep", agentInstanceID: roleB, input: .init(text: "Launch"))
        var def = AgentWorkflowDefinition(
            name: "Auto Create Host B Only",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "AutoB")]
        )
        def.usesRoles = true
        let autoSpecB = AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/b", hostID: hostB)
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleLaunchSpecs: [roleB: autoSpecB],
            startRoomID: projectP
        )

        // Wait until Coordinator persisted `provisionedRoles[roleB]` AND Host B suspended inside `provisionRole`
        try await waitUntil { provisionEntered.value }
        let midRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(midRun.instances.isEmpty)
        #expect(midRun.provisionedRoles?[roleB]?.hostID == hostB)

        // End Run from real Coordinator `serviceA.end` -> MUST find Host B and revoke its provisioning permit!
        _ = try await serviceA.end(runID: runID, expectedRevision: midRun.revision)
        #expect(releaseCalledForHostB.value)

        // Resume Host B -> `verifyBeforeLaunch()` MUST fail and block launch & reservation!
        releaseProvision.continuation.yield()
        releaseProvision.continuation.finish()
        await runnerA.shutdown()
        #expect(launchCount.value == 0)
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)
    }

    @Test("Concurrent start retries with the same requestID coalesce cleanly without releasing committed Host B reservation (#8a)")
    func concurrentSameRequestIDStartDoesNotRollbackCommittedRun() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r3-8a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 902)
        let obsB = makeObservation(pid: 902, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            now: { now }
        )

        let reserveEntered = LockIsolated(false)
        let releaseReserve = AsyncStream<Void>.makeStream()
        defer { releaseReserve.continuation.finish() }
        let reserveCount = LockIsolated(0)
        let releaseCount = LockIsolated(0)

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                reserveCount.withValue { $0 += 1 }
                reserveEntered.setValue(true)
                for await _ in releaseReserve.stream {
                    break
                }
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
            },
            releaseReservation: { _, runID in
                releaseCount.withValue { $0 += 1 }
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "StepB", agentInstanceID: roleB, input: .init(text: "Work"))
        var def = AgentWorkflowDefinition(
            name: "Coalesce Start",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let reqID = UUID()
        let expiresAt = now.addingTimeInterval(3_600)

        let start1 = Task {
            try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: reqID, authorizationExpiresAt: expiresAt, roleBindings: [roleB: instB.target], startRoomID: projectP)
        }
        try await waitUntil { reserveEntered.value }

        // Retry with the exact same `requestID` while attempt 1 is still in flight!
        let start2 = Task {
            try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: reqID, authorizationExpiresAt: expiresAt, roleBindings: [roleB: instB.target], startRoomID: projectP)
        }
        try await Task.sleep(for: .milliseconds(40))
        releaseReserve.continuation.yield()
        releaseReserve.continuation.finish()

        let run1 = try await start1.value
        let run2 = try await start2.value
        #expect(run1.id == reqID)
        #expect(run2.id == reqID)
        #expect(reserveCount.value == 1)
        #expect(releaseCount.value == 0)
        #expect(gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now) == [instB.agentID])
    }

    @Test("Deleting an ended Run while Participant is offline persists pending release across Coordinator restart (#8b)")
    func deleteRunOfflinePersistsPendingReleaseAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r3-8b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let ledgerA = root.appendingPathComponent("a.json")
        let (_, rtB) = makePeer(pid: 903)
        let obsB = makeObservation(pid: 903, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )
        let hostBOffline = LockIsolated(false)
        let makePeerClient: () -> RemoteWorkflowPeerClient = {
            RemoteWorkflowPeerClient(
                catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
                reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
                releaseReservation: { _, runID in
                    if hostBOffline.value {
                        throw AgentWorkflowError("Host B offline")
                    }
                    _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
                },
                dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
                invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
                invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
                controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
                provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
                verifyCandidate: { _, _, _, _ in }
            )
        }

        // Session 1: Start Run, take Host B offline, end Run, AND delete Run from Coordinator ledger!
        let storeA1 = AgentWorkflowStore(fileURL: ledgerA, hostID: hostA)
        _ = try await storeA1.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let serviceA1 = AgentWorkflowService(
            store: storeA1,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: makePeerClient(),
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "S", agentInstanceID: roleB, input: .init(text: "Run"))
        var def = AgentWorkflowDefinition(
            name: "Durable Release",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA1.save(def, expectedRevision: nil)
        let runID = UUID()
        let started = try await serviceA1.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: runID, authorizationExpiresAt: now.addingTimeInterval(3_600), roleBindings: [roleB: instB.target], startRoomID: projectP)
        #expect(gateB.isWorkflowReserved(instB.agentID))

        hostBOffline.setValue(true)
        let ended = try await serviceA1.end(runID: runID, expectedRevision: started.revision)
        try await serviceA1.deleteRun(id: runID, expectedRevision: ended.revision)
        #expect(try await storeA1.snapshot().runs.isEmpty)
        #expect(gateB.isWorkflowReserved(instB.agentID))

        // Session 2: Restart Coordinator A on the same ledger file, reconnect Host B, run `checkActiveRuns()`!
        hostBOffline.setValue(false)
        let storeA2 = AgentWorkflowStore(fileURL: ledgerA, hostID: hostA)
        let serviceA2 = AgentWorkflowService(
            store: storeA2,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: makePeerClient(),
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        try await serviceA2.checkActiveRuns()
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)
        #expect(try await storeA2.pendingRemoteReleases().isEmpty)
    }

    @Test("Moved-out Agent B survives expiry and Participant restart on Renew & Continue (#5a/#1/#9)")
    func expiredMovedOutAgentSurvivesParticipantRestartOnRenew() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r3-5a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = LockIsolated(now)
        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let paneA = UUID()
        let paneB = UUID()
        let delegatedFileB = root.appendingPathComponent("db.json")
        let (_, rtA) = makePeer(pid: 904)
        let (peerB, rtB) = makePeer(pid: 905)
        let obsA = makeObservation(pid: 904, runtimeID: rtA, paneID: "%1", paneUUID: paneA, displayName: "A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 905, runtimeID: rtB, paneID: "%1", paneUUID: paneB, displayName: "B", workingDirectory: "/work/b")

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let membersP = MembershipBox(members: [
            WorkspaceRoomMember(hostID: hostA, paneID: paneA),
            WorkspaceRoomMember(hostID: hostB, paneID: paneB),
        ])
        let submissions = RecordedSubmissions()
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let makeRuntimeB: () -> (AgentWorkflowInputGate, AgentWorkflowDelegatedStore, AgentWorkflowDelegatedRuntime) = {
            let gate = AgentWorkflowInputGate(now: { clock.value })
            let dStore = AgentWorkflowDelegatedStore(fileURL: delegatedFileB, hostID: hostB, inputGate: gate, now: { clock.value })
            let rt = AgentWorkflowDelegatedRuntime(
                delegatedStore: dStore,
                gate: gate,
                temporaryDirectory: root.appendingPathComponent("btmp"),
                isAuthorized: { _, pid in pid == projectP },
                roomMembers: { pid in pid == projectP ? await membersP.allMembers() : [] },
                localOccupiedAgents: { [] },
                refreshCatalog: { [instB] },
                inspectInput: { $0 },
                submit: { live, file, _, beforeWrite, _ in
                    let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                    try beforeWrite { }
                    await submissions.record(agentID: live.agentID, text: text)
                },
                verifyReplyOverride: { event, _ in event.text },
                now: { clock.value }
            )
            return (gate, dStore, rt)
        }

        let (_, _, initialRuntimeB) = makeRuntimeB()
        let activeRuntimeB = LockIsolated(initialRuntimeB)
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await activeRuntimeB.value.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await activeRuntimeB.value.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { _, runID in _ = try await activeRuntimeB.value.handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, req in try #require(try await activeRuntimeB.value.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await activeRuntimeB.value.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await activeRuntimeB.value.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await activeRuntimeB.value.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(
                inspect: { _ in instA },
                prepare: { _, _ in },
                write: { inv, inst in await submissions.record(agentID: inst.agentID, text: inv.delivery.input.text) }
            ),
            remote: peerClient,
            now: { clock.value }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { clock.value }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { pid, required in
                guard pid == projectP else { throw AgentWorkflowError("Wrong project") }
                for m in required where !(await membersP.contains(m)) {
                    throw AgentWorkflowError("Moved out")
                }
            },
            now: { clock.value }
        )

        let roleA = UUID()
        let roleB = UUID()
        let nA = AgentWorkflowNode(name: "A", agentInstanceID: roleA, input: .init(text: "Step 1"))
        let nB = AgentWorkflowNode(name: "B", agentInstanceID: roleB, input: .init(text: "Step 2"))
        var def = AgentWorkflowDefinition(
            name: "Expire Move Restart Renew",
            hostID: hostA,
            nodes: [nA, nB],
            edges: [.init(source: nA.id, target: nB.id)],
            entryNodeID: nA.id,
            participants: [.init(agentInstanceID: roleA, name: "A"), .init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: clock.value.addingTimeInterval(600),
            roleBindings: [roleA: instA.target, roleB: instB.target],
            startRoomID: projectP
        )
        try await waitUntil {
            (try? await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first(where: { $0.nodeID == nA.id })?.status) == .awaitingAcceptance
        }
        let callA = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first { $0.nodeID == nA.id })

        // Move B out of Project P while B has 0 invocations, pause A, advance clock PAST expiry, AND restart Host B!
        await membersP.remove(WorkspaceRoomMember(hostID: hostB, paneID: paneB))
        let revBeforePause = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.pause(runID: runID, expectedRevision: revBeforePause)
        clock.withValue { $0 = $0.addingTimeInterval(700) }

        let (restartedGateB, _, restartedRuntimeB) = makeRuntimeB()
        activeRuntimeB.setValue(restartedRuntimeB)

        // Renew & Continue on A -> MUST succeed on restarted Host B using preserved snapshot!
        let revBeforeRenew = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.revision)
        _ = try await serviceA.resume(
            runID: runID,
            expectedRevision: revBeforeRenew,
            authorizationExpiresAt: clock.value.addingTimeInterval(1_800)
        )
        #expect(restartedGateB.isWorkflowReserved(instB.agentID))

        // Finish Step 1 on A -> Step 2 on B MUST dispatch and complete!
        try await runnerA.accepted(runID: runID, invocationID: callA.id, instance: instA, nativeTurnID: "tA", transcriptPath: "/tmp/ta.jsonl")
        try await runnerA.succeeded(runID: runID, result: .init(invocationID: callA.id, nativeTurnID: "tA", text: "A done", completedAt: clock.value), instance: instA)
        try await waitUntil {
            (try? await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first(where: { $0.nodeID == nB.id })?.status) == .awaitingAcceptance
        }
        #expect(await restartedRuntimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .working, tmuxPane: instB.paneID, workflow: .init(kind: .submitted, nativeTurnID: "tB", transcriptPath: "/tmp/tb.jsonl", text: "Step 2")),
            peer: peerB
        ))
        #expect(await restartedRuntimeB.receivePluginEvent(
            PluginEvent(pluginID: "codex", sessionID: instB.conversationID, state: .idle, tmuxPane: instB.paneID, workflow: .init(kind: .stopCandidate, nativeTurnID: "tB", transcriptPath: "/tmp/tb.jsonl", text: "B done")),
            peer: peerB
        ))
        try await serviceA.reconcileRemoteRuns()
        let finalRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(finalRun.status == .completed)

        // Meanwhile, a brand-new start for moved-out B is still blocked!
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: clock.value.addingTimeInterval(1_800),
                roleBindings: [roleA: instA.target, roleB: instB.target],
                startRoomID: projectP
            )
        }
        await runnerA.shutdown()
    }

    @Test("Late reserve after release/restart is rejected, and concurrent End during multi-Host renewal compensates cleanly (#5b)")
    func lateReserveRejectedAndMultiHostRenewalEndCompensated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r3-5b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()
        let fileB = root.appendingPathComponent("db.json")
        let fileC = root.appendingPathComponent("dc.json")
        let (_, rtB) = makePeer(pid: 906)
        let (_, rtC) = makePeer(pid: 907)
        let instB = makeObservation(pid: 906, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/b").instance(hostID: hostB, id: UUID())
        let instC = makeObservation(pid: 907, runtimeID: rtC, paneID: "%2", displayName: "C", workingDirectory: "/c").instance(hostID: hostC, id: UUID())

        // Part 1: Late `.reserve` for a previously released runID is rejected even after Participant restart!
        let gateB1 = AgentWorkflowInputGate(now: { now })
        let dB1 = AgentWorkflowDelegatedStore(fileURL: fileB, hostID: hostB, inputGate: gateB1, now: { now })
        let deadRunID = UUID()
        _ = try await dB1.reserve(runID: deadRunID, coordinatorPairID: "pair-A", roomID: projectP, agentIDs: [instB.agentID], authorizationExpiresAt: now.addingTimeInterval(600), localOccupiedAgents: [])
        try await dB1.releaseReservation(runID: deadRunID, coordinatorPairID: "pair-A")

        let gateB2 = AgentWorkflowInputGate(now: { now })
        let dB2 = AgentWorkflowDelegatedStore(fileURL: fileB, hostID: hostB, inputGate: gateB2, now: { now })
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await dB2.reserve(runID: deadRunID, coordinatorPairID: "pair-A", roomID: projectP, agentIDs: [instB.agentID], authorizationExpiresAt: now.addingTimeInterval(1_800), localOccupiedAgents: [])
        }
        #expect(!gateB2.isWorkflowReserved(instB.agentID))

        // Part 2: Concurrent `end` during multi-Host renewal (Host B renewed, Host C suspended) compensates Host B!
        let gateC = AgentWorkflowInputGate(now: { now })
        let dC = AgentWorkflowDelegatedStore(fileURL: fileC, hostID: hostC, inputGate: gateC, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")
        let rtHostB = AgentWorkflowDelegatedRuntime(delegatedStore: dB2, gate: gateB2, temporaryDirectory: root.appendingPathComponent("btmp"), isAuthorized: { _, _ in true }, roomMembers: { _ in [instB.agentID] }, localOccupiedAgents: { [] }, refreshCatalog: { [instB] }, inspectInput: { $0 }, submit: { _, _, _, _, _ in }, now: { now })
        let rtHostC = AgentWorkflowDelegatedRuntime(delegatedStore: dC, gate: gateC, temporaryDirectory: root.appendingPathComponent("ctmp"), isAuthorized: { _, _ in true }, roomMembers: { _ in [instC.agentID] }, localOccupiedAgents: { [] }, refreshCatalog: { [instC] }, inspectInput: { $0 }, submit: { _, _, _, _, _ in }, now: { now })

        let pauseSecondHostRenewal = LockIsolated(false)
        let secondHostRenewEntered = LockIsolated(false)
        let releaseSecondHostRenew = AsyncStream<Void>.makeStream()
        defer { releaseSecondHostRenew.continuation.finish() }
        let renewalCount = LockIsolated(0)

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { h, pid, runID in try await (h == hostB ? rtHostB : rtHostC).handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { h, pid, runID, agentIDs, exp in
                if pauseSecondHostRenewal.value {
                    let n = renewalCount.withValue { val -> Int in
                        val += 1
                        return val
                    }
                    if n == 2 {
                        secondHostRenewEntered.setValue(true)
                        for await _ in releaseSecondHostRenew.stream {
                            break
                        }
                    }
                }
                _ = try await (h == hostB ? rtHostB : rtHostC).handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
            },
            releaseReservation: { h, runID in _ = try await (h == hostB ? rtHostB : rtHostC).handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        _ = try await storeA.reconcileRemote(hostID: hostC, roomID: projectP, instances: [instC])
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let roleB = UUID()
        let roleC = UUID()
        let nB = AgentWorkflowNode(name: "B", agentInstanceID: roleB, input: .init(text: "B"))
        let nC = AgentWorkflowNode(name: "C", agentInstanceID: roleC, input: .init(text: "C"))
        var def = AgentWorkflowDefinition(
            name: "Multi Renew Race",
            hostID: hostA,
            nodes: [nB, nC],
            edges: [.init(source: nB.id, target: nC.id)],
            entryNodeID: nB.id,
            participants: [.init(agentInstanceID: roleB, name: "B"), .init(agentInstanceID: roleC, name: "C")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        let started = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: runID, authorizationExpiresAt: now.addingTimeInterval(600), roleBindings: [roleB: instB.target, roleC: instC.target], startRoomID: projectP)
        let paused = try await serviceA.pause(runID: runID, expectedRevision: started.revision)

        pauseSecondHostRenewal.setValue(true)
        let renewTask = Task {
            try await serviceA.resume(runID: runID, expectedRevision: paused.revision, authorizationExpiresAt: now.addingTimeInterval(1_800))
        }
        try await waitUntil { secondHostRenewEntered.value }

        // Concurrently end the Run while the 2nd Host's renewal is suspended!
        _ = try await serviceA.end(runID: runID, expectedRevision: paused.revision)
        releaseSecondHostRenew.continuation.yield()
        releaseSecondHostRenew.continuation.finish()

        await #expect(throws: Error.self) {
            _ = try await renewTask.value
        }
        #expect(!gateB2.isWorkflowReserved(instB.agentID))
        #expect(!gateC.isWorkflowReserved(instC.agentID))
    }

    @Test("Mid-dispatch revocation returning .cancelled with inputNotWritten pauses Coordinator via didNotWrite (#2b)")
    func midDispatchRevocationCancelledPausesViaDidNotWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r3-2b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 908)
        let obsB = makeObservation(pid: 908, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowed = AllowedProjectsBox(allowed: [projectP])
        let inspectEntered = LockIsolated(false)
        let releaseInspect = AsyncStream<Void>.makeStream()
        defer { releaseInspect.continuation.finish() }
        let submitCount = LockIsolated(0)

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { target in
                inspectEntered.setValue(true)
                for await _ in releaseInspect.stream {
                    break
                }
                return target
            },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite { }
                submitCount.withValue { $0 += 1 }
            },
            now: { now }
        )

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { _, runID in _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClient,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { Issue.record("\($0)") })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "RemoteB", agentInstanceID: roleB, input: .init(text: "Write"))
        var def = AgentWorkflowDefinition(
            name: "Revoke DidNotWrite",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: runID, authorizationExpiresAt: now.addingTimeInterval(3_600), roleBindings: [roleB: instB.target], startRoomID: projectP)

        try await waitUntil { inspectEntered.value }
        await allowed.revokeAll()
        try await delegatedB.revokeCoordinator(pairID: callerA.pairID)
        releaseInspect.continuation.yield()
        releaseInspect.continuation.finish()

        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.status == .paused && run?.invocations.first?.status == .pending
        }
        let pausedRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(pausedRun.status == .paused)
        #expect(pausedRun.invocations.first?.status == .pending)
        #expect(submitCount.value == 0)
        await runnerA.shutdown()
    }

    @Test("PaneSurfaceRetry.localPaneIdentity polls delayed frame-2 workspaceIdentity and rejects genuine session change (#16)")
    @MainActor
    func localPaneIdentityPollsDelayedIdentityAndRejectsMismatch() async {
        let sessionA = UUID()
        let sessionOther = UUID()
        let paneUUID = UUID()
        let expectedIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: sessionA, windowID: UUID(), paneID: UUID())
        let resolvedIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: sessionA, windowID: UUID(), paneID: paneUUID)
        let wrongSessionIdentity = WorkspacePaneIdentity(serverID: "srv-1", sessionID: sessionOther, windowID: UUID(), paneID: UUID())

        func makeWindow(identity: WorkspacePaneIdentity?) -> LocalTmuxWindow {
            LocalTmuxWindow(
                id: "room:1",
                sessionName: "room",
                windowIndex: 1,
                windowName: "forked",
                windowLayout: "",
                isWindowActive: true,
                panes: [
                    PaneInfo(
                        paneId: "%9",
                        target: "room:1.0",
                        sessionName: "room",
                        windowIndex: 1,
                        paneIndex: 0,
                        command: "codex",
                        currentPath: "/work",
                        width: 80,
                        height: 24,
                        isActive: true,
                        windowName: "forked",
                        workspaceIdentity: identity
                    ),
                ]
            )
        }

        // 1. Frame 1 has nil workspaceIdentity -> Frame 2 populates matching identity -> resolves!
        var frame = 0
        var refreshCount = 0
        let delayedOutcome = await PaneSurfaceRetry.localPaneIdentity(
            for: "%9",
            expectedSession: expectedIdentity,
            attempts: 3,
            delay: .zero,
            windows: { [makeWindow(identity: frame == 0 ? nil : resolvedIdentity)] },
            refresh: {
                refreshCount += 1
                frame += 1
            }
        )
        if case let .resolved(win, id) = delayedOutcome {
            #expect(win.windowName == "forked")
            #expect(id.paneID == paneUUID)
            #expect(refreshCount == 1)
        } else {
            Issue.record("Expected delayed identity to resolve on frame 2, got \(delayedOutcome)")
        }

        // 2. Genuine session change fails immediately without waiting through retries!
        var mismatchRefreshes = 0
        let mismatchOutcome = await PaneSurfaceRetry.localPaneIdentity(
            for: "%9",
            expectedSession: expectedIdentity,
            attempts: 3,
            delay: .zero,
            windows: { [makeWindow(identity: wrongSessionIdentity)] },
            refresh: { mismatchRefreshes += 1 }
        )
        if case .sessionChanged = mismatchOutcome {
            #expect(mismatchRefreshes == 0)
        } else {
            Issue.record("Expected .sessionChanged, got \(mismatchOutcome)")
        }

        // 3. Persistent nil identity exhausts attempts and returns .identityMissing (NOT .sessionChanged)!
        var missingRefreshes = 0
        let missingOutcome = await PaneSurfaceRetry.localPaneIdentity(
            for: "%9",
            expectedSession: expectedIdentity,
            attempts: 3,
            delay: .zero,
            windows: { [makeWindow(identity: nil)] },
            refresh: { missingRefreshes += 1 }
        )
        if case .identityMissing = missingOutcome {
            #expect(missingRefreshes == 2)
        } else {
            Issue.record("Expected .identityMissing, got \(missingOutcome)")
        }

        // 4. Missing window returns .windowNotFound
        let missingWindow = await PaneSurfaceRetry.localPaneIdentity(
            for: "%9",
            attempts: 2,
            delay: .zero,
            windows: { [] },
            refresh: { }
        )
        if case .windowNotFound = missingWindow {
            // Expected
        } else {
            Issue.record("Expected .windowNotFound, got \(missingWindow)")
        }
    }

    @Test("Revoking delegation AFTER beforeWrite launched enters .uncertain instead of didNotWrite (#2b)")
    func revocationAfterBeforeWriteEntersUncertainNotDidNotWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r4-2b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 911)
        let obsB = makeObservation(pid: 911, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowed = AllowedProjectsBox(allowed: [projectP])
        let beforeWriteCompleted = LockIsolated(false)
        let releaseAfterWrite = AsyncStream<Void>.makeStream()
        defer { releaseAfterWrite.continuation.finish() }
        let terminalWriteCount = LockIsolated(0)

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite {
                    terminalWriteCount.withValue { $0 += 1 }
                }
                beforeWriteCompleted.setValue(true)
                for await _ in releaseAfterWrite.stream {
                    break
                }
            },
            now: { now }
        )

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA) },
            releaseReservation: { _, runID in _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA) },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { $0 }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClient,
            now: { now }
        )
        let runnerA = AgentWorkflowRunner(store: storeA, transport: composedA, now: { now }, onFailure: { _ in })
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "RemoteB", agentInstanceID: roleB, input: .init(text: "Deploy"))
        var def = AgentWorkflowDefinition(
            name: "Revoke Post-Write",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: runID, authorizationExpiresAt: now.addingTimeInterval(3_600), roleBindings: [roleB: instB.target], startRoomID: projectP)

        // Wait until `beforeWrite` has actually launched terminal write, then revoke!
        try await waitUntil { beforeWriteCompleted.value }
        await allowed.revokeAll()
        try await delegatedB.revokeCoordinator(pairID: callerA.pairID)
        releaseAfterWrite.continuation.yield()
        releaseAfterWrite.continuation.finish()

        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.status == .paused && run?.invocations.first?.status == .uncertain
        }
        let pausedRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        let callID = try #require(pausedRun.invocations.first?.id)
        let bSnap = try await delegatedB.invocationSnapshot(runID: runID, invocationID: callID, coordinatorPairID: callerA.pairID)
        #expect(terminalWriteCount.value == 1)
        #expect(bSnap.status == .uncertain)
        #expect(!bSnap.inputNotWritten)
        #expect(pausedRun.status == .paused)
        #expect(pausedRun.invocations.first?.status == .uncertain)
        await runnerA.shutdown()
    }

    @Test("Sequential same-requestID retry after lost reply & offline rollback clears stale pending release so drain keeps live reservation (#8a/#8b)")
    func sequentialRetryAfterOfflineRollbackDoesNotReleaseLiveReservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r4-8a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 912)
        let obsB = makeObservation(pid: 912, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        let dropFirstReserveReply = LockIsolated(true)
        let releaseOffline = LockIsolated(true)
        let releaseSucceededCount = LockIsolated(0)

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
                let drop = dropFirstReserveReply.withValue { flag -> Bool in
                    if flag { flag = false; return true }
                    return false
                }
                if drop {
                    throw AgentWorkflowError("Lost reserve reply")
                }
            },
            releaseReservation: { _, runID in
                if releaseOffline.value {
                    throw AgentWorkflowError("Host B offline during rollback")
                }
                releaseSucceededCount.withValue { $0 += 1 }
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )
        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "S", agentInstanceID: roleB, input: .init(text: "Work"))
        var def = AgentWorkflowDefinition(
            name: "Sequential Retry",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let reqID = UUID()
        let expiresAt = now.addingTimeInterval(3_600)

        // 1. Attempt 1 loses reserve reply AND rollback fails while Host B is offline -> pending release stays queued!
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: reqID, authorizationExpiresAt: expiresAt, roleBindings: [roleB: instB.target], startRoomID: projectP)
        }
        #expect(try await storeA.pendingRemoteReleases()[reqID] == [hostB])

        // 2. Host B reconnects, client retries with same `requestID` BEFORE next drain -> commits active Run!
        releaseOffline.setValue(false)
        let committed = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: reqID, authorizationExpiresAt: expiresAt, roleBindings: [roleB: instB.target], startRoomID: projectP)
        #expect(committed.id == reqID)
        #expect(try await storeA.pendingRemoteReleases()[reqID] == nil)

        // 3. Even if a stale entry were still in queue when `checkActiveRuns()` drains, live Run MUST NOT be released!
        try await storeA.enqueuePendingRemoteReleases(runID: reqID, hostIDs: [hostB])
        try await serviceA.checkActiveRuns()
        #expect(releaseSucceededCount.value == 0)
        #expect(gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now) == [instB.agentID])
        #expect(try await storeA.pendingRemoteReleases().isEmpty)
    }

    @Test("Revoking authorization while first .reserve is in flight rejects reservation and leaves zero occupancy (#5b/#2)")
    func revocationMidFirstReserveRejectsAndLeavesZeroOccupancy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r4-5b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 913)
        let obsB = makeObservation(pid: 913, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowed = AllowedProjectsBox(allowed: [projectP])
        let membersEntered = LockIsolated(false)
        let releaseMembers = AsyncStream<Void>.makeStream()
        defer { releaseMembers.continuation.finish() }

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { _ in
                membersEntered.setValue(true)
                for await _ in releaseMembers.stream {
                    break
                }
                return [instB.agentID]
            },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        let reserveTask = Task {
            try await runtimeB.handle(
                .reserve(roomID: projectP, runID: UUID(), agentIDs: [instB.agentID], authorizationExpiresAt: now.addingTimeInterval(3_600)),
                caller: callerA
            )
        }
        try await waitUntil { membersEntered.value }

        // Revoke delegation BEFORE the first `.reserve` registers any reservation!
        await allowed.revokeAll()
        try await delegatedB.revokeCoordinator(pairID: callerA.pairID)
        releaseMembers.continuation.yield()
        releaseMembers.continuation.finish()

        await #expect(throws: AgentWorkflowError.self) {
            _ = try await reserveTask.value
        }
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)
    }

    @Test("Expired idle delegated reservation releases local InputGate without restart/writes, while active invocation stays locked (#5a)")
    func expiredIdleReservationReleasesSameInputGateWhileActiveInvocationStaysLocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r4-5a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = LockIsolated(now)
        let hostB = UUID()
        let projectP = UUID()
        let gateB = AgentWorkflowInputGate(now: { clock.value })
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("local.json"), hostID: hostB, inputGate: gateB)
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("delegated.json"), hostID: hostB, inputGate: gateB, now: { clock.value })
        let (_, rtB) = makePeer(pid: 914)
        let obsB = makeObservation(pid: 914, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let instB = try await storeB.reconcile([obsB])[0]

        let node = AgentWorkflowNode(name: "Local", agentInstanceID: instB.id)
        let localDef = try await storeB.saveDefinition(
            AgentWorkflowDefinition(name: "Local WF", hostID: hostB, nodes: [node], edges: [], entryNodeID: node.id),
            expectedRevision: nil
        )

        // 1. Reserve idle Agent B (0 invocations) -> blocks local start before expiry!
        let idleRunID = UUID()
        _ = try await delegatedB.reserve(
            runID: idleRunID,
            coordinatorPairID: "pair-A",
            roomID: projectP,
            agentIDs: [instB.agentID],
            authorizationExpiresAt: clock.value.addingTimeInterval(600),
            localOccupiedAgents: []
        )
        #expect(gateB.isWorkflowReserved(instB.agentID))
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await storeB.start(definitionID: localDef.id, expectedRevision: localDef.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        }

        // Advance clock past expiry WITHOUT restarting Host B or writing to delegatedB!
        clock.withValue { $0 = $0.addingTimeInterval(700) }
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        let localStarted = try await storeB.start(
            definitionID: localDef.id,
            expectedRevision: localDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(localStarted.status == .running)

        // 2. Preserved path: an active delegated invocation stays locked on `gateB` even after expiry!
        _ = try await storeB.update(runID: localStarted.id, expectedRevision: localStarted.revision) { $0.end() }
        let activeRunID = UUID()
        _ = try await delegatedB.reserve(
            runID: activeRunID,
            coordinatorPairID: "pair-A",
            roomID: projectP,
            agentIDs: [instB.agentID],
            authorizationExpiresAt: clock.value.addingTimeInterval(600),
            localOccupiedAgents: []
        )
        let invID = UUID()
        let inv = AgentWorkflowInvocation(
            id: invID,
            nodeID: UUID(),
            round: 1,
            delivery: AgentWorkflowDelivery(runID: activeRunID, round: 1, invocationID: invID, toAgentID: instB.id, sources: [], input: .init(text: "Busy")),
            createdAt: clock.value
        )
        _ = try await delegatedB.beginDispatch(
            RemoteWorkflowDispatchRequest(
                roomID: projectP,
                runID: activeRunID,
                invocation: inv,
                instance: instB,
                nodeName: "Busy",
                nodeCompletion: .replyEnded,
                allowsFinish: false,
                allowsLoopExit: false,
                modelSelection: nil,
                authorizationExpiresAt: clock.value.addingTimeInterval(600)
            ),
            coordinatorPairID: "pair-A"
        )
        clock.withValue { $0 = $0.addingTimeInterval(700) }
        #expect(gateB.isWorkflowReserved(instB.agentID))
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await storeB.start(definitionID: localDef.id, expectedRevision: localDef.revision, requestID: UUID(), now: clock.value, authorizationExpiresAt: clock.value.addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        }
    }

    @Test("AgentWorkflowWriteAuthorization uses injected clock independent of wall-clock Date() (#20)")
    func writeAuthorizationUsesInjectedClock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r4-20-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        // Historical 2001 timestamp (far in the past relative to live `Date()`!)
        let historicalClock = LockIsolated(Date(timeIntervalSince1970: 1_000_000_000))
        let hostB = UUID()
        let projectP = UUID()
        let runID = UUID()
        let delegatedB = AgentWorkflowDelegatedStore(
            fileURL: root.appendingPathComponent("db.json"),
            hostID: hostB,
            now: { historicalClock.value }
        )

        // Provisioning permit works against historical clock and expires when historical clock advances.
        let permit = try await delegatedB.authorizeProvisioning(
            runID: runID,
            coordinatorPairID: "pair-A",
            roomID: projectP,
            expiresAt: historicalClock.value.addingTimeInterval(60),
            isStillAuthorized: true
        )
        var launched = false
        try permit.perform { launched = true }
        #expect(launched)

        historicalClock.withValue { $0 = $0.addingTimeInterval(120) }
        #expect(throws: AgentWorkflowError.self) {
            try permit.perform { }
        }
    }

    @Test("drainPendingRemoteReleases re-validates across await when a second queued run retries and commits concurrently (#8a/#8b)")
    func drainPendingReleasesRevalidatesAcrossAwaitForConcurrentRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r5-8a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB1) = makePeer(pid: 921)
        let (_, rtB2) = makePeer(pid: 922)
        let obsB1 = makeObservation(pid: 921, runtimeID: rtB1, paneID: "%1", displayName: "B1", workingDirectory: "/work/b1")
        let obsB2 = makeObservation(pid: 922, runtimeID: rtB2, paneID: "%2", displayName: "B2", workingDirectory: "/work/b2")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let bInstances = try await storeB.reconcile([obsB1, obsB2])
        let instB1 = try #require(bInstances.first { $0.displayName == "B1" })
        let instB2 = try #require(bInstances.first { $0.displayName == "B2" })
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB1.agentID, instB2.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB1, instB2] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        let dropReserveReplies = LockIsolated(true)
        let releaseOffline = LockIsolated(true)
        let suspendFirstDrainRelease = LockIsolated(false)
        let firstDrainedRunID = LockIsolated<UUID?>(nil)
        let resumeFirstDrainRelease = AsyncStream<Void>.makeStream()
        defer { resumeFirstDrainRelease.continuation.finish() }
        let releasedRunIDs = LockIsolated<[UUID]>([])

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
                if dropReserveReplies.value {
                    throw AgentWorkflowError("Simulated lost reserve reply")
                }
            },
            releaseReservation: { _, runID in
                if releaseOffline.value {
                    throw AgentWorkflowError("Host B offline during rollback")
                }
                let shouldSuspend = suspendFirstDrainRelease.withValue { flag -> Bool in
                    if flag {
                        flag = false
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    firstDrainedRunID.setValue(runID)
                    for await _ in resumeFirstDrainRelease.stream {
                        break
                    }
                }
                releasedRunIDs.withValue { $0.append(runID) }
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB1, instB2])
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let role1 = UUID()
        let n1 = AgentWorkflowNode(name: "S1", agentInstanceID: role1, input: .init(text: "One"))
        var def1 = AgentWorkflowDefinition(name: "Def1", hostID: hostA, nodes: [n1], edges: [], entryNodeID: n1.id, participants: [.init(agentInstanceID: role1, name: "B1")])
        def1.usesRoles = true
        let saved1 = try await serviceA.save(def1, expectedRevision: nil)

        let role2 = UUID()
        let n2 = AgentWorkflowNode(name: "S2", agentInstanceID: role2, input: .init(text: "Two"))
        var def2 = AgentWorkflowDefinition(name: "Def2", hostID: hostA, nodes: [n2], edges: [], entryNodeID: n2.id, participants: [.init(agentInstanceID: role2, name: "B2")])
        def2.usesRoles = true
        let saved2 = try await serviceA.save(def2, expectedRevision: nil)

        let runS = UUID()
        let runR = UUID()
        let expiresAt = now.addingTimeInterval(3_600)

        // 1. Both runS and runR lose reserve reply while rollback sees Host B offline -> both queued!
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(definitionID: saved1.id, expectedRevision: saved1.revision, requestID: runS, authorizationExpiresAt: expiresAt, roleBindings: [role1: instB1.target], startRoomID: projectP)
        }
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(definitionID: saved2.id, expectedRevision: saved2.revision, requestID: runR, authorizationExpiresAt: expiresAt, roleBindings: [role2: instB2.target], startRoomID: projectP)
        }
        let queued = try await storeA.pendingRemoteReleases()
        #expect(queued[runS] == [hostB])
        #expect(queued[runR] == [hostB])

        // 2. Host B reconnects. Start `checkActiveRuns()` draining; suspend on whichever run drains first!
        dropReserveReplies.setValue(false)
        releaseOffline.setValue(false)
        suspendFirstDrainRelease.setValue(true)

        let drainTask = Task { try await serviceA.checkActiveRuns() }
        try await waitUntil { firstDrainedRunID.value != nil }
        let suspendedID = try #require(firstDrainedRunID.value)
        let retriedID = (suspendedID == runS) ? runR : runS
        let retriedDef = (retriedID == runS) ? saved1 : saved2
        let retriedBindings = (retriedID == runS) ? [role1: instB1.target] : [role2: instB2.target]
        let retriedAgent = (retriedID == runS) ? instB1.agentID : instB2.agentID
        let releasedAgent = (suspendedID == runS) ? instB1.agentID : instB2.agentID

        // 3. While the first release RPC is suspended, retry the OTHER queued run and commit it!
        let committed = try await serviceA.start(
            definitionID: retriedDef.id,
            expectedRevision: retriedDef.revision,
            requestID: retriedID,
            authorizationExpiresAt: expiresAt,
            roleBindings: retriedBindings,
            startRoomID: projectP
        )
        #expect(committed.id == retriedID)

        // 4. Resume the suspended drain loop -> MUST release `suspendedID` and NEVER release `retriedID`!
        resumeFirstDrainRelease.continuation.yield()
        resumeFirstDrainRelease.continuation.finish()
        try await drainTask.value

        #expect(releasedRunIDs.value == [suspendedID])
        #expect(gateB.isWorkflowReserved(retriedAgent))
        #expect(!gateB.isWorkflowReserved(releasedAgent))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now) == [retriedAgent])
    }

    @Test("Partial write followed by unpair/revoke preserves .uncertain audit while releasing occupancy and blocking human hijack (#2b/#8b)")
    func partialWriteUnpairPreservesAuditReleasesOccupancyAndBlocksHumanHijack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r5-2b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = LockIsolated(now)
        let projectP = UUID()
        let hostB = UUID()
        let delegatedFileB = root.appendingPathComponent("db.json")
        let (peerB, rtB) = makePeer(pid: 923)
        let obsB = makeObservation(pid: 923, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let gateB1 = AgentWorkflowInputGate(now: { clock.value })
        let delegatedB1 = AgentWorkflowDelegatedStore(fileURL: delegatedFileB, hostID: hostB, inputGate: gateB1, now: { clock.value })
        let allowed = AllowedProjectsBox(allowed: [projectP])
        let firstPasteCompleted = LockIsolated(false)
        let releaseSecondWrite = AsyncStream<Void>.makeStream()
        defer { releaseSecondWrite.continuation.finish() }

        let runtimeB1 = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB1,
            gate: gateB1,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in
                // Simulate image paste (`submit: false`) completing before unpair blocks final text submit.
                try beforeWrite { }
                firstPasteCompleted.setValue(true)
                for await _ in releaseSecondWrite.stream {
                    break
                }
            },
            now: { clock.value }
        )

        let runID = UUID()
        let invID = UUID()
        let expiresAt = clock.value.addingTimeInterval(600)
        _ = try await runtimeB1.handle(
            .reserve(roomID: projectP, runID: runID, agentIDs: [instB.agentID], authorizationExpiresAt: expiresAt),
            caller: callerA
        )
        let inv = AgentWorkflowInvocation(
            id: invID,
            nodeID: UUID(),
            round: 1,
            delivery: AgentWorkflowDelivery(runID: runID, round: 1, invocationID: invID, toAgentID: instB.id, sources: [], input: .init(text: "Image + text")),
            createdAt: clock.value
        )
        let req = RemoteWorkflowDispatchRequest(
            roomID: projectP,
            runID: runID,
            invocation: inv,
            instance: instB,
            nodeName: "Step",
            nodeCompletion: .replyEnded,
            allowsFinish: false,
            allowsLoopExit: false,
            modelSelection: nil,
            authorizationExpiresAt: expiresAt
        )
        let dispatchTask = Task { try await runtimeB1.handle(.dispatchInvocation(req), caller: callerA) }
        try await waitUntil { firstPasteCompleted.value }

        // Unpair / full revoke after first partial write!
        await allowed.revokeAll()
        try await delegatedB1.revokeCoordinator(pairID: callerA.pairID)
        releaseSecondWrite.continuation.yield()
        releaseSecondWrite.continuation.finish()
        let dispatchResp = try await dispatchTask.value
        #expect(dispatchResp.invocation?.status == .uncertain)
        #expect(dispatchResp.invocation?.inputNotWritten == false)

        // Advance past expiry AND restart Participant Host B (fresh Gate + Store + Runtime on same disk archive).
        clock.withValue { $0 = $0.addingTimeInterval(700) }
        let gateB2 = AgentWorkflowInputGate(now: { clock.value })
        let localStoreB2 = AgentWorkflowStore(fileURL: root.appendingPathComponent("b-local.json"), hostID: hostB, inputGate: gateB2)
        let localInstB = try await localStoreB2.reconcile([obsB])[0]
        let delegatedB2 = AgentWorkflowDelegatedStore(fileURL: delegatedFileB, hostID: hostB, inputGate: gateB2, now: { clock.value })
        let runtimeB2 = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB2,
            gate: gateB2,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in false },
            roomMembers: { _ in [] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [localInstB] },
            inspectInput: { $0 },
            submit: { _, _, _, _, _ in },
            now: { clock.value }
        )

        // 1. Audit & no-blind-resend preserved!
        let persistedSnap = try await delegatedB2.invocationSnapshot(runID: runID, invocationID: invID, coordinatorPairID: callerA.pairID)
        #expect(persistedSnap.status == .uncertain)
        #expect(!persistedSnap.inputNotWritten)
        if case let .existing(existing) = try await delegatedB2.beginDispatch(req, coordinatorPairID: callerA.pairID) {
            #expect(existing.status == .uncertain)
        } else {
            Issue.record("Expected existing .uncertain audit record rather than resending")
        }

        // 2. Local occupancy released -> local Workflow can reclaim Agent B!
        #expect(!gateB2.isWorkflowReserved(localInstB.agentID))
        #expect(try await delegatedB2.activeReservedAgentIDs(at: clock.value).isEmpty)
        let localNode = AgentWorkflowNode(name: "Local", agentInstanceID: localInstB.id)
        let localDef = try await localStoreB2.saveDefinition(
            AgentWorkflowDefinition(name: "Local Recovery", hostID: hostB, nodes: [localNode], edges: [], entryNodeID: localNode.id),
            expectedRevision: nil
        )
        let localRun = try await localStoreB2.start(
            definitionID: localDef.id,
            expectedRevision: localDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(localRun.status == .running)

        // 3. Subsequent human submit on the same Agent process is NOT hijacked by the unpaired `.uncertain` record!
        let humanSubmit = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .working,
            tmuxPane: instB.paneID,
            workflow: .init(kind: .submitted, nativeTurnID: "T-human", transcriptPath: "/tmp/human.jsonl", text: "Manual prompt")
        )
        #expect(await runtimeB2.receivePluginEvent(humanSubmit, peer: peerB) == false)
        let afterHuman = try await delegatedB2.invocationSnapshot(runID: runID, invocationID: invID, coordinatorPairID: callerA.pairID)
        #expect(afterHuman.status == .uncertain)
        #expect(afterHuman.nativeTurnID == nil)
    }

    @Test("Narrowing delegation from [P, Q] to [P] lets in-flight P provision & reserve finish while rejecting Q (#5b/#2)")
    func narrowingDelegationPreservesAuthorizedProjectAndRejectsRemovedProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r5-5b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let projectQ = UUID()
        let hostB = UUID()
        let (_, rtP) = makePeer(pid: 924)
        let (_, rtQ) = makePeer(pid: 925)
        let obsP = makeObservation(pid: 924, runtimeID: rtP, paneID: "%1", displayName: "P", workingDirectory: "/work/p")
        let obsQ = makeObservation(pid: 925, runtimeID: rtQ, paneID: "%2", displayName: "Q", workingDirectory: "/work/q")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instances = try await storeB.reconcile([obsP, obsQ])
        let instP = try #require(instances.first { $0.displayName == "P" })
        let instQ = try #require(instances.first { $0.displayName == "Q" })
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowed = AllowedProjectsBox(allowed: [projectP, projectQ])
        let provPEntered = LockIsolated(false)
        let provQEntered = LockIsolated(false)
        let reserveQEntered = LockIsolated(false)
        let releaseProvP = AsyncStream<Void>.makeStream()
        let releaseProvQ = AsyncStream<Void>.makeStream()
        let releaseReserveQ = AsyncStream<Void>.makeStream()
        defer {
            releaseProvP.continuation.finish()
            releaseProvQ.continuation.finish()
            releaseReserveQ.continuation.finish()
        }

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { pid in
                if pid == projectQ, provQEntered.value {
                    reserveQEntered.setValue(true)
                    for await _ in releaseReserveQ.stream {
                        break
                    }
                    return [instQ.agentID]
                }
                return pid == projectQ ? [instQ.agentID] : [instP.agentID]
            },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instP, instQ] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            provisionRole: { req, _, verifyBeforeLaunch, _ in
                if req.roomID == projectP {
                    provPEntered.setValue(true)
                    for await _ in releaseProvP.stream {
                        break
                    }
                } else {
                    provQEntered.setValue(true)
                    for await _ in releaseProvQ.stream {
                        break
                    }
                }
                try await verifyBeforeLaunch()
                return AgentWorkflowProvisionedResult(instance: req.roomID == projectP ? instP : instQ, launchedModelSelection: nil)
            },
            now: { now }
        )

        let roleP = UUID()
        let roleQ = UUID()
        let runP = UUID()
        let runQProv = UUID()
        let runQReserve = UUID()

        let provPTask = Task {
            try await runtimeB.handle(
                .provisionRole(RemoteWorkflowProvisionRequest(
                    roomID: projectP,
                    runID: runP,
                    roleID: roleP,
                    roleName: "AutoP",
                    spec: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/p", hostID: hostB),
                    record: AgentWorkflowProvisionedRole(roleID: roleP, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/p", startedAt: now, hostID: hostB),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    resolvedWorkingDirectory: "/work/p"
                )),
                caller: callerA
            )
        }
        let provQTask = Task {
            try await runtimeB.handle(
                .provisionRole(RemoteWorkflowProvisionRequest(
                    roomID: projectQ,
                    runID: runQProv,
                    roleID: roleQ,
                    roleName: "AutoQ",
                    spec: AgentWorkflowAgentLaunchSpec(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/q", hostID: hostB),
                    record: AgentWorkflowProvisionedRole(roleID: roleQ, creationID: UUID(), pluginID: "codex", workingDirectory: "/work/q", startedAt: now, hostID: hostB),
                    authorizationExpiresAt: now.addingTimeInterval(3_600),
                    resolvedWorkingDirectory: "/work/q"
                )),
                caller: callerA
            )
        }
        try await waitUntil { provPEntered.value && provQEntered.value }

        let reserveQTask = Task {
            try await runtimeB.handle(
                .reserve(roomID: projectQ, runID: runQReserve, agentIDs: [instQ.agentID], authorizationExpiresAt: now.addingTimeInterval(3_600)),
                caller: callerA
            )
        }
        try await waitUntil { reserveQEntered.value }

        // Narrow authorization from [P, Q] -> [P] while P & Q operations are in flight!
        await allowed.setAllowed([projectP])
        try await delegatedB.revokeCoordinator(pairID: callerA.pairID, keepingRooms: [projectP])
        releaseProvP.continuation.yield()
        releaseProvP.continuation.finish()
        releaseProvQ.continuation.yield()
        releaseProvQ.continuation.finish()
        releaseReserveQ.continuation.yield()
        releaseReserveQ.continuation.finish()

        // Project P (still authorized!) MUST complete provisioning & reservation cleanly!
        let pResp = try await provPTask.value
        #expect(pResp.provisionedInstance?.agentID == instP.agentID)
        #expect(gateB.isWorkflowReserved(instP.agentID))

        // Project Q (removed!) MUST fail both provisioning and reservation with zero occupancy!
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await provQTask.value
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await reserveQTask.value
        }
        #expect(!gateB.isWorkflowReserved(instQ.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now) == [instP.agentID])
    }

    @Test("In-flight remote release RPC for the same requestID serializes before start retry so release never overtakes a live reservation (#8a/#8b)")
    func inFlightReleaseForSameRequestIDSerializesBeforeStartRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r6-8a-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let (_, rtB) = makePeer(pid: 931)
        let obsB = makeObservation(pid: 931, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB = try await storeB.reconcile([obsB])[0]
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, _ in true },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        enum ReleaseBehavior: Sendable {
            case offline
            case suspendThenSucceed
            case suspendThenFail
            case online
        }
        let dropReserveReplies = LockIsolated(true)
        let releaseBehavior = LockIsolated(ReleaseBehavior.offline)
        let reserveCountDuringSuspend = LockIsolated(0)
        let releaseSuspended = LockIsolated(false)
        let releaseStream1 = AsyncStream<Void>.makeStream()
        let releaseStream2 = AsyncStream<Void>.makeStream()
        defer {
            releaseStream1.continuation.finish()
            releaseStream2.continuation.finish()
        }
        let activeReleaseRunID = LockIsolated<UUID?>(nil)
        let run1 = UUID()
        let run2 = UUID()

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                if releaseSuspended.value {
                    reserveCountDuringSuspend.withValue { $0 += 1 }
                }
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
                if dropReserveReplies.value {
                    throw AgentWorkflowError("Simulated lost reserve reply")
                }
            },
            releaseReservation: { _, runID in
                switch releaseBehavior.value {
                case .offline:
                    throw AgentWorkflowError("Host B offline during rollback")
                case .suspendThenSucceed:
                    releaseSuspended.setValue(true)
                    activeReleaseRunID.setValue(runID)
                    for await _ in releaseStream1.stream {
                        break
                    }
                    releaseSuspended.setValue(false)
                    _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
                case .suspendThenFail:
                    releaseSuspended.setValue(true)
                    activeReleaseRunID.setValue(runID)
                    for await _ in releaseStream2.stream {
                        break
                    }
                    releaseSuspended.setValue(false)
                    throw AgentWorkflowError("Transient release timeout")
                case .online:
                    _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
                }
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let role = UUID()
        let node = AgentWorkflowNode(name: "Step", agentInstanceID: role, input: .init(text: "Go"))
        var def = AgentWorkflowDefinition(
            name: "Serialized Release",
            hostID: hostA,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            participants: [.init(agentInstanceID: role, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let expiresAt = now.addingTimeInterval(3_600)

        // Sub-case A: On-wire release for run1 SUCCEEDS on Host B while same-requestID retry waits behind it.
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: run1, authorizationExpiresAt: expiresAt, roleBindings: [role: instB.target], startRoomID: projectP)
        }
        #expect(try await storeA.pendingRemoteReleases()[run1] == [hostB])

        dropReserveReplies.setValue(false)
        releaseBehavior.setValue(.suspendThenSucceed)
        let drain1 = Task { try await serviceA.checkActiveRuns() }
        try await waitUntil { activeReleaseRunID.value == run1 }

        // Launch concurrent same-requestID retry while releaseReservation(run1) is still on the wire!
        let retry1 = Task {
            try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: run1, authorizationExpiresAt: expiresAt, roleBindings: [role: instB.target], startRoomID: projectP)
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(reserveCountDuringSuspend.value == 0)

        // Allow on-wire release to finish (Host B deletes reservation & writes tombstone) -> retry1 MUST fail
        // cleanly with AgentWorkflowStartRejection and leave zero split-brain active Run on Coordinator A!
        releaseBehavior.setValue(.online)
        releaseStream1.continuation.yield()
        releaseStream1.continuation.finish()
        try await drain1.value
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await retry1.value
        }
        #expect(try await storeA.snapshot().runs.isEmpty)
        #expect(!gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now).isEmpty)

        // Sub-case B (preserved path): On-wire release for run2 FAILS transiently -> once it exits wire,
        // same-requestID retry succeeds cleanly, clears disk queue, and keeps Host B reservation alive!
        dropReserveReplies.setValue(true)
        releaseBehavior.setValue(.offline)
        await #expect(throws: AgentWorkflowStartRejection.self) {
            _ = try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: run2, authorizationExpiresAt: expiresAt, roleBindings: [role: instB.target], startRoomID: projectP)
        }
        #expect(try await storeA.pendingRemoteReleases()[run2] == [hostB])

        dropReserveReplies.setValue(false)
        releaseBehavior.setValue(.suspendThenFail)
        let drain2 = Task { try await serviceA.checkActiveRuns() }
        try await waitUntil { activeReleaseRunID.value == run2 }

        let retry2 = Task {
            try await serviceA.start(definitionID: saved.id, expectedRevision: saved.revision, requestID: run2, authorizationExpiresAt: expiresAt, roleBindings: [role: instB.target], startRoomID: projectP)
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(reserveCountDuringSuspend.value == 0)

        releaseStream2.continuation.yield()
        releaseStream2.continuation.finish()
        try await drain2.value
        let committed = try await retry2.value
        #expect(committed.id == run2)
        #expect(gateB.isWorkflowReserved(instB.agentID))
        #expect(try await storeA.pendingRemoteReleases()[run2] == nil)

        // Subsequent online drain MUST NOT release the live committed run2!
        releaseBehavior.setValue(.online)
        try await serviceA.checkActiveRuns()
        #expect(gateB.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB.activeReservedAgentIDs(at: now) == [instB.agentID])
    }

    @Test("Revoking delegation while a delegated step is .running pauses Coordinator, rejects local CLI and late Stop, and never resurrects after 30 days (#2b/#8b)")
    func revocationWhileRunningPausesCoordinatorRejectsLocalCLIAndDoesNotResurrectAfter30Days() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r6-2b-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = LockIsolated(now)
        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let delegatedFileB = root.appendingPathComponent("db.json")
        let (peerB, rtB) = makePeer(pid: 932)
        let obsB = makeObservation(pid: 932, runtimeID: rtB, paneID: "%1", displayName: "B", workingDirectory: "/work/b")

        let gateB1 = AgentWorkflowInputGate(now: { clock.value })
        let storeB1 = AgentWorkflowStore(fileURL: root.appendingPathComponent("b1.json"), hostID: hostB, inputGate: gateB1)
        let instB = try await storeB1.reconcile([obsB])[0]
        let delegatedB1 = AgentWorkflowDelegatedStore(fileURL: delegatedFileB, hostID: hostB, inputGate: gateB1, now: { clock.value })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")
        let allowed = AllowedProjectsBox(allowed: [projectP])
        let submissions = RecordedSubmissions()

        let runtimeB1 = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB1,
            gate: gateB1,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { _ in [instB.agentID] },
            localOccupiedAgents: { [] },
            refreshCatalog: { [instB] },
            inspectInput: { $0 },
            submit: { live, file, _, beforeWrite, _ in
                let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                try beforeWrite { }
                await submissions.record(agentID: live.agentID, text: text)
            },
            verifyReplyOverride: { event, _ in event.text },
            now: { clock.value }
        )
        let agentServiceB1 = AgentWorkflowAgentService(
            store: storeB1,
            delegatedStore: delegatedB1,
            inspect: { _ in instB },
            synchronizeEvents: { _ in },
            now: { clock.value }
        )

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB1.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, exp in
                _ = try await runtimeB1.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
            },
            releaseReservation: { _, runID in
                _ = try await runtimeB1.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB1.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB1.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB1.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB1.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])
        let localTransportA = AgentWorkflowTransport(
            inspect: { $0 },
            prepare: { _, _ in },
            write: { _, _ in }
        )
        let composedTransportA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: localTransportA,
            remote: peerClient,
            now: { clock.value }
        )
        let runnerA = AgentWorkflowRunner(
            store: storeA,
            transport: composedTransportA,
            now: { clock.value },
            onFailure: { Issue.record("Runner A failure: \($0)") }
        )
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { await runnerA.schedule(runID: $0) },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { clock.value }
        )

        let roleB = UUID()
        let stepB = AgentWorkflowNode(
            name: "Review",
            agentInstanceID: roleB,
            input: .init(text: "Review this change"),
            allowsFinish: true,
            completion: .explicit
        )
        var def = AgentWorkflowDefinition(
            name: "Revoke While Running",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let saved = try await serviceA.save(def, expectedRevision: nil)
        let runID = UUID()
        _ = try await serviceA.start(
            definitionID: saved.id,
            expectedRevision: saved.revision,
            requestID: runID,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: projectP
        )

        try await waitUntil {
            guard await submissions.count(for: instB.agentID) == 1 else { return false }
            let run = try? await storeA.snapshot().runs.first { $0.id == runID }
            return run?.invocations.first?.status == .awaitingAcceptance
        }
        let callID = try #require(try await storeA.snapshot().runs.first { $0.id == runID }?.invocations.first?.id)

        // Participant B accepts T1 -> reconcile Coordinator A so BOTH sides are `.running`!
        let submitEvent = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .working,
            tmuxPane: instB.paneID,
            workflow: .init(kind: .submitted, nativeTurnID: "T1", transcriptPath: "/tmp/b.jsonl", text: "Review this change")
        )
        #expect(await runtimeB1.receivePluginEvent(submitEvent, peer: peerB))
        try await serviceA.reconcileRemoteRuns()
        let runningBeforeRevoke = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(runningBeforeRevoke.status == .running)
        #expect(runningBeforeRevoke.invocations.first?.status == .running)
        #expect(gateB1.isWorkflowReserved(instB.agentID))

        // Revoke Project delegation while the step is actively `.running`!
        await allowed.revokeAll()
        try await delegatedB1.revokeCoordinator(pairID: callerA.pairID)

        // 1. Participant B immediately transitions invocation to `.uncertain` and releases local occupancy.
        let revokedSnap = try await delegatedB1.invocationSnapshot(runID: runID, invocationID: callID, coordinatorPairID: callerA.pairID)
        #expect(revokedSnap.status == .uncertain)
        #expect(!revokedSnap.inputNotWritten)
        #expect(revokedSnap.issue?.contains("revoked") == true)
        #expect(!gateB1.isWorkflowReserved(instB.agentID))
        #expect(try await delegatedB1.activeReservedAgentIDs(at: clock.value).isEmpty)

        // 2. Local CLI commands (`completeStep`, `finish`) are denied and `status` reflects `.uncertain` / `paused`.
        let completeResp = await agentServiceB1.handle(
            JSONRPCRequest(id: "c1", method: "workflow.completeStep", params: ["invocationId": .string(callID.uuidString)]),
            peer: peerB
        )
        #expect(completeResp.error != nil)
        let finishResp = await agentServiceB1.handle(
            JSONRPCRequest(id: "c2", method: "workflow.finish", params: ["invocationId": .string(callID.uuidString), "reason": .string("Done")]),
            peer: peerB
        )
        #expect(finishResp.error != nil)
        let statusResp = await agentServiceB1.handle(
            JSONRPCRequest(id: "c3", method: "workflow.status", params: ["invocationId": .string(callID.uuidString)]),
            peer: peerB
        )
        #expect(statusResp.error == nil)
        #expect(statusResp.result?["runStatus"] == .string("paused"))
        #expect(statusResp.result?["status"] == .string("uncertain"))

        // 3. Late Stop event and late in-flight `recordSucceeded` CANNOT flip revoked `.uncertain` back to `.succeeded`.
        let stopEvent = PluginEvent(
            pluginID: "codex",
            sessionID: instB.conversationID,
            state: .idle,
            tmuxPane: instB.paneID,
            workflow: .init(kind: .stopCandidate, nativeTurnID: "T1", transcriptPath: "/tmp/b.jsonl", text: "Late answer")
        )
        #expect(await runtimeB1.receivePluginEvent(stopEvent, peer: peerB) == false)
        let afterLateRecord = try await delegatedB1.recordSucceeded(
            invocationID: callID,
            turnID: "T1",
            transcriptPath: "/tmp/b.jsonl",
            text: "Late answer"
        )
        #expect(afterLateRecord.status == .uncertain)

        // 4. Coordinator A reconciles -> pauses Run with `.uncertain` recovery instead of stalling in `.running`!
        try await serviceA.reconcileRemoteRuns()
        let reconciledRun = try #require(try await storeA.snapshot().runs.first { $0.id == runID })
        #expect(reconciledRun.status == .paused)
        #expect(reconciledRun.invocations.first?.status == .uncertain)

        // 5. Advance > 30 days and restart Participant Host B -> aged invocation & tombstone prune together;
        // zero occupancy resurrection and fresh local Workflow starts cleanly!
        clock.withValue { $0 = $0.addingTimeInterval(31 * 86_400) }
        let gateB2 = AgentWorkflowInputGate(now: { clock.value })
        let storeB2 = AgentWorkflowStore(fileURL: root.appendingPathComponent("b2.json"), hostID: hostB, inputGate: gateB2)
        let localInstB = try await storeB2.reconcile([obsB])[0]
        let delegatedB2 = AgentWorkflowDelegatedStore(fileURL: delegatedFileB, hostID: hostB, inputGate: gateB2, now: { clock.value })

        #expect(try await delegatedB2.activeReservedAgentIDs(at: clock.value).isEmpty)
        #expect(!gateB2.isWorkflowReserved(localInstB.agentID))
        let prunedArchive = try await delegatedB2.snapshot()
        #expect(prunedArchive.invocations.isEmpty)
        #expect(prunedArchive.revokedOrReleasedRunKeys == nil)

        let localNode = AgentWorkflowNode(name: "Local", agentInstanceID: localInstB.id)
        let localDef = try await storeB2.saveDefinition(
            AgentWorkflowDefinition(name: "Local After 30d", hostID: hostB, nodes: [localNode], edges: [], entryNodeID: localNode.id),
            expectedRevision: nil
        )
        let localRun = try await storeB2.start(
            definitionID: localDef.id,
            expectedRevision: localDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        )
        #expect(localRun.status == .running)
    }

    @Test("Cross-Host remote model queries return Host B models for shared directory, enforce auth/membership/restart/version, and never fall back to Host A")
    func crossHostRemoteModelQueriesEnforceDelegationMembershipCapabilityAndRestartSafety() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-remote-models-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let hostOld = UUID()
        let sharedDir = "/work/shared"

        let (_, rtB1) = makePeer(pid: 941)
        let paneBUUID = UUID()
        let obsB1 = makeObservation(pid: 941, runtimeID: rtB1, paneID: "%1", paneUUID: paneBUUID, displayName: "Agent B", workingDirectory: sharedDir)
        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let instB1 = try await storeB.reconcile([obsB1])[0]

        let liveObsB = LockIsolated(obsB1)
        let allowed = AllowedProjectsBox(allowed: [projectP])
        let membership = MembershipBox(members: [.init(hostID: hostB, paneID: paneBUUID)])
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let hostALaunchCalls = LockIsolated(0)
        let hostAModelCalls = LockIsolated(0)
        let hostBLaunchObservedDirs = LockIsolated<[String?]>([])
        let hostBModels = [AgentModelOption(id: "gpt-b-account", name: "Host B Model", efforts: ["medium", "xhigh"], defaultEffort: "xhigh")]
        let hostAModels = [AgentModelOption(id: "gpt-a-account", name: "Host A Model", efforts: ["low"], defaultEffort: "low")]

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { pid in
                guard pid == projectP else { return [] }
                return await membership.allMembers()
            },
            localOccupiedAgents: { [] },
            refreshCatalog: { try await storeB.reconcile([liveObsB.value]) },
            launchCatalog: { pluginID, providerID, workingDirectory, _ in
                if pluginID != nil {
                    hostBLaunchObservedDirs.withValue { $0.append(workingDirectory) }
                }
                return AgentWorkflowLaunchCatalog(
                    engines: [.init(id: "codex", name: "Codex", providers: [.init(id: "acct-b", name: "Account B")], defaultProviderID: nil, supportsLaunchModelSelection: true)],
                    sessions: [],
                    models: pluginID == nil ? nil : hostBModels,
                    modelsUnavailableReason: providerID == "broken" ? "Provider broken on B" : nil
                )
            },
            inspectInput: { $0 },
            loadModels: { instance, _ in
                AgentModelSnapshot(
                    runtimeID: instance.processRuntimeID,
                    models: hostBModels,
                    selection: .init(model: "gpt-b-account", effort: "xhigh"),
                    unavailableReason: nil
                )
            },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { hostID, pid, runID in
                if hostID == hostOld {
                    // Simulate older Participant Host omitting `supportsRemoteModels`.
                    return RemoteWorkflowResponse(instances: [], homeDirectory: "/Users/old", launchCatalog: .init(engines: [], sessions: []))
                }
                return try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA)
            },
            reserve: { _, pid, runID, agentIDs, exp in
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: exp), caller: callerA)
            },
            releaseReservation: { _, runID in
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            dispatchInvocation: { _, req in try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation) },
            invocationStatus: { _, runID, invID in try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation) },
            invocationResultText: { _, runID, invID, offset in try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText) },
            controlInvocation: { _, pid, runID, invID, action in try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation) },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in },
            launchModelCatalog: { hostID, pid, pluginID, providerID, refresh, workingDirectory in
                if hostID == hostOld {
                    throw AgentWorkflowError("Update CtrlX on Old Mac to load remote models and effort options.")
                }
                let resp = try await runtimeB.handle(
                    .launchModelCatalog(roomID: pid, pluginID: pluginID, providerID: providerID, refresh: refresh, workingDirectory: workingDirectory),
                    caller: callerA
                )
                return try #require(resp.launchCatalog)
            },
            instanceModels: { hostID, pid, instance, refresh in
                if hostID == hostOld {
                    throw AgentWorkflowError("Update CtrlX on Old Mac to load remote models and effort options.")
                }
                let resp = try await runtimeB.handle(
                    .instanceModels(roomID: pid, instance: instance, refresh: refresh),
                    caller: callerA
                )
                return try #require(resp.modelSnapshot)
            }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let (_, rtA) = makePeer(pid: 940)
        let obsA = makeObservation(pid: 940, runtimeID: rtA, paneID: "%1", displayName: "Agent A", workingDirectory: sharedDir)
        let instA = try await storeA.reconcile([obsA])[0]

        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { _ in },
            models: { inst, _ in
                hostAModelCalls.withValue { $0 += 1 }
                return AgentModelSnapshot(runtimeID: inst.processRuntimeID, models: hostAModels, selection: .init(model: "gpt-a-account", effort: "low"), unavailableReason: nil)
            },
            launchCatalog: { _, _, _, _ in
                hostALaunchCalls.withValue { $0 += 1 }
                return AgentWorkflowLaunchCatalog(engines: [], sessions: [], models: hostAModels)
            },
            remotePeerClient: peerClient,
            verifyRoomMembership: { pid, required in
                guard pid == projectP else { throw AgentWorkflowError("Project not found") }
                for member in required {
                    guard await membership.contains(member) else {
                        throw AgentWorkflowError("Agent no longer belongs to this Project.")
                    }
                }
            },
            roomCatalogProvider: { pid in
                let respB = try await peerClient.catalog(hostB, pid, nil)
                let respOld = try await peerClient.catalog(hostOld, pid, nil)
                return AgentWorkflowRoomCatalog(
                    roomID: pid,
                    instances: [instA] + (respB.instances ?? []),
                    hosts: [
                        .init(hostID: hostA, hostName: "Mac A", isConnected: true, isAuthorized: true, supportsRemoteModels: true),
                        .init(hostID: hostB, hostName: "Mac B", isConnected: true, isAuthorized: true, launchCatalog: respB.launchCatalog, supportsRemoteModels: respB.supportsRemoteModels ?? false),
                        .init(hostID: hostOld, hostName: "Old Mac", isConnected: true, isAuthorized: true, launchCatalog: respOld.launchCatalog, supportsRemoteModels: respOld.supportsRemoteModels ?? false),
                    ]
                )
            },
            now: { now }
        )

        // 1. Mobile Viewer paired ONLY with Coordinator A fetches roomCatalog -> sees capability on B and `false` on Old Mac.
        let catResp = try await serviceA.handle(
            ManageAgentWorkflows(.roomCatalog(roomID: projectP), expectedHostID: hostA, roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion)
        )
        #expect(catResp.roomCatalog?.hostStatus(for: hostB)?.supportsRemoteModels == true)
        #expect(catResp.roomCatalog?.hostStatus(for: hostOld)?.supportsRemoteModels == false)

        // 2. Remote launch model query for `/work/shared` returns Host B's models & efforts (NOT Host A's).
        let remoteLaunchResp = try await serviceA.handle(
            ManageAgentWorkflows(
                .remoteLaunchModelCatalog(
                    roomID: projectP,
                    targetHostID: hostB,
                    pluginID: "codex",
                    providerID: nil,
                    refresh: true,
                    workingDirectory: sharedDir
                ),
                expectedHostID: hostA,
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            )
        )
        #expect(remoteLaunchResp.launchCatalog?.models == hostBModels)
        #expect(hostBLaunchObservedDirs.value == [sharedDir])
        #expect(hostALaunchCalls.value == 0)

        // 3. Remote bound Agent model query returns Host B's live model snapshot (NOT Host A's).
        let remoteInstResp = try await serviceA.handle(
            ManageAgentWorkflows(
                .remoteInstanceModels(roomID: projectP, targetHostID: hostB, instanceID: instB1.id, refresh: true),
                expectedHostID: hostA,
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            )
        )
        #expect(remoteInstResp.modelSnapshot?.models == hostBModels)
        #expect(remoteInstResp.modelSnapshot?.selection == .init(model: "gpt-b-account", effort: "xhigh"))
        #expect(hostAModelCalls.value == 0)

        // 4. Legacy v16 client (roomWorkflowVersion == nil) is blocked from remote model queries while local Host A queries still work.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteLaunchModelCatalog(roomID: projectP, targetHostID: hostB, pluginID: "codex", providerID: nil, refresh: false, workingDirectory: sharedDir),
                    expectedHostID: hostA,
                    roomWorkflowVersion: nil
                )
            )
        }
        let localModelsResp = try await serviceA.handle(
            ManageAgentWorkflows(.models(instanceID: instA.id, refresh: false), expectedHostID: hostA, roomWorkflowVersion: nil)
        )
        #expect(localModelsResp.modelSnapshot?.models == hostAModels)
        let hostAModelsAfterLocal = hostAModelCalls.value

        // 5. Old Participant Host fails closed with explicit update error and ZERO fallback to Host A.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteLaunchModelCatalog(roomID: projectP, targetHostID: hostOld, pluginID: "codex", providerID: nil, refresh: false, workingDirectory: sharedDir),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        #expect(hostALaunchCalls.value == 0)

        // 6. Agent restart on Host B (new processRuntimeID) fails closed on `.remoteInstanceModels`.
        let (_, rtB2) = makePeer(pid: 942, startSeconds: 1_700_000_500)
        liveObsB.setValue(makeObservation(pid: 942, runtimeID: rtB2, paneID: "%1", paneUUID: paneBUUID, displayName: "Agent B", workingDirectory: sharedDir))
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteInstanceModels(roomID: projectP, targetHostID: hostB, instanceID: instB1.id, refresh: false),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        #expect(hostAModelCalls.value == hostAModelsAfterLocal)
        liveObsB.setValue(obsB1)

        // 7. Removing Agent B from Project P blocks `.remoteInstanceModels`.
        await membership.remove(.init(hostID: hostB, paneID: paneBUUID))
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteInstanceModels(roomID: projectP, targetHostID: hostB, instanceID: instB1.id, refresh: false),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        #expect(hostAModelCalls.value == hostAModelsAfterLocal)

        // 8. Revoking delegation on Host B blocks BOTH `.remoteLaunchModelCatalog` and `.remoteInstanceModels` with zero fallback to Host A.
        await allowed.revokeAll()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteLaunchModelCatalog(roomID: projectP, targetHostID: hostB, pluginID: "codex", providerID: nil, refresh: false, workingDirectory: sharedDir),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        #expect(hostALaunchCalls.value == 0)
    }

    @Test("Parallel local background-work recovery and remote delegated step preserve local-Host boundary without duplicate remote submission")
    func parallelLocalBackgroundRecoveryAndRemoteStepPreserveBoundaries() async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-bg-parallel-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }

            let projectP = UUID()
            let hostA = UUID()
            let hostB = UUID()
            let (_, rtA) = makePeer(pid: 945)
            let (_, rtB) = makePeer(pid: 946)
            let paneAUUID = UUID()
            let paneBUUID = UUID()
            let convA = UUID().uuidString.lowercased()
            let logsA = root.appendingPathComponent("brain/\(convA)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logsA, withIntermediateDirectories: true)
            let transcriptA = logsA.appendingPathComponent("transcript_full.jsonl")

            let obsA = AgentWorkflowObservation(
                pluginID: "antigravity",
                processID: 945,
                processRuntimeID: rtA,
                workspacePane: .init(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: paneAUUID),
                paneID: "%1",
                conversationID: convA,
                displayName: "Local AGY A",
                workingDirectory: root.path,
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let obsB = makeObservation(pid: 946, runtimeID: rtB, paneID: "%2", paneUUID: paneBUUID, displayName: "Remote B", workingDirectory: "/work/b")

            let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
            let instA = try await storeA.reconcile([obsA])[0]
            let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
            let instB = try await storeB.reconcile([obsB])[0]
            _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instB])

            let remoteDispatches = LockIsolated(0)
            let peerClient = RemoteWorkflowPeerClient(
                catalog: { _, _, _ in RemoteWorkflowResponse(instances: [instB], homeDirectory: "/Users/bob", supportsRemoteModels: true) },
                reserve: { _, _, _, _, _ in },
                releaseReservation: { _, _ in },
                dispatchInvocation: { _, req in
                    remoteDispatches.withValue { $0 += 1 }
                    return RemoteWorkflowInvocationSnapshot(
                        runID: req.runID,
                        invocationID: req.invocation.id,
                        status: .running,
                        instance: instB,
                        nativeTurnID: "turn-b-1",
                        transcriptPath: "/tmp/b.jsonl"
                    )
                },
                invocationStatus: { _, runID, invID in
                    RemoteWorkflowInvocationSnapshot(
                        runID: runID,
                        invocationID: invID,
                        status: .running,
                        instance: instB,
                        nativeTurnID: "turn-b-1",
                        transcriptPath: "/tmp/b.jsonl"
                    )
                },
                invocationResultText: { _, _, _, _ in AgentWorkflowTextPage(text: "", nextOffset: nil, totalBytes: 0) },
                controlInvocation: { _, _, runID, invID, _ in
                    RemoteWorkflowInvocationSnapshot(runID: runID, invocationID: invID, status: .running, instance: instB)
                },
                provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
                verifyCandidate: { _, _, _, _ in }
            )

            let inspectedRemoteForBg = LockIsolated(false)
            let recovery = AgentWorkflowResultRecovery(
                store: storeA,
                inspect: { inst in
                    if inst.hostID != hostA { inspectedRemoteForBg.setValue(true) }
                    return inst
                },
                inspectReadiness: { inst in
                    if inst.hostID != hostA { inspectedRemoteForBg.setValue(true) }
                    return inst
                },
                inspectActiveSession: { inst in
                    if inst.hostID != hostA { inspectedRemoteForBg.setValue(true) }
                    return inst
                },
                activeSessionCommitGuard: { _ in { true } },
                provider: { pluginID -> (any AgentWorkflowProviding)? in
                    pluginID == "antigravity" ? AntigravityPluginCore(sidecar: EchoPluginCore()) : nil
                },
                originalProcessHasExited: { _ in false }
            )

            let serviceA = AgentWorkflowService(
                store: storeA,
                scan: { _ in [obsA] },
                schedule: { _ in },
                recoverResults: { try await recovery.recover($0) },
                backgroundRecovery: recovery,
                remotePeerClient: peerClient,
                verifyRoomMembership: { _, _ in },
                now: { now }
            )

            // Parallel Project P workflow: Start -> [Local AGY Step A, Remote Codex Step B] -> Join.
            let roleA = UUID()
            let roleB = UUID()
            let startNode = AgentWorkflowNode(name: "Start", content: .init(text: "Kickoff"))
            let stepA = AgentWorkflowNode(name: "Local BG", agentInstanceID: roleA, input: .init(text: "Run local background check"))
            let stepB = AgentWorkflowNode(name: "Remote Work", agentInstanceID: roleB, input: .init(text: "Remote task"))
            let join = AgentWorkflowNode(name: "Join", agentInstanceID: roleA, input: .init(text: "Summarize"))
            var def = AgentWorkflowDefinition(
                name: "Parallel BG + Remote",
                hostID: hostA,
                nodes: [startNode, stepA, stepB, join],
                edges: [
                    .init(source: startNode.id, target: stepA.id),
                    .init(source: startNode.id, target: stepB.id),
                    .init(source: stepA.id, target: join.id),
                    .init(source: stepB.id, target: join.id),
                ],
                entryNodeID: startNode.id,
                participants: [.init(agentInstanceID: roleA, name: "A"), .init(agentInstanceID: roleB, name: "B")]
            )
            def.usesRoles = true
            let saved = try await serviceA.save(def, expectedRevision: nil)
            let started = try await serviceA.start(
                definitionID: saved.id,
                expectedRevision: saved.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleBindings: [roleA: instA.target, roleB: instB.target],
                startRoomID: projectP
            )

            // Prepare both parallel invocations: Local Step A accepted + active background work, Remote Step B `.running` on Host B.
            var run = try await storeA.update(runID: started.id) { execution in
                _ = try execution.prepareInvocation(nodeID: startNode.id, now: now)
                let callA = try execution.prepareInvocation(nodeID: stepA.id, now: now)
                try execution.beginWriting(invocationID: callA.id, instance: instA, now: now)
                try execution.didWrite(invocationID: callA.id)
                try execution.accept(invocationID: callA.id, instance: instA, nativeTurnID: "step-0", transcriptPath: transcriptA.path)
                let callB = try execution.prepareInvocation(nodeID: stepB.id, now: now)
                try execution.beginWriting(invocationID: callB.id, instance: instB, now: now)
                try execution.didWrite(invocationID: callB.id)
                try execution.accept(invocationID: callB.id, instance: instB, nativeTurnID: "turn-b-1", transcriptPath: "/tmp/b.jsonl")
            }
            let callA = try #require(run.invocations.first { $0.nodeID == stepA.id })
            let callB = try #require(run.invocations.first { $0.nodeID == stepB.id })

            // Write real AGY transcript + summary DB + native steps DB proving Local Step A has active background work.
            let promptA = callA.submissionText(pluginID: "antigravity")
            let rowsA: [[String: Any]] = [
                ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "<USER_REQUEST>\n\(promptA)\n</USER_REQUEST>"],
                ["step_index": 1, "type": "GENERIC", "source": "MODEL", "status": "RUNNING", "content": "bg-task-1"],
                ["step_index": 2, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "Local bg running", "tool_calls": []],
            ]
            try rowsA.reduce(into: Data()) { buf, row in
                try buf.append(JSONSerialization.data(withJSONObject: row))
                buf.append(10)
            }.write(to: transcriptA)
            var sumDB: OpaquePointer?
            try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &sumDB) == SQLITE_OK)
            defer { sqlite3_close(sumDB) }
            try #require(sqlite3_exec(
                sumDB,
                "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(convA)','CASCADE_RUN_STATUS_IDLE',1,3,'rev-1');",
                nil, nil, nil
            ) == SQLITE_OK)
            let nativeDBPath = root.appendingPathComponent("conversations/\(convA).db")
            try FileManager.default.createDirectory(at: nativeDBPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            var nativeDB: OpaquePointer?
            try #require(sqlite3_open(nativeDBPath.path, &nativeDB) == SQLITE_OK)
            defer { sqlite3_close(nativeDB) }
            try #require(sqlite3_exec(
                nativeDB,
                "CREATE TABLE steps(idx,step_type,status); INSERT INTO steps VALUES(0,14,3); INSERT INTO steps VALUES(1,132,2); INSERT INTO steps VALUES(2,15,3);",
                nil, nil, nil
            ) == SQLITE_OK)

            _ = try await storeA.recordCompletionEvidence(.init(
                runID: run.id,
                invocation: callA,
                instance: instA,
                candidate: .init(kind: .stopCandidate, nativeTurnID: "step-0", transcriptPath: transcriptA.path, text: "Local bg running", hasPendingWork: true)
            ))

            // Pause Local Step A as `.uncertain` while Remote Step B remains `.running` on Host B.
            run = try await storeA.update(runID: run.id) { execution in
                execution.waitForResult(invocationID: callA.id, turnID: "step-0", reason: "Host restarted. Verify the native turn before continuing; do not resend.")
            }
            #expect(run.status == .paused)
            #expect(run.invocations.first(where: { $0.id == callA.id })?.status == .uncertain)
            #expect(run.invocations.first(where: { $0.id == callB.id })?.status == .running)

            // Part A: `serviceA.resume` resumes passive background monitoring on Local Step A (.uncertain -> .running),
            // leaves Remote Step B `.running` untouched, NEVER inspects Host B via local backgroundRecovery, and causes 0 remote dispatches!
            let resumed = try await serviceA.resume(runID: run.id, expectedRevision: run.revision)
            #expect(resumed.status == .running)
            #expect(resumed.invocations.first(where: { $0.id == callA.id })?.status == .running)
            #expect(resumed.invocations.first(where: { $0.id == callB.id })?.status == .running)
            #expect(!inspectedRemoteForBg.value)
            #expect(remoteDispatches.value == 0)

            // Part B: If Remote Step B becomes `.uncertain` with a pending receipt, local `backgroundRecovery` and `store.resume`
            // strictly refuse to apply local background-monitoring recovery to a remote Host B invocation.
            _ = try await storeA.recordCompletionEvidence(.init(
                runID: run.id,
                invocation: callB,
                instance: instB,
                candidate: .init(kind: .stopCandidate, nativeTurnID: "turn-b-1", transcriptPath: "/tmp/b.jsonl", text: "Remote bg", hasPendingWork: true)
            ))
            let pausedRemote = try await storeA.update(runID: run.id) { execution in
                execution.waitForResult(invocationID: callB.id, turnID: "turn-b-1", reason: "Remote Host B step became uncertain.")
            }
            #expect(pausedRemote.status == .paused)
            #expect(pausedRemote.invocations.first(where: { $0.id == callB.id })?.status == .uncertain)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await serviceA.resume(runID: pausedRemote.id, expectedRevision: pausedRemote.revision)
            }
            let afterBlocked = try #require(try await storeA.snapshot().runs.first { $0.id == pausedRemote.id })
            #expect(afterBlocked.status == .paused)
            #expect(afterBlocked.invocations.first(where: { $0.id == callB.id })?.status == .uncertain)
            #expect(!inspectedRemoteForBg.value)
            #expect(remoteDispatches.value == 0)
        }
    }

    @Test("Round 1 Review (#1/#3/#5): In-flight revocation/member removal fails closed across catalog & model queries, same-process conversation switch is rejected pre- and mid-query, and production capability gate sends zero model RPCs to old/downgraded Host B")
    func round1ReviewFixesInFlightRevocationConversationSwitchAndProductionCapabilityGate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let paneBUUID = UUID()
        let (_, rtB) = makePeer(pid: 960)
        let obsConvX = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 960,
            processRuntimeID: rtB,
            workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: paneBUUID),
            paneID: "%1",
            conversationID: "conv-X",
            displayName: "Agent B",
            workingDirectory: "/work/shared",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let obsConvY = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 960,
            processRuntimeID: rtB,
            workspacePane: obsConvX.workspacePane,
            paneID: "%1",
            conversationID: "conv-Y",
            displayName: "Agent B",
            workingDirectory: "/work/shared",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let instX = try await storeB.reconcile([obsConvX])[0]
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowed = AllowedProjectsBox(allowed: [projectP])
        let membership = MembershipBox(members: [.init(hostID: hostB, paneID: paneBUUID)])
        let liveObsB = LockIsolated(obsConvX)
        let launchGate = SuspensionGate()
        let instanceModelGate = SuspensionGate()
        let catalogGate = SuspensionGate()
        let hostBInstanceCalls = LockIsolated(0)

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { pid in pid == projectP ? await membership.allMembers() : [] },
            localOccupiedAgents: { [] },
            refreshCatalog: {
                await catalogGate.pauseIfArmed()
                return try await storeB.reconcile([liveObsB.value])
            },
            launchCatalog: { pluginID, _, _, _ in
                if pluginID != nil {
                    await launchGate.pauseIfArmed()
                }
                return AgentWorkflowLaunchCatalog(
                    engines: [.init(id: "codex", name: "Codex", supportsLaunchModelSelection: true)],
                    sessions: [],
                    models: pluginID == nil ? nil : [.init(id: "model-b", name: "Model B", efforts: ["high"], defaultEffort: "high")]
                )
            },
            inspectInput: { $0 },
            loadModels: { instance, _ in
                hostBInstanceCalls.withValue { $0 += 1 }
                await instanceModelGate.pauseIfArmed()
                // Intentionally omit `conversationID` here to prove Host B's post-load live check catches mid-query switch!
                return AgentModelSnapshot(
                    runtimeID: instance.processRuntimeID,
                    models: [.init(id: "model-b", name: "Model B", efforts: ["high"], defaultEffort: "high")],
                    selection: .init(model: "model-b", effort: "high"),
                    unavailableReason: nil,
                    conversationID: nil
                )
            },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        // --- #1a: In-flight delegation revocation during `.launchModelCatalog` fails closed ---
        await launchGate.arm()
        let launchTask = Task {
            try await runtimeB.handle(
                .launchModelCatalog(roomID: projectP, pluginID: "codex", providerID: nil, refresh: true, workingDirectory: "/work/shared"),
                caller: callerA
            )
        }
        try await waitUntil { await launchGate.isSuspended() }
        await allowed.revokeAll()
        await launchGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await launchTask.value
        }

        // --- #1b: In-flight revocation during `.instanceModels` fails closed ---
        await allowed.setAllowed([projectP])
        await instanceModelGate.arm()
        let instRevokeTask = Task {
            try await runtimeB.handle(.instanceModels(roomID: projectP, instance: instX, refresh: true), caller: callerA)
        }
        try await waitUntil { await instanceModelGate.isSuspended() }
        await allowed.revokeAll()
        await instanceModelGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await instRevokeTask.value
        }

        // --- #1c: In-flight Project member removal during `.instanceModels` fails closed ---
        await allowed.setAllowed([projectP])
        await instanceModelGate.arm()
        let instRemoveTask = Task {
            try await runtimeB.handle(.instanceModels(roomID: projectP, instance: instX, refresh: true), caller: callerA)
        }
        try await waitUntil { await instanceModelGate.isSuspended() }
        await membership.remove(.init(hostID: hostB, paneID: paneBUUID))
        await instanceModelGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await instRemoveTask.value
        }

        // --- #1d (Sibling): In-flight revocation during `.catalog` fails closed ---
        await membership.add(.init(hostID: hostB, paneID: paneBUUID))
        await catalogGate.arm()
        let catalogTask = Task {
            try await runtimeB.handle(.catalog(roomID: projectP, runID: nil), caller: callerA)
        }
        try await waitUntil { await catalogGate.isSuspended() }
        await allowed.revokeAll()
        await catalogGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await catalogTask.value
        }

        // --- #3a: Same-process mid-query conversation switch (conv-X -> conv-Y) on Host B fails closed even if snapshot omits conversationID ---
        await allowed.setAllowed([projectP])
        liveObsB.setValue(obsConvX)
        await instanceModelGate.arm()
        let midSwitchTask = Task {
            try await runtimeB.handle(.instanceModels(roomID: projectP, instance: instX, refresh: true), caller: callerA)
        }
        try await waitUntil { await instanceModelGate.isSuspended() }
        liveObsB.setValue(obsConvY)
        await instanceModelGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await midSwitchTask.value
        }

        // --- #3b: Same-process conversation switch cached on Coordinator A (same instance.id!) is rejected before hitting Host B ---
        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instX])
        let instY = try await storeB.reconcile([obsConvY])[0]
        #expect(instY.id == instX.id)
        #expect(instY.processRuntimeID == instX.processRuntimeID)
        #expect(instY.conversationID == "conv-Y")
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: projectP, instances: [instY])

        let remoteModelRPCs = LockIsolated(0)
        let hostBSupportsRemoteModels = LockIsolated(true)
        let gatedPeerClient = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in
                try AppCoordinator.validateRemoteWorkflowPeerCapabilities(
                    request: .catalog(roomID: pid, runID: runID),
                    isConnected: true,
                    hostRoomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
                    hostSupportsRemoteModels: hostBSupportsRemoteModels.value,
                    hostName: "Mac B"
                )
                return try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA)
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in },
            launchModelCatalog: { _, pid, pluginID, providerID, refresh, dir in
                let req = RemoteWorkflowRequest.launchModelCatalog(
                    roomID: pid,
                    pluginID: pluginID,
                    providerID: providerID,
                    refresh: refresh,
                    workingDirectory: dir
                )
                try AppCoordinator.validateRemoteWorkflowPeerCapabilities(
                    request: req,
                    isConnected: true,
                    hostRoomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
                    hostSupportsRemoteModels: hostBSupportsRemoteModels.value,
                    hostName: "Mac B"
                )
                remoteModelRPCs.withValue { $0 += 1 }
                return try #require(try await runtimeB.handle(req, caller: callerA).launchCatalog)
            },
            instanceModels: { _, pid, inst, refresh in
                let req = RemoteWorkflowRequest.instanceModels(roomID: pid, instance: inst, refresh: refresh)
                try AppCoordinator.validateRemoteWorkflowPeerCapabilities(
                    request: req,
                    isConnected: true,
                    hostRoomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
                    hostSupportsRemoteModels: hostBSupportsRemoteModels.value,
                    hostName: "Mac B"
                )
                remoteModelRPCs.withValue { $0 += 1 }
                return try #require(try await runtimeB.handle(req, caller: callerA).modelSnapshot)
            }
        )
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [] },
            schedule: { _ in },
            remotePeerClient: gatedPeerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let callsBeforeCoordConvReject = hostBInstanceCalls.value
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteInstanceModels(
                        roomID: projectP,
                        targetHostID: hostB,
                        instanceID: instX.id,
                        refresh: true,
                        expectedConversationID: "conv-X"
                    ),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        #expect(hostBInstanceCalls.value == callsBeforeCoordConvReject)
        #expect(remoteModelRPCs.value == 0)

        // Preserved path: matching current conversation `conv-Y` succeeds cleanly when Host B supports remote models.
        let matchingConvResp = try await serviceA.handle(
            ManageAgentWorkflows(
                .remoteInstanceModels(
                    roomID: projectP,
                    targetHostID: hostB,
                    instanceID: instY.id,
                    refresh: true,
                    expectedConversationID: "conv-Y"
                ),
                expectedHostID: hostA,
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            )
        )
        #expect(matchingConvResp.modelSnapshot?.models.map(\.id) == ["model-b"])
        #expect(remoteModelRPCs.value == 1)

        // --- #5: Old v1 Host B / reconnect downgrade (`hostSupportsRemoteModels == false`) sends ZERO model RPCs,
        // while preserving existing v1 non-model `.catalog` compatibility ---
        hostBSupportsRemoteModels.setValue(false)
        let rpcsBeforeDowngrade = remoteModelRPCs.value
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteLaunchModelCatalog(
                        roomID: projectP,
                        targetHostID: hostB,
                        pluginID: "codex",
                        providerID: nil,
                        refresh: false,
                        workingDirectory: "/work/shared"
                    ),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.handle(
                ManageAgentWorkflows(
                    .remoteInstanceModels(
                        roomID: projectP,
                        targetHostID: hostB,
                        instanceID: instY.id,
                        refresh: false,
                        expectedConversationID: "conv-Y"
                    ),
                    expectedHostID: hostA,
                    roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
                )
            )
        }
        #expect(remoteModelRPCs.value == rpcsBeforeDowngrade)
        // Non-model v1 `.catalog` still passes capability validation on old v1 Host B.
        #expect(throws: Never.self) {
            try AppCoordinator.validateRemoteWorkflowPeerCapabilities(
                request: .catalog(roomID: projectP, runID: nil),
                isConnected: true,
                hostRoomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion,
                hostSupportsRemoteModels: false,
                hostName: "Mac B"
            )
        }
    }

    @Test("Round 2/3 Review (#1): Revoking delegation or removing Project membership during the final roomMembers or second refreshCatalog await fails closed across catalog, launchModelCatalog, and instanceModels while preserving normal authorized queries")
    func round2ReviewFixesFinalAuthCheckAfterLastAsyncAwait() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-xw-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectP = UUID()
        let hostB = UUID()
        let paneBUUID = UUID()
        let (_, rtB) = makePeer(pid: 970)
        let obsB = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 970,
            processRuntimeID: rtB,
            workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: paneBUUID),
            paneID: "%1",
            conversationID: "conv-b-final",
            displayName: "Agent B",
            workingDirectory: "/work/shared",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b.json"), hostID: hostB)
        let gateB = AgentWorkflowInputGate(now: { now })
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("db.json"), hostID: hostB, inputGate: gateB, now: { now })
        let instB = try await storeB.reconcile([obsB])[0]
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let allowed = AllowedProjectsBox(allowed: [projectP])
        let membership = MembershipBox(members: [.init(hostID: hostB, paneID: paneBUUID)])
        let membersCallCount = LockIsolated(0)
        let refreshCallCount = LockIsolated(0)
        let pauseOnMembersCallNumber = LockIsolated<Int?>(nil)
        let pauseOnRefreshCallNumber = LockIsolated<Int?>(nil)
        let finalMembersGate = SuspensionGate()
        let secondRefreshGate = SuspensionGate()

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("btmp"),
            isAuthorized: { _, pid in await allowed.contains(pid) },
            roomMembers: { pid in
                let call = membersCallCount.withValue { count -> Int in
                    count += 1
                    return count
                }
                if pauseOnMembersCallNumber.value == call {
                    await finalMembersGate.pauseIfArmed()
                }
                return pid == projectP ? await membership.allMembers() : []
            },
            localOccupiedAgents: { [] },
            refreshCatalog: {
                let call = refreshCallCount.withValue { count -> Int in
                    count += 1
                    return count
                }
                if pauseOnRefreshCallNumber.value == call {
                    await secondRefreshGate.pauseIfArmed()
                }
                return try await storeB.reconcile([obsB])
            },
            launchCatalog: { pluginID, _, _, _ in
                AgentWorkflowLaunchCatalog(
                    engines: [.init(id: "codex", name: "Codex", supportsLaunchModelSelection: true)],
                    sessions: [],
                    models: pluginID == nil ? nil : [.init(id: "model-b", name: "Model B", efforts: ["high"], defaultEffort: "high")]
                )
            },
            inspectInput: { $0 },
            loadModels: { instance, _ in
                AgentModelSnapshot(
                    runtimeID: instance.processRuntimeID,
                    models: [.init(id: "model-b", name: "Model B", efforts: ["high"], defaultEffort: "high")],
                    selection: .init(model: "model-b", effort: "high"),
                    unavailableReason: nil,
                    conversationID: instance.conversationID
                )
            },
            submit: { _, _, _, beforeWrite, _ in try beforeWrite { } },
            now: { now }
        )

        // 1. `.launchModelCatalog`: revoke during the FINAL (2nd) `roomMembers` await -> must fail closed!
        membersCallCount.setValue(0)
        pauseOnMembersCallNumber.setValue(2)
        await finalMembersGate.arm()
        let launchTask = Task {
            try await runtimeB.handle(
                .launchModelCatalog(roomID: projectP, pluginID: "codex", providerID: nil, refresh: true, workingDirectory: "/work/shared"),
                caller: callerA
            )
        }
        try await waitUntil { await finalMembersGate.isSuspended() }
        await allowed.revokeAll()
        await finalMembersGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await launchTask.value
        }

        // 2. `.catalog(projectID, runID: nil)`: revoke during the FINAL (2nd) `roomMembers` await -> must fail closed!
        await allowed.setAllowed([projectP])
        membersCallCount.setValue(0)
        pauseOnMembersCallNumber.setValue(2)
        await finalMembersGate.arm()
        let catalogTask = Task {
            try await runtimeB.handle(.catalog(roomID: projectP, runID: nil), caller: callerA)
        }
        try await waitUntil { await finalMembersGate.isSuspended() }
        await allowed.revokeAll()
        await finalMembersGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await catalogTask.value
        }

        // 3a. `.instanceModels`: first refreshCatalog + loadModels succeed, then suspend on the
        // SECOND `refreshCatalog()` and revoke delegation -> must fail closed!
        await allowed.setAllowed([projectP])
        pauseOnMembersCallNumber.setValue(nil)
        refreshCallCount.setValue(0)
        pauseOnRefreshCallNumber.setValue(2)
        await secondRefreshGate.arm()
        let instanceRevokeTask = Task {
            try await runtimeB.handle(.instanceModels(roomID: projectP, instance: instB, refresh: true), caller: callerA)
        }
        try await waitUntil { await secondRefreshGate.isSuspended() }
        await allowed.revokeAll()
        await secondRefreshGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await instanceRevokeTask.value
        }

        // 3b. `.instanceModels` (Round 3 #1): keep delegation authorized, suspend on the SECOND
        // `refreshCatalog()`, move Agent out of Project P -> must fail closed before returning!
        await allowed.setAllowed([projectP])
        pauseOnMembersCallNumber.setValue(nil)
        refreshCallCount.setValue(0)
        pauseOnRefreshCallNumber.setValue(2)
        await secondRefreshGate.arm()
        let instanceMemberRemovedTask = Task {
            try await runtimeB.handle(.instanceModels(roomID: projectP, instance: instB, refresh: true), caller: callerA)
        }
        try await waitUntil { await secondRefreshGate.isSuspended() }
        await membership.remove(.init(hostID: hostB, paneID: paneBUUID))
        await secondRefreshGate.resume()
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await instanceMemberRemovedTask.value
        }

        // 4. Preserved path: normal authorized `.catalog`, `.launchModelCatalog`, and `.instanceModels` succeed!
        await allowed.setAllowed([projectP])
        await membership.add(.init(hostID: hostB, paneID: paneBUUID))
        pauseOnRefreshCallNumber.setValue(nil)
        let okCatalog = try await runtimeB.handle(.catalog(roomID: projectP, runID: nil), caller: callerA)
        #expect(okCatalog.instances?.map(\.agentID) == [instB.agentID])
        let okLaunch = try await runtimeB.handle(
            .launchModelCatalog(roomID: projectP, pluginID: "codex", providerID: nil, refresh: false, workingDirectory: "/work/shared"),
            caller: callerA
        )
        #expect(okLaunch.launchCatalog?.models?.map(\.id) == ["model-b"])
        let okInstance = try await runtimeB.handle(.instanceModels(roomID: projectP, instance: instB, refresh: false), caller: callerA)
        #expect(okInstance.modelSnapshot?.models.map(\.id) == ["model-b"])
    }

    @Test("Remote Agent stays online in MacWorkspaceRoomRouteResolver and CLIRemoteHostBridge after agentSession attaches")
    @MainActor
    func remoteAgentStaysOnlineInProjectRoutesAndCLIBridgeAfterPluginAttaches() async {
        await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            let remoteStore = RoomStore()
            coordinator.remoteRoomStore = remoteStore

            let officePairID = "pair-office"
            let officeHostID = UUID()
            let officeHost = PairedHost(
                id: officePairID,
                hostName: "Office",
                username: "dev",
                partnerPublicKey: "pub-office",
                partnerPublicKeyId: "kid-office"
            )
            coordinator.settings.addHostPairing(officeHost)

            let officeIdentity = WorkspacePaneIdentity(
                serverID: "srv-office",
                sessionID: UUID(),
                windowID: UUID(),
                paneID: UUID()
            )
            let project = WorkspaceRoom(
                name: "test project",
                members: [
                    WorkspaceRoomMember(hostID: officeHostID, paneID: officeIdentity.paneID),
                ]
            )

            // 1. Fresh remote pane before Agent plugin attaches agentSession: resolves Online.
            let initialPane = PaneState(
                paneId: "%1",
                target: "office-room:0.0",
                sessionName: "office-room",
                windowIndex: 0,
                tmuxWindowId: "@1",
                command: "zsh",
                currentPath: "/Users/dev/repo",
                isActive: true,
                windowName: "office-agent",
                isWindowActive: true,
                workspaceIdentity: officeIdentity
            )
            let initialState = SessionStateMessage(
                pairId: officePairID,
                paneStates: ["%1": initialPane],
                workspaceIdentity: WorkspaceIdentityScope(hostID: officeHostID, serverID: "srv-office")
            )
            remoteStore.handleStateUpdate(initialState)

            let initialRoutes = MacWorkspaceRoomRouteResolver.routes(
                for: project,
                coordinator: coordinator,
                tmuxService: coordinator.tmuxService,
                windowManager: coordinator.windowManager,
                settings: coordinator.settings,
                isHostConnected: { $0 == officePairID }
            )
            #expect(initialRoutes.count == 1)
            #expect(initialRoutes[0].isOnline)
            #expect(initialRoutes[0].title == "office-agent")

            // 2. Agent plugin attaches agentSession (working + open permission form).
            //    MacWorkspaceRoomRouteResolver must keep the remote Agent Online rather than flipping
            //    to "Offline Agent" / "Not running on Office".
            var attachedPane = initialPane
            attachedPane.command = "codex"
            attachedPane.agentSession = AgentSession(
                paneId: "%1",
                pluginID: "codex",
                state: .awaitingPermission(
                    PermissionRequest(title: "Run test", description: "Allow swift test?"),
                    requestID: "req-office-1"
                )
            )
            let attachedState = SessionStateMessage(
                pairId: officePairID,
                paneStates: ["%1": attachedPane],
                workspaceIdentity: WorkspaceIdentityScope(hostID: officeHostID, serverID: "srv-office")
            )
            remoteStore.handleStateUpdate(attachedState)

            let attachedRoutes = MacWorkspaceRoomRouteResolver.routes(
                for: project,
                coordinator: coordinator,
                tmuxService: coordinator.tmuxService,
                windowManager: coordinator.windowManager,
                settings: coordinator.settings,
                isHostConnected: { $0 == officePairID }
            )
            #expect(attachedRoutes.count == 1)
            #expect(attachedRoutes[0].isOnline)
            #expect(attachedRoutes[0].title == "office-agent")
            #expect(attachedRoutes[0].subtitle == "office-room")
            #expect(attachedRoutes[0].pluginID == "codex")
            #expect(attachedRoutes[0].needsAttention)

            // 3. Disconnecting Office transitions the route cleanly to offline (both transient
            //    connectivity drop and production clearRooms(for:) cache teardown), and reconnect recovers.
            let disconnectedRoutes = MacWorkspaceRoomRouteResolver.routes(
                for: project,
                coordinator: coordinator,
                tmuxService: coordinator.tmuxService,
                windowManager: coordinator.windowManager,
                settings: coordinator.settings,
                isHostConnected: { _ in false }
            )
            #expect(disconnectedRoutes.count == 1)
            #expect(!disconnectedRoutes[0].isOnline)
            #expect(disconnectedRoutes[0].subtitle == "Office offline")

            remoteStore.clearRooms(for: officePairID)
            #expect(remoteStore.panes(for: officePairID).isEmpty)
            let clearedRoutes = MacWorkspaceRoomRouteResolver.routes(
                for: project,
                coordinator: coordinator,
                tmuxService: coordinator.tmuxService,
                windowManager: coordinator.windowManager,
                settings: coordinator.settings,
                isHostConnected: { _ in false }
            )
            #expect(clearedRoutes.count == 1)
            #expect(!clearedRoutes[0].isOnline)
            #expect(clearedRoutes[0].hostDisplayName == "Unpaired / Offline Host")
            #expect(clearedRoutes[0].subtitle == "Host unavailable on this Mac")

            remoteStore.handleStateUpdate(attachedState)
            let reconnectedRoutes = MacWorkspaceRoomRouteResolver.routes(
                for: project,
                coordinator: coordinator,
                tmuxService: coordinator.tmuxService,
                windowManager: coordinator.windowManager,
                settings: coordinator.settings,
                isHostConnected: { $0 == officePairID }
            )
            #expect(reconnectedRoutes.count == 1)
            #expect(reconnectedRoutes[0].isOnline)
            #expect(reconnectedRoutes[0].title == "office-agent")
            #expect(reconnectedRoutes[0].subtitle == "office-room")
            #expect(reconnectedRoutes[0].pluginID == "codex")
            #expect(reconnectedRoutes[0].needsAttention)

            // 4. CLIRemoteHostBridge exposes confirmed remote Agent panes & forms, while omitting
            //    placeholder panes created by incremental agent status before tmux metadata arrives.
            let bridgeTransport = CLIRemoteHostBridge.Transport(
                pairID: officePairID,
                hostName: officeHost.displayName,
                state: attachedState,
                hasReceivedState: { remoteStore.hasReceivedState(for: officePairID) },
                rooms: { remoteStore.rooms(for: officePairID) },
                roomNamed: { remoteStore.room(named: $0, hostId: officePairID) },
                windows: { remoteStore.windows(for: officePairID) },
                panes: { remoteStore.panes(for: officePairID) },
                paneState: { remoteStore.paneState(for: $0, hostId: officePairID) },
                projects: { remoteStore.projects(for: officePairID) },
                sendCommand: { _, _, _ in CommandResponseMessage(commandId: UUID(), success: true) },
                submitAgentResponse: { _, _, _, _ in true }
            )
            let authorizer = coordinator.makeCLICallerAuthorizer()

            // Incremental status for %99 arrives before SessionState metadata.
            remoteStore.handleAgentStatus(AgentSessionStatusMessage(
                pairId: officePairID,
                sessionId: "%99",
                pluginId: "codex",
                state: .working,
                timestamp: Date()
            ))
            #expect(remoteStore.paneState(for: "%99", hostId: officePairID)?.agentSession?.state == .working)

            let paneListBeforeMetadata = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "pane-list-1", method: "pane.list", params: ["host": .string(officePairID)]),
                transport: bridgeTransport,
                peer: nil,
                authorizer: authorizer
            )
            #expect(paneListBeforeMetadata.error == nil)
            let panesBeforeMetadata = paneListBeforeMetadata.result?["panes"]?.arrayValue ?? []
            #expect(panesBeforeMetadata.compactMap { $0.objectValue?["id"]?.stringValue } == ["%1"])

            // Even a direct transport carrying a metadata-less placeholder must not leak ":0" via pane.list / matchesWindow.
            let placeholderPane = PaneState(
                paneId: "%99",
                agentSession: AgentSession(paneId: "%99", pluginID: "codex", state: .working)
            )
            let rawPlaceholderTransport = CLIRemoteHostBridge.Transport(
                pairID: officePairID,
                hostName: officeHost.displayName,
                state: attachedState,
                hasReceivedState: { true },
                rooms: { remoteStore.rooms(for: officePairID) },
                roomNamed: { remoteStore.room(named: $0, hostId: officePairID) },
                windows: { remoteStore.windows(for: officePairID) },
                panes: { [attachedPane, placeholderPane] },
                paneState: { $0 == "%99" ? placeholderPane : attachedPane },
                projects: { [] },
                sendCommand: { _, _, _ in CommandResponseMessage(commandId: UUID(), success: true) },
                submitAgentResponse: { _, _, _, _ in true }
            )
            let rawUnfilteredResponse = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "pane-list-placeholder-all", method: "pane.list", params: ["host": .string(officePairID)]),
                transport: rawPlaceholderTransport,
                peer: nil,
                authorizer: authorizer
            )
            #expect(rawUnfilteredResponse.error == nil)
            let rawUnfilteredPanes = rawUnfilteredResponse.result?["panes"]?.arrayValue ?? []
            #expect(rawUnfilteredPanes.compactMap { $0.objectValue?["id"]?.stringValue } == ["%1"])

            let rawFilteredResponse = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(
                    id: "pane-list-placeholder-window",
                    method: "pane.list",
                    params: ["host": .string(officePairID), "window_id": .string(":0")]
                ),
                transport: rawPlaceholderTransport,
                peer: nil,
                authorizer: authorizer
            )
            #expect(rawFilteredResponse.error == nil)
            let rawFilteredPanes = rawFilteredResponse.result?["panes"]?.arrayValue ?? []
            #expect(rawFilteredPanes.isEmpty)

            let placeholderProcessResponse = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(
                    id: "pane-processes-placeholder",
                    method: "pane.processes",
                    params: ["host": .string(officePairID), "pane_id": .string("%99")]
                ),
                transport: rawPlaceholderTransport,
                peer: nil,
                authorizer: authorizer
            )
            #expect(placeholderProcessResponse.error != nil)

            let formListResponse = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "form-list-1", method: "agent.form.list", params: ["host": .string(officePairID)]),
                transport: bridgeTransport,
                peer: nil,
                authorizer: authorizer
            )
            #expect(formListResponse.error == nil)
            let forms = formListResponse.result?["forms"]?.arrayValue ?? []
            #expect(forms.count == 1)
            #expect(forms.first?.objectValue?["pane_id"]?.stringValue == "%1")
            #expect(forms.first?.objectValue?["request_id"]?.stringValue == "req-office-1")

            // Once full tmux metadata arrives for %99, remote pane.list exposes both panes with real metadata.
            let confirmedPane99 = PaneState(
                paneId: "%99",
                target: "office-room:1.0",
                sessionName: "office-room",
                windowIndex: 1,
                tmuxWindowId: "@2",
                command: "codex",
                currentPath: "/Users/dev/repo",
                width: 120,
                height: 40,
                isActive: false,
                windowName: "office-agent-2",
                isWindowActive: false,
                agentSession: AgentSession(paneId: "%99", pluginID: "codex", state: .working)
            )
            remoteStore.handleStateUpdate(SessionStateMessage(
                pairId: officePairID,
                paneStates: ["%1": attachedPane, "%99": confirmedPane99],
                workspaceIdentity: WorkspaceIdentityScope(hostID: officeHostID, serverID: "srv-office")
            ))
            let paneListAfterMetadata = await CLIRemoteHostBridge.handle(
                JSONRPCRequest(id: "pane-list-2", method: "pane.list", params: ["host": .string(officePairID)]),
                transport: bridgeTransport,
                peer: nil,
                authorizer: authorizer
            )
            #expect(paneListAfterMetadata.error == nil)
            let panesAfterMetadata = paneListAfterMetadata.result?["panes"]?.arrayValue ?? []
            #expect(Set(panesAfterMetadata.compactMap { $0.objectValue?["id"]?.stringValue }) == ["%1", "%99"])
            let pane99Info = panesAfterMetadata.first { $0.objectValue?["id"]?.stringValue == "%99" }?.objectValue
            #expect(pane99Info?["window_id"]?.stringValue == "office-room:1")
            #expect(pane99Info?["width"]?.intValue == 120)
            #expect(pane99Info?["height"]?.intValue == 40)
        }
    }

    // MARK: - AC4: Cross-Host Restart Auto-Recovery

    @Test("AC4: Coordinator restart waits for delayed Participant reconnect, handles chunk fetch failure, and settles without blind resend", arguments: ["still-running", "succeeded-chunk-retry"])
    func coordinatorRestartReconcilesDelayedRemoteReconnectAndChunkFetch(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac4-reconnect-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let (_, rtA) = makePeer(pid: 601)
        let (_, rtB) = makePeer(pid: 602)
        let obsA = makeObservation(pid: 601, runtimeID: rtA, paneID: "%1", displayName: "Local A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 602, runtimeID: rtB, paneID: "%2", displayName: "Remote B", workingDirectory: "/work/b")

        let clock = LockIsolated(now)
        let ledgerURL = root.appendingPathComponent("coord.json")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let instB = obsB.instance(hostID: hostB, id: UUID())
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

        let roleB = UUID()
        let roleA = UUID()
        let step1 = AgentWorkflowNode(name: "Remote Step", agentInstanceID: roleB)
        let step2 = AgentWorkflowNode(name: "Local Followup", agentInstanceID: roleA)
        var def = AgentWorkflowDefinition(
            name: "Cross-Host Recovery",
            hostID: hostA,
            nodes: [step1, step2],
            edges: [.init(source: step1.id, target: step2.id)],
            entryNodeID: step1.id,
            initialInput: .init(text: "Run cross-host task"),
            participants: [
                .init(agentInstanceID: roleB, name: "Remote B"),
                .init(agentInstanceID: roleA, name: "Local A"),
            ]
        )
        def.usesRoles = true
        def.agentTargets = [roleA: instA.target]
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target, roleA: instA.target],
            startRoomID: roomID
        )
        let call1 = try await storeA.update(runID: run.id) { execution in
            let created = try execution.prepareInvocation(nodeID: step1.id, now: clock.value)
            try execution.beginWriting(invocationID: created.id, instance: instB, now: clock.value)
            try execution.didWrite(invocationID: created.id)
            try execution.accept(invocationID: created.id, instance: instB, nativeTurnID: "remote-turn-1", transcriptPath: "/tmp/remote.jsonl")
        }.invocations[0]

        // Simulate Coordinator Host restart
        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let restored = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(restored.status == .paused && restored.restartRecoveryPending == true)
        #expect(restored.invocations[0].status == .uncertain)

        let peerOnline = LockIsolated(false)
        let failChunkFetch = LockIsolated(mode == "succeeded-chunk-retry")
        let scheduled = LockIsolated<[UUID]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                guard peerOnline.value else { throw AgentWorkflowError("Peer offline") }
                var resp = RemoteWorkflowResponse()
                resp.instances = [instB]
                return resp
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Must not resend remote invocation during recovery") },
            invocationStatus: { _, runID, invID in
                guard peerOnline.value else { throw AgentWorkflowError("Peer offline") }
                return RemoteWorkflowInvocationSnapshot(
                    runID: runID,
                    invocationID: invID,
                    status: mode == "still-running" ? .running : .succeeded,
                    instance: instB,
                    nativeTurnID: "remote-turn-1",
                    transcriptPath: "/tmp/remote.jsonl",
                    resultCompletedAt: mode == "succeeded-chunk-retry" ? clock.value : nil,
                    resultTotalBytes: mode == "succeeded-chunk-retry" ? 18 : nil
                )
            },
            invocationResultText: { _, _, _, _ in
                if failChunkFetch.value {
                    throw AgentWorkflowError("Temporary chunk read failure")
                }
                return AgentWorkflowTextPage(text: "Remote step answer", nextOffset: nil, totalBytes: 18)
            },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )

        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            remotePeerClient: peerClient,
            now: { clock.value }
        )

        // Poll 1: Participant offline -> stays in Recovering within 60s startup grace
        try await service.checkActiveRuns()
        let whileOffline = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(whileOffline.status == .paused && whileOffline.restartRecoveryPending == true)
        #expect(scheduled.value.isEmpty)

        // Poll 2 (after 20s): Participant reconnects
        clock.withValue { $0 = $0.addingTimeInterval(20) }
        peerOnline.setValue(true)
        try await service.checkActiveRuns()

        if mode == "succeeded-chunk-retry" {
            // Chunk fetch failed -> MUST NOT advance downstream or mark completed/running yet!
            let duringChunkFail = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(duringChunkFail.status == .paused && duringChunkFail.restartRecoveryPending == true)
            #expect(duringChunkFail.invocations[0].result == nil)
            #expect(scheduled.value.isEmpty)

            // Poll 3 (after another 10s): Chunk fetch succeeds -> settles step 1 and schedules step 2!
            clock.withValue { $0 = $0.addingTimeInterval(10) }
            failChunkFetch.setValue(false)
            try await service.checkActiveRuns()
            let recovered = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
            #expect(recovered.invocations.first(where: { $0.id == call1.id })?.status == .succeeded)
            #expect(recovered.invocations.first(where: { $0.id == call1.id })?.result?.text == "Remote step answer")
            #expect(Set(scheduled.value) == [run.id])
        } else {
            let recovered = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
            #expect(recovered.invocations.first(where: { $0.id == call1.id })?.status == .running)
            #expect(Set(scheduled.value) == [run.id])
        }
    }

    @Test("AC4: Participant explicit uncertain pauses immediately; prolonged disconnect fails closed after 60s grace")
    func coordinatorRestartHandlesExplicitUncertainAndGraceTimeout() async throws {
        for mode in ["explicit-uncertain", "grace-timeout"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac4-\(mode)-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let hostA = UUID(), hostB = UUID(), roomID = UUID()
            let (_, rtA) = makePeer(pid: 611)
            let (_, rtB) = makePeer(pid: 612)
            let obsA = makeObservation(pid: 611, runtimeID: rtA, paneID: "%1", displayName: "Local A", workingDirectory: "/work/a")
            let obsB = makeObservation(pid: 612, runtimeID: rtB, paneID: "%2", displayName: "Remote B", workingDirectory: "/work/b")

            let clock = LockIsolated(now)
            let ledgerURL = root.appendingPathComponent("coord.json")
            let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
            _ = try await storeA.reconcile([obsA])
            let instB = obsB.instance(hostID: hostB, id: UUID())
            _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

            let roleB = UUID()
            let step1 = AgentWorkflowNode(name: "Remote Step", agentInstanceID: roleB)
            var def = AgentWorkflowDefinition(
                name: "Cross-Host FailClosed",
                hostID: hostA,
                nodes: [step1],
                edges: [],
                entryNodeID: step1.id,
                initialInput: .init(text: "Task"),
                participants: [.init(agentInstanceID: roleB, name: "Remote B")]
            )
            def.usesRoles = true
            let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
            let run = try await storeA.start(
                definitionID: savedDef.id,
                expectedRevision: savedDef.revision,
                requestID: UUID(),
                now: clock.value,
                authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
                roleBindings: [roleB: instB.target],
                startRoomID: roomID
            )
            _ = try await storeA.update(runID: run.id) { execution in
                let created = try execution.prepareInvocation(nodeID: step1.id, now: clock.value)
                try execution.beginWriting(invocationID: created.id, instance: instB, now: clock.value)
                try execution.didWrite(invocationID: created.id)
            }

            let notifications = LockIsolated(0)
            let restartedStore = AgentWorkflowStore(
                fileURL: ledgerURL,
                hostID: hostA,
                onNotificationPending: { notifications.withValue { $0 += 1 } }
            )
            let scheduled = LockIsolated<[UUID]>([])
            let peerClient = RemoteWorkflowPeerClient(
                catalog: { _, _, _ in
                    if mode == "grace-timeout" { throw AgentWorkflowError("Peer offline") }
                    var resp = RemoteWorkflowResponse()
                    resp.instances = [instB]
                    return resp
                },
                reserve: { _, _, _, _, _ in },
                releaseReservation: { _, _ in },
                dispatchInvocation: { _, _ in throw AgentWorkflowError("Must not resend") },
                invocationStatus: { _, runID, invID in
                    if mode == "grace-timeout" { throw AgentWorkflowError("Peer offline") }
                    return RemoteWorkflowInvocationSnapshot(
                        runID: runID,
                        invocationID: invID,
                        status: .uncertain,
                        instance: instB,
                        nativeTurnID: nil,
                        transcriptPath: nil,
                        issue: "Participant restarted mid-write."
                    )
                },
                invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
                controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
                provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
                verifyCandidate: { _, _, _, _ in }
            )
            let service = AgentWorkflowService(
                store: restartedStore,
                scan: { _ in [obsA] },
                schedule: { id in scheduled.withValue { $0.append(id) } },
                remotePeerClient: peerClient,
                now: { clock.value }
            )

            try await service.checkActiveRuns()
            if mode == "explicit-uncertain" {
                // Immediately fails closed on first poll (does not wait 60s!)
                let failed = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
                #expect(failed.status == .paused && failed.restartRecoveryPending == nil)
                #expect(failed.issue?.contains("Participant restarted mid-write") == true)
                #expect(scheduled.value.isEmpty)
                #expect(notifications.value >= 1)
            } else {
                // Still recovering at t=0, no attention notification yet
                let waiting = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
                #expect(waiting.status == .paused && waiting.restartRecoveryPending == true)
                #expect(notifications.value == 0)

                // Advance past 60s startup grace -> fails closed with attention notification
                clock.withValue { $0 = $0.addingTimeInterval(61) }
                try await service.checkActiveRuns()
                let timedOut = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
                #expect(timedOut.status == .paused && timedOut.restartRecoveryPending == nil)
                #expect(scheduled.value.isEmpty)
                #expect(notifications.value >= 1)
            }
        }
    }

    @Test("AC4: Remote Auto-create role preserves creationID across Coordinator restart and recovers once Participant reconnects")
    func coordinatorRestartRecoversUnboundRemoteAutoCreateRolePreservingCreationID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-ac4-autocreate-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostA = UUID(), hostB = UUID(), roomID = UUID(), remoteRoleID = UUID(), creationID = UUID()
        let (_, rtA) = makePeer(pid: 621)
        let obsA = makeObservation(pid: 621, runtimeID: rtA, paneID: "%1", displayName: "Local A", workingDirectory: "/work/a")

        let clock = LockIsolated(now)
        let ledgerURL = root.appendingPathComponent("coord.json")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        _ = try await storeA.reconcile([obsA])

        let remoteRole = AgentWorkflowParticipant(agentInstanceID: remoteRoleID, name: "Remote Worker")
        let step1 = AgentWorkflowNode(name: "Remote Auto Step", agentInstanceID: remoteRoleID)
        var def = AgentWorkflowDefinition(
            name: "Remote AutoCreate",
            hostID: hostA,
            nodes: [step1],
            edges: [],
            entryNodeID: step1.id,
            initialInput: .init(text: "Build")
        )
        def.usesRoles = true
        def.participants = [remoteRole]
        let remoteLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec] = [
            remoteRoleID: AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: "/work/remote",
                hostID: hostB
            ),
        ]
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleLaunchSpecs: remoteLaunchSpecs,
            startRoomID: roomID
        )
        _ = try await storeA.update(runID: run.id) { execution in
            _ = try execution.beginProvisioningRole(
                roleID: remoteRoleID,
                creationID: creationID,
                pluginID: "codex",
                workingDirectory: "/work/remote",
                now: clock.value
            )
        }

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let peerOnline = LockIsolated(false)
        let scheduled = LockIsolated<[UUID]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                guard peerOnline.value else { throw AgentWorkflowError("Peer offline") }
                var resp = RemoteWorkflowResponse()
                resp.instances = []
                return resp
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            remotePeerClient: peerClient,
            now: { clock.value }
        )

        // While Participant Host B is offline, stay in Recovering
        try await service.checkActiveRuns()
        let waiting = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(waiting.status == .paused && waiting.restartRecoveryPending == true)
        #expect(waiting.provisionedRoles?[remoteRoleID]?.creationID == creationID)
        #expect(scheduled.value.isEmpty)

        // Once Participant Host B reconnects, automatically recover and schedule provisioning with same creationID
        peerOnline.setValue(true)
        clock.withValue { $0 = $0.addingTimeInterval(15) }
        try await service.checkActiveRuns()
        let recovered = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
        #expect(recovered.provisionedRoles?[remoteRoleID]?.creationID == creationID)
        #expect(scheduled.value == [run.id])
    }

    @Test("R4: Remote .running snapshot verifies live remote catalog identity while already-settled .succeeded remains recoverable", arguments: ["missing-catalog-timeout", "process-switched", "conversation-switched", "succeeded-after-exit"])
    func r4RemoteRunningSnapshotRequiresLiveIdentityWhileSettledRemainsRecoverable(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-\(mode)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let (_, rtA) = makePeer(pid: 631)
        let (_, rtB) = makePeer(pid: 632)
        let (_, rtB2) = makePeer(pid: 633)
        let obsA = makeObservation(pid: 631, runtimeID: rtA, paneID: "%1", displayName: "Local A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 632, runtimeID: rtB, paneID: "%2", displayName: "Remote B", workingDirectory: "/work/b")

        let clock = LockIsolated(now)
        let ledgerURL = root.appendingPathComponent("coord.json")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        _ = try await storeA.reconcile([obsA])
        let instB = obsB.instance(hostID: hostB, id: UUID())
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

        let roleB = UUID()
        let step1 = AgentWorkflowNode(name: "Remote Step", agentInstanceID: roleB)
        var def = AgentWorkflowDefinition(
            name: "R4RemoteIdentity",
            hostID: hostA,
            nodes: [step1],
            edges: [],
            entryNodeID: step1.id,
            initialInput: .init(text: "Task"),
            participants: [.init(agentInstanceID: roleB, name: "Remote B")]
        )
        def.usesRoles = true
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: roomID
        )
        let call1 = try await storeA.update(runID: run.id) { execution in
            let created = try execution.prepareInvocation(nodeID: step1.id, now: clock.value)
            try execution.beginWriting(invocationID: created.id, instance: instB, now: clock.value)
            try execution.didWrite(invocationID: created.id)
            try execution.accept(invocationID: created.id, instance: instB, nativeTurnID: "turn-b", transcriptPath: "/tmp/b.jsonl")
        }.invocations[0]

        var alteredB = instB
        if mode == "process-switched" {
            alteredB = makeObservation(
                pid: 633, runtimeID: rtB2, paneID: "%2", paneUUID: instB.workspacePane.paneID,
                displayName: "Remote B", workingDirectory: "/work/b"
            ).instance(hostID: hostB, id: instB.id)
        } else if mode == "conversation-switched" {
            alteredB.conversationID = UUID().uuidString
        }
        let catalogInstances: [AgentWorkflowInstance] = switch mode {
        case "missing-catalog-timeout", "succeeded-after-exit": []
        default: [alteredB]
        }

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let scheduled = LockIsolated<[UUID]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                var resp = RemoteWorkflowResponse()
                resp.instances = catalogInstances
                return resp
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Must not resend") },
            invocationStatus: { _, runID, invID in
                RemoteWorkflowInvocationSnapshot(
                    runID: runID,
                    invocationID: invID,
                    status: mode == "succeeded-after-exit" ? .succeeded : .running,
                    instance: instB,
                    nativeTurnID: "turn-b",
                    transcriptPath: "/tmp/b.jsonl",
                    resultCompletedAt: mode == "succeeded-after-exit" ? clock.value : nil,
                    resultTotalBytes: mode == "succeeded-after-exit" ? 11 : nil
                )
            },
            invocationResultText: { _, _, _, _ in
                AgentWorkflowTextPage(text: "Remote done", nextOffset: nil, totalBytes: 11)
            },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            remotePeerClient: peerClient,
            now: { clock.value }
        )

        try await service.checkActiveRuns()
        switch mode {
        case "missing-catalog-timeout":
            // Missing catalog waits within 60s grace and does NOT recover `.running` yet.
            let waiting = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(waiting.status == .paused && waiting.restartRecoveryPending == true)
            #expect(waiting.invocations[0].status == .uncertain)
            #expect(scheduled.value.isEmpty)
            // After 60s grace: fails closed!
            clock.withValue { $0 = $0.addingTimeInterval(61) }
            try await service.checkActiveRuns()
            let expired = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(expired.status == .paused && expired.restartRecoveryPending == nil)
            #expect(scheduled.value.isEmpty)
        case "process-switched", "conversation-switched":
            // Identity mismatch pauses IMMEDIATELY without accepting the stale `.running` snapshot!
            let paused = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(paused.status == .paused && paused.restartRecoveryPending == nil)
            #expect(paused.invocations[0].status == .uncertain)
            #expect(scheduled.value.isEmpty)
        default:
            // Already-settled `.succeeded` result STILL recovers even when remote Agent exited!
            let completed = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(completed.status == .completed && completed.restartRecoveryPending == nil)
            #expect(completed.invocations.first(where: { $0.id == call1.id })?.result?.text == "Remote done")
        }
    }

    @Test("R4: Parallel restart recovery rejects atomic commit when concurrent Room catalog refresh switches remote process during local async inspection")
    func r4ParallelRecoveryRejectsConcurrentRemoteIdentitySwitchAtCommitBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-parallel-race-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let (_, rtA) = makePeer(pid: 635)
        let (_, rtB) = makePeer(pid: 636)
        let (_, rtB2) = makePeer(pid: 637)
        let obsA = makeObservation(pid: 635, runtimeID: rtA, paneID: "%1", displayName: "Local A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 636, runtimeID: rtB, paneID: "%2", displayName: "Remote B", workingDirectory: "/work/b")

        let clock = LockIsolated(now)
        let ledgerURL = root.appendingPathComponent("coord.json")
        let transcriptA = root.appendingPathComponent("codex-a.jsonl")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let instB = obsB.instance(hostID: hostB, id: UUID())
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

        let roleA = UUID(), roleB = UUID()
        let kickoff = AgentWorkflowNode(name: "Kickoff", content: .init(text: "Go"))
        let branchA = AgentWorkflowNode(name: "Local Branch", agentInstanceID: roleA)
        let branchB = AgentWorkflowNode(name: "Remote Branch", agentInstanceID: roleB)
        var def = AgentWorkflowDefinition(
            name: "R4ParallelRace",
            hostID: hostA,
            nodes: [kickoff, branchA, branchB],
            edges: [.init(source: kickoff.id, target: branchA.id), .init(source: kickoff.id, target: branchB.id)],
            entryNodeID: kickoff.id,
            initialInput: .init(text: "Parallel task"),
            participants: [
                .init(agentInstanceID: roleA, name: "Local A"),
                .init(agentInstanceID: roleB, name: "Remote B"),
            ]
        )
        def.usesRoles = true
        def.agentTargets = [roleA: instA.target]
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleBindings: [roleA: instA.target, roleB: instB.target],
            startRoomID: roomID
        )
        let accepted = try await storeA.update(runID: run.id) { execution in
            _ = try execution.prepareInvocation(nodeID: kickoff.id, now: clock.value)
            let callA = try execution.prepareInvocation(nodeID: branchA.id, now: clock.value)
            try execution.beginWriting(invocationID: callA.id, instance: instA, now: clock.value)
            try execution.didWrite(invocationID: callA.id)
            try execution.accept(invocationID: callA.id, instance: instA, nativeTurnID: "turn-a", transcriptPath: transcriptA.path)
            let callB = try execution.prepareInvocation(nodeID: branchB.id, now: clock.value)
            try execution.beginWriting(invocationID: callB.id, instance: instB, now: clock.value)
            try execution.didWrite(invocationID: callB.id)
            try execution.accept(invocationID: callB.id, instance: instB, nativeTurnID: "turn-b", transcriptPath: "/tmp/b.jsonl")
        }
        let callA = try #require(accepted.invocations.first { $0.nodeID == branchA.id })
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": instA.conversationID]],
            ["type": "event_msg", "timestamp": now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), "payload": ["type": "task_started", "turn_id": "turn-a"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": callA.submissionText(pluginID: "codex")]]]],
        ]
        let data = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try data.write(to: transcriptA, options: .atomic)

        let switchedB = makeObservation(
            pid: 637, runtimeID: rtB2, paneID: "%2", paneUUID: instB.workspacePane.paneID,
            displayName: "Remote B", workingDirectory: "/work/b"
        ).instance(hostID: hostB, id: instB.id)

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let scheduled = LockIsolated<[UUID]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                var resp = RemoteWorkflowResponse()
                resp.instances = [instB]
                return resp
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Must not resend") },
            invocationStatus: { _, runID, invID in
                RemoteWorkflowInvocationSnapshot(
                    runID: runID,
                    invocationID: invID,
                    status: .running,
                    instance: instB,
                    nativeTurnID: "turn-b",
                    transcriptPath: "/tmp/b.jsonl"
                )
            },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let switchedDuringLocalInspect = LockIsolated(false)
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            inspectActiveSession: { instance in
                if !switchedDuringLocalInspect.value {
                    switchedDuringLocalInspect.setValue(true)
                    // Simulate concurrent Room catalog refresh switching Remote B's process AFTER Step A & C remote checks!
                    _ = try await restartedStore.reconcileRemote(hostID: hostB, roomID: roomID, instances: [switchedB])
                }
                return instance
            },
            provider: { _ in CodexPluginCore() },
            originalProcessHasExited: { _ in false }
        )
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            remotePeerClient: peerClient,
            now: { clock.value }
        )

        try await service.checkActiveRuns()
        #expect(switchedDuringLocalInspect.value)
        let paused = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        // Entire parallel recovery MUST be rejected atomically and fail closed immediately!
        #expect(paused.status == .paused && paused.restartRecoveryPending == nil && paused.automaticRetrySuppressed == true)
        #expect(scheduled.value.isEmpty)
    }

    @Test("R4: Remote catalog disk-write failure after remote process switch refuses stale-identity recovery")
    func r4RemoteCatalogWriteFailureRefusesStaleIdentityRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r4-write-fail-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let (_, rtA) = makePeer(pid: 638)
        let (_, rtB) = makePeer(pid: 639)
        let (_, rtB2) = makePeer(pid: 640)
        let obsA = makeObservation(pid: 638, runtimeID: rtA, paneID: "%1", displayName: "Local A", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 639, runtimeID: rtB, paneID: "%2", displayName: "Remote B", workingDirectory: "/work/b")

        let clock = LockIsolated(now)
        let ledgerURL = root.appendingPathComponent("coord.json")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        _ = try await storeA.reconcile([obsA])
        let instB = obsB.instance(hostID: hostB, id: UUID())
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

        let roleB = UUID()
        let step1 = AgentWorkflowNode(name: "Remote Step", agentInstanceID: roleB)
        var def = AgentWorkflowDefinition(
            name: "R4WriteFail",
            hostID: hostA,
            nodes: [step1],
            edges: [],
            entryNodeID: step1.id,
            initialInput: .init(text: "Task"),
            participants: [.init(agentInstanceID: roleB, name: "Remote B")]
        )
        def.usesRoles = true
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: roomID
        )
        _ = try await storeA.update(runID: run.id) { execution in
            let created = try execution.prepareInvocation(nodeID: step1.id, now: clock.value)
            try execution.beginWriting(invocationID: created.id, instance: instB, now: clock.value)
            try execution.didWrite(invocationID: created.id)
            try execution.accept(invocationID: created.id, instance: instB, nativeTurnID: "turn-b", transcriptPath: "/tmp/b.jsonl")
        }

        let switchedB = makeObservation(
            pid: 640, runtimeID: rtB2, paneID: "%2", paneUUID: instB.workspacePane.paneID,
            displayName: "Remote B", workingDirectory: "/work/b"
        ).instance(hostID: hostB, id: instB.id)

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        _ = try await restartedStore.snapshot()
        let failFirstCatalogWrite = LockIsolated(true)
        let scheduled = LockIsolated<[UUID]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                if failFirstCatalogWrite.withValue({ flag -> Bool in
                    if flag { flag = false; return true }
                    return false
                }) {
                    // Make ledger directory read-only so `store.reconcileRemote` fails to persist `[switchedB]`!
                    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
                }
                var resp = RemoteWorkflowResponse()
                resp.instances = [switchedB]
                return resp
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Must not resend") },
            invocationStatus: { _, runID, invID in
                // Restore write permission BEFORE returning stale `.running` snapshot so recovery would commit if it had marked host refreshed!
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                return RemoteWorkflowInvocationSnapshot(
                    runID: runID,
                    invocationID: invID,
                    status: .running,
                    instance: instB,
                    nativeTurnID: "turn-b",
                    transcriptPath: "/tmp/b.jsonl"
                )
            },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { _, _, _, _ in }
        )
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            remotePeerClient: peerClient,
            now: { clock.value }
        )

        // Poll 1: `reconcileRemote` failed to persist -> MUST NOT use stale `instB` catalog to recover!
        try await service.checkActiveRuns()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let afterPoll1 = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(afterPoll1.status == .paused && afterPoll1.restartRecoveryPending == true)
        #expect(afterPoll1.invocations[0].status == .uncertain)
        #expect(scheduled.value.isEmpty)

        // Poll 2: disk writable -> `reconcileRemote` persists `[switchedB]` and immediately fails closed!
        try await service.checkActiveRuns()
        let afterPoll2 = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
        #expect(afterPoll2.status == .paused && afterPoll2.restartRecoveryPending == nil)
        #expect(afterPoll2.invocations[0].status == .uncertain)
        #expect(scheduled.value.isEmpty)
    }

    @Test("R11: Local restart recovery retries transient verifyRemoteCandidate RPC errors (including ViewerRelayClientError.transportFailed) without failing or re-running Agent, while deterministic rejection blocks", arguments: ["ok", "timeout-then-ok", "relay-transport-failed-then-ok", "deterministic-reject", "command-failed-reject"])
    func r11LocalRecoveryVerifiesRemotePublisherCandidate(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let (_, rtA) = makePeer(pid: 641)
        let (_, rtB) = makePeer(pid: 642)
        let obsA = makeObservation(pid: 641, runtimeID: rtA, paneID: "%1", displayName: "Local Verifier", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 642, runtimeID: rtB, paneID: "%2", displayName: "Remote Publisher", workingDirectory: "/work/remote-pub")

        let clock = LockIsolated(now)
        let ledgerURL = root.appendingPathComponent("coord.json")
        let transcript = root.appendingPathComponent("codex-a.jsonl")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let instB = obsB.instance(hostID: hostB, id: UUID())
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

        let roleA = UUID(), roleB = UUID()
        let verifyNode = AgentWorkflowNode(name: "Verify", agentInstanceID: roleA)
        let gateNode = AgentWorkflowNode(name: "Approve Release", approval: "Approve remote publish", requiresArtifacts: true)
        var publishNode = AgentWorkflowNode(name: "Publish", agentInstanceID: roleB, input: .init(text: "Publish"))
        publishNode.approvalID = gateNode.id
        let publishNodeID = publishNode.id
        var def = AgentWorkflowDefinition(
            name: "R11CrossHostRelease",
            hostID: hostA,
            nodes: [verifyNode, gateNode, publishNode],
            edges: [.init(source: verifyNode.id, target: gateNode.id), .init(source: gateNode.id, target: publishNodeID)],
            entryNodeID: verifyNode.id,
            initialInput: .init(text: "Release"),
            participants: [
                .init(agentInstanceID: roleA, name: "Local Verifier"),
                .init(agentInstanceID: roleB, name: "Remote Publisher"),
            ]
        )
        def.usesRoles = true
        def.agentTargets = [roleA: instA.target]
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: clock.value,
            authorizationExpiresAt: clock.value.addingTimeInterval(3_600),
            roleBindings: [roleA: instA.target, roleB: instB.target],
            startRoomID: roomID
        )
        let accepted = try await storeA.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: verifyNode.id, now: clock.value)
            try execution.beginWriting(invocationID: call.id, instance: instA, now: clock.value)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: instA, nativeTurnID: "turn-v", transcriptPath: transcript.path)
        }
        let manifest = AgentWorkflowCandidate(
            target: "prod", commit: String(repeating: "b", count: 40),
            evidence: "all checks green", risk: "low", rollback: "revert",
            artifacts: [.init(path: "dist/app.zip", sha256: String(repeating: "c", count: 64))]
        )
        let manifestText = try #require(String(bytes: JSONEncoder().encode(manifest), encoding: .utf8))
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": instA.conversationID]],
            ["type": "event_msg", "timestamp": clock.value.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), "payload": ["type": "task_started", "turn_id": "turn-v"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": accepted.invocations[0].submissionText(pluginID: "codex")]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-v", "last_agent_message": manifestText]],
        ]
        let data = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try data.write(to: transcript, options: .atomic)

        let restartedStore = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let remoteVerifyCount = LockIsolated(0)
        let scheduled = LockIsolated<[UUID]>([])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                var resp = RemoteWorkflowResponse()
                resp.instances = [instB]
                return resp
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            dispatchInvocation: { _, _ in throw AgentWorkflowError("Unused") },
            invocationStatus: { _, _, _ in throw AgentWorkflowError("Unused") },
            invocationResultText: { _, _, _, _ in throw AgentWorkflowError("Unused") },
            controlInvocation: { _, _, _, _, _ in throw AgentWorkflowError("Unused") },
            provisionRole: { _, _ in throw AgentWorkflowError("Unused") },
            verifyCandidate: { targetHost, targetRoom, directory, text in
                #expect(targetHost == hostB && targetRoom == roomID && directory == "/work/remote-pub" && text == manifestText)
                let attempt = remoteVerifyCount.withValue { count -> Int in
                    count += 1
                    return count
                }
                if mode == "timeout-then-ok", attempt == 1 {
                    throw AgentWorkflowError("Request timed out")
                }
                if mode == "relay-transport-failed-then-ok", attempt == 1 {
                    throw ViewerRelayClientError.transportFailed("Unable to send relay message")
                }
                if mode == "deterministic-reject" {
                    throw AgentWorkflowError("A release artifact changed. Prepare a fresh proposal.")
                }
                if mode == "command-failed-reject" {
                    throw ViewerRelayClientError.commandFailed("A release artifact changed. Prepare a fresh proposal.")
                }
            }
        )
        let recovery = AgentWorkflowResultRecovery(
            store: restartedStore,
            inspect: { $0 },
            provider: { _ in CodexPluginCore() },
            verifyRemoteCandidate: { host, room, dir, text in
                try await peerClient.verifyCandidate(host, room, dir, text)
            },
            originalProcessHasExited: { _ in false }
        )
        let service = AgentWorkflowService(
            store: restartedStore,
            scan: { _ in [obsA] },
            schedule: { id in scheduled.withValue { $0.append(id) } },
            recoverResults: { try await recovery.recover($0) },
            backgroundRecovery: recovery,
            remotePeerClient: peerClient,
            now: { clock.value }
        )

        try await service.checkActiveRuns()
        switch mode {
        case "timeout-then-ok", "relay-transport-failed-then-ok":
            // Poll 1: transient RPC / Relay failure keeps run in Recovering WITHOUT failing or re-running the Agent!
            let waiting = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(remoteVerifyCount.value == 1)
            #expect(waiting.status == .paused && waiting.restartRecoveryPending == true)
            #expect(waiting.invocations.count == 1 && waiting.invocations[0].status == .uncertain)
            #expect(scheduled.value.isEmpty)

            // Poll 2 after 10s: RPC recovers and settles the SAME succeeded invocation without re-running!
            clock.withValue { $0 = $0.addingTimeInterval(10) }
            try await service.checkActiveRuns()
            let recovered = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(remoteVerifyCount.value == 2)
            #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
            #expect(recovered.invocations.count == 1 && recovered.invocations[0].status == .succeeded)
            #expect(recovered.invocations[0].result?.candidateVerified == true)
        case "deterministic-reject", "command-failed-reject":
            let rejected = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(remoteVerifyCount.value == 1)
            #expect(rejected.status == .paused && rejected.restartRecoveryPending == nil)
            #expect(rejected.invocations.count == 1 && rejected.invocations[0].status == .failed)
            #expect(rejected.invocations[0].result?.candidateVerified != true)
            #expect(scheduled.value.isEmpty)
        default:
            let recovered = try #require(try await restartedStore.snapshot().runs.first { $0.id == run.id })
            #expect(remoteVerifyCount.value == 1)
            #expect(recovered.status == .running && recovered.restartRecoveryPending == nil)
            #expect(recovered.invocations.count == 1 && recovered.invocations[0].status == .succeeded)
            #expect(recovered.invocations[0].result?.candidateVerified == true)
        }
    }

    @Test("R11: Live Stop via AgentWorkflowCompletionMonitor retries transient remote verification without failing or re-running Agent, while deterministic rejection fails", arguments: ["timeout-then-ok", "relay-transport-failed-then-ok", "deterministic-command-failed"])
    func r11LiveStopViaCompletionMonitorRetriesTransientRemoteVerification(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r11-live-stop-\(mode)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let (_, rtA) = makePeer(pid: 643)
        let (_, rtB) = makePeer(pid: 644)
        let obsA = makeObservation(pid: 643, runtimeID: rtA, paneID: "%1", displayName: "Local Verifier", workingDirectory: "/work/a")
        let obsB = makeObservation(pid: 644, runtimeID: rtB, paneID: "%2", displayName: "Remote Publisher", workingDirectory: "/work/remote-pub")

        let ledgerURL = root.appendingPathComponent("coord.json")
        let transcript = root.appendingPathComponent("codex-a.jsonl")
        let storeA = AgentWorkflowStore(fileURL: ledgerURL, hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let instB = obsB.instance(hostID: hostB, id: UUID())
        _ = try await storeA.reconcileRemote(hostID: hostB, roomID: roomID, instances: [instB])

        let roleA = UUID(), roleB = UUID()
        let verifyNode = AgentWorkflowNode(name: "Verify", agentInstanceID: roleA)
        let gateNode = AgentWorkflowNode(name: "Approve Release", approval: "Approve remote publish", requiresArtifacts: true)
        var publishNode = AgentWorkflowNode(name: "Publish", agentInstanceID: roleB, input: .init(text: "Publish"))
        publishNode.approvalID = gateNode.id
        let publishNodeID = publishNode.id
        var def = AgentWorkflowDefinition(
            name: "R11LiveStop",
            hostID: hostA,
            nodes: [verifyNode, gateNode, publishNode],
            edges: [.init(source: verifyNode.id, target: gateNode.id), .init(source: gateNode.id, target: publishNodeID)],
            entryNodeID: verifyNode.id,
            initialInput: .init(text: "Release"),
            participants: [
                .init(agentInstanceID: roleA, name: "Local Verifier"),
                .init(agentInstanceID: roleB, name: "Remote Publisher"),
            ]
        )
        def.usesRoles = true
        def.agentTargets = [roleA: instA.target]
        let savedDef = try await storeA.saveDefinition(def, expectedRevision: nil)
        let run = try await storeA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: UUID(),
            now: now,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleA: instA.target, roleB: instB.target],
            startRoomID: roomID
        )
        let accepted = try await storeA.update(runID: run.id) { execution in
            let call = try execution.prepareInvocation(nodeID: verifyNode.id, now: now)
            try execution.beginWriting(invocationID: call.id, instance: instA, now: now)
            try execution.didWrite(invocationID: call.id)
            try execution.accept(invocationID: call.id, instance: instA, nativeTurnID: "turn-v", transcriptPath: transcript.path)
        }
        let call = accepted.invocations[0]
        let manifest = AgentWorkflowCandidate(
            target: "prod", commit: String(repeating: "b", count: 40),
            evidence: "all checks green", risk: "low", rollback: "revert",
            artifacts: [.init(path: "dist/app.zip", sha256: String(repeating: "c", count: 64))]
        )
        let manifestText = try #require(String(bytes: JSONEncoder().encode(manifest), encoding: .utf8))
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": instA.conversationID]],
            ["type": "event_msg", "timestamp": now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), "payload": ["type": "task_started", "turn_id": "turn-v"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": call.submissionText(pluginID: "codex")]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "turn-v", "last_agent_message": manifestText]],
        ]
        let data = try rows.reduce(into: Data()) { acc, row in
            try acc.append(JSONSerialization.data(withJSONObject: row))
            acc.append(10)
        }
        try data.write(to: transcript, options: .atomic)

        let remoteVerifyCount = LockIsolated(0)
        let writeCount = LockIsolated(0)
        let runner = AgentWorkflowRunner(
            store: storeA,
            transport: AgentWorkflowTransport(
                inspect: { $0 },
                prepare: { _, _ in },
                write: { _, _ in writeCount.withValue { $0 += 1 } }
            ),
            verifyRemoteCandidate: { targetHost, targetRoom, directory, text in
                #expect(targetHost == hostB && targetRoom == roomID && directory == "/work/remote-pub" && text == manifestText)
                let attempt = remoteVerifyCount.withValue { count -> Int in
                    count += 1
                    return count
                }
                if mode == "timeout-then-ok", attempt == 1 {
                    throw AgentWorkflowError("Request timed out")
                }
                if mode == "relay-transport-failed-then-ok", attempt == 1 {
                    throw ViewerRelayClientError.transportFailed("Unable to send relay message")
                }
                if mode == "deterministic-command-failed" {
                    throw ViewerRelayClientError.commandFailed("A release artifact changed. Prepare a fresh proposal.")
                }
            },
            now: { now },
            onFailure: { Issue.record("\($0)") }
        )
        let monitor = AgentWorkflowCompletionMonitor(
            store: storeA,
            runner: runner,
            inspect: { $0 },
            onFailure: { Issue.record("\($0)") }
        )
        let stopEvent = PluginWorkflowEvent(
            kind: .stopCandidate,
            nativeTurnID: "turn-v",
            transcriptPath: transcript.path,
            text: manifestText
        )
        let context = AgentWorkflowTurnContext(
            runID: run.id,
            invocation: call,
            instance: instA,
            candidate: stopEvent,
            hookStartedAt: now
        )
        _ = try await storeA.recordCompletionEvidence(context)
        await monitor.verify(context, provider: CodexPluginCore())

        if mode == "deterministic-command-failed" {
            try await waitUntil {
                (try? await storeA.snapshot().runs.first { $0.id == run.id }?.invocations.first(where: { $0.id == call.id })?.status) == .failed
            }
            let failedRun = try #require(try await storeA.snapshot().runs.first { $0.id == run.id })
            #expect(remoteVerifyCount.value == 1)
            #expect(failedRun.status == .paused)
            #expect(failedRun.invocations.count == 1 && failedRun.invocations[0].status == .failed)
            #expect(failedRun.invocations[0].result?.candidateVerified != true)
            #expect(writeCount.value == 0)
        } else {
            try await waitUntil {
                (try? await storeA.snapshot().runs.first { $0.id == run.id }?.invocations.first(where: { $0.id == call.id })?.status) == .succeeded
            }
            let settledRun = try #require(try await storeA.snapshot().runs.first { $0.id == run.id })
            #expect(remoteVerifyCount.value == 2)
            let verifyCalls = settledRun.invocations.filter { $0.nodeID == verifyNode.id }
            #expect(verifyCalls.count == 1 && verifyCalls[0].status == .succeeded)
            #expect(verifyCalls[0].result?.candidateVerified == true)
            #expect(writeCount.value == 0)
        }
        await monitor.shutdown()
        await runner.shutdown()
    }

    // MARK: - Test Helpers

    private actor SuspensionGate {
        private var armed = false
        private var continuation: CheckedContinuation<Void, Never>?

        func arm() {
            armed = true
        }

        func isSuspended() -> Bool {
            continuation != nil
        }

        func pauseIfArmed() async {
            guard armed else { return }
            armed = false
            await withCheckedContinuation { cont in
                continuation = cont
            }
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    private actor AllowedProjectsBox {
        var allowed: Set<UUID>
        init(allowed: Set<UUID>) { self.allowed = allowed }
        func contains(_ id: UUID) -> Bool { allowed.contains(id) }
        func setAllowed(_ next: Set<UUID>) { allowed = next }
        func revokeAll() { allowed.removeAll() }
    }

    private actor MembershipBox {
        var members: Set<AgentID>
        init(members: [WorkspaceRoomMember]) { self.members = Set(members.map(\.agentID)) }
        func contains(_ member: WorkspaceRoomMember) -> Bool { members.contains(member.agentID) }
        func allMembers() -> Set<AgentID> { members }
        func add(_ member: WorkspaceRoomMember) { members.insert(member.agentID) }
        func remove(_ member: WorkspaceRoomMember) { members.remove(member.agentID) }
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for async workflow condition.")
    }

    @Test("Round 1 #2/#4/#6: Resume fails closed on remote catalog error, fetches homeDirectory for deferred-only remote Host, and remote Fresh provision checks Room existence before launch")
    func resumeRemoteCatalogFailClosedDeferredOnlyHomeAndRemoteProvisionRoomCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-xw-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let hostA = UUID()
        let hostB = UUID()
        let roomID = UUID()
        let devRole = UUID()
        let revRole = UUID()

        let paneA = WorkspacePaneIdentity(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneB = WorkspacePaneIdentity(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obsA = AgentWorkflowObservation(
            pluginID: "codex", processID: 101, processRuntimeID: "rt-a-101",
            workspacePane: paneA, paneID: "%1", conversationID: "conv-a",
            displayName: "Dev A", workingDirectory: "/Users/alice/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
        )
        let instBInitial = AgentWorkflowInstance(
            hostID: hostB, pluginID: "codex", processID: 202, processRuntimeID: "rt-b-202",
            workspacePane: paneB, paneID: "%2", conversationID: "conv-b",
            displayName: "Rev B", workingDirectory: "/Users/bob/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA)
        let instA = try await storeA.reconcile([obsA])[0]
        let failRemoteCatalog = LockIsolated(false)
        let remoteInstancesBox = LockIsolated([instBInitial])

        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                if failRemoteCatalog.value {
                    throw AgentWorkflowError("Remote Host B unreachable")
                }
                return RemoteWorkflowResponse(
                    instances: remoteInstancesBox.value,
                    homeDirectory: "/Users/bob"
                )
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            stageAttachmentChunk: { _, _ in true },
            dispatchInvocation: { _, req in
                RemoteWorkflowInvocationSnapshot(
                    runID: req.runID,
                    invocationID: req.invocation.id,
                    status: .awaitingAcceptance,
                    instance: instBInitial
                )
            },
            invocationStatus: { _, runID, id in
                RemoteWorkflowInvocationSnapshot(
                    runID: runID,
                    invocationID: id,
                    status: .awaitingAcceptance,
                    instance: instBInitial
                )
            },
            invocationResultText: { _, _, _, _ in .init(text: "", nextOffset: nil, totalBytes: 0) },
            controlInvocation: { _, _, runID, id, _ in
                RemoteWorkflowInvocationSnapshot(
                    runID: runID,
                    invocationID: id,
                    status: .running,
                    instance: instBInitial
                )
            },
            provisionRole: { _, _ in
                AgentWorkflowProvisionedResult(instance: instBInitial, launchedModelSelection: nil)
            },
            verifyCandidate: { _, _, _, _ in }
        )

        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { _ in },
            hostHomeDirectory: { "/Users/alice" },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        // Part 1 (#2): Cross-Host run where remote Host B's catalog fails during resume MUST fail closed!
        let stepA = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole, input: .init(text: "Build"))
        let stepB = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole, input: .init(text: "Review"))
        var defLive = AgentWorkflowDefinition(
            name: "Cross-Host Live",
            hostID: hostA,
            nodes: [stepA, stepB],
            edges: [.init(source: stepA.id, target: stepB.id)],
            entryNodeID: stepA.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")],
            workingDirectory: "~/repo"
        )
        defLive.usesRoles = true
        let savedLive = try await serviceA.save(defLive, expectedRevision: nil)
        let startedLive = try await serviceA.start(
            definitionID: savedLive.id,
            expectedRevision: savedLive.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [devRole: instA.target, revRole: instBInitial.target],
            startRoomID: roomID
        )
        let pausedLive = try await storeA.update(runID: startedLive.id) { $0.pause(reason: "Paused") }

        failRemoteCatalog.setValue(true)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await serviceA.resume(runID: pausedLive.id, expectedRevision: pausedLive.revision, roundLimit: nil)
        }
        let stillPaused = try #require(try await storeA.snapshot().runs.first { $0.id == pausedLive.id })
        #expect(stillPaused.status == .paused)

        // Restoring catalog lets valid run resume; then end it to free instA.
        failRemoteCatalog.setValue(false)
        let resumedLive = try await serviceA.resume(runID: pausedLive.id, expectedRevision: pausedLive.revision, roundLimit: nil)
        #expect(resumedLive.status == .running)
        _ = try await storeA.update(runID: resumedLive.id) { $0.end() }

        // Part 2 (#6): Deferred-only remote Host B (not yet in run.instances!) with `~/repo` target
        // and Host B concrete directory `/Users/bob/repo` MUST still fetch Host B's `/Users/bob`
        // homeDirectory on resume so `~/repo` expands to `/Users/bob/repo` rather than `/Users/alice/repo`!
        let autoSpecB = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .newRoom,
            workingDirectory: "/Users/bob/repo",
            hostID: hostB
        )
        let startedDeferred = try await serviceA.start(
            definitionID: savedLive.id,
            expectedRevision: savedLive.revision,
            requestID: UUID(),
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [devRole: instA.target],
            roleLaunchSpecs: [revRole: autoSpecB],
            startRoomID: roomID
        )
        #expect(startedDeferred.instances.allSatisfy { $0.hostID == hostA })
        #expect(startedDeferred.pinnedAutoCreateDirectories?[revRole] == "/Users/bob/repo")
        let pausedDeferred = try await storeA.update(runID: startedDeferred.id) { $0.pause(reason: "Deferred pause") }
        let resumedDeferred = try await serviceA.resume(
            runID: pausedDeferred.id,
            expectedRevision: pausedDeferred.revision,
            roundLimit: nil
        )
        #expect(resumedDeferred.status == .running)
        _ = try await storeA.update(runID: resumedDeferred.id) { $0.end() }

        // Part 3 (#4 remote sibling): Participant Host Fresh `.provisionRole` checks `roomMembers` inside
        // `verifyBeforeLaunch` so a Room deleted mid-preparation aborts BEFORE launching a tmux pane!
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("del-b.json"), hostID: hostB)
        let gateB = AgentWorkflowInputGate()
        let roomExistsB = LockIsolated(true)
        let remoteLaunchCount = LockIsolated(0)
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")
        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: gateB,
            temporaryDirectory: root.appendingPathComponent("del-b-tmp"),
            isAuthorized: { _, pid in pid == roomID },
            roomMembers: { pid in
                guard pid == roomID, roomExistsB.value else {
                    throw AgentWorkflowError("Room no longer exists.")
                }
                return []
            },
            bindProvisionedMember: { _, _ in },
            localOccupiedAgents: { [] },
            refreshCatalog: { [] },
            inspectInput: { $0 },
            inspectForFollowUp: { $0 },
            submit: { _, _, _, _, _ in },
            provisionRole: { _, _, verifyBeforeLaunch, _ in
                // Simulate Room being deleted during preparation right before launch!
                roomExistsB.setValue(false)
                try await verifyBeforeLaunch()
                remoteLaunchCount.withValue { $0 += 1 }
                return AgentWorkflowProvisionedResult(instance: instBInitial, launchedModelSelection: nil)
            },
            now: { now }
        )
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await runtimeB.handle(
                .provisionRole(RemoteWorkflowProvisionRequest(
                    roomID: roomID,
                    runID: UUID(),
                    roleID: revRole,
                    roleName: "Rev",
                    spec: autoSpecB,
                    record: AgentWorkflowProvisionedRole(
                        roleID: revRole,
                        creationID: UUID(),
                        pluginID: "codex",
                        workingDirectory: "/Users/bob/repo",
                        startedAt: now,
                        hostID: hostB
                    ),
                    authorizationExpiresAt: now.addingTimeInterval(3_600)
                )),
                caller: callerA
            )
        }
        #expect(remoteLaunchCount.value == 0)
    }

    @Test("Round 2 #2/#6: Cross-Host AgentWorkflowAutoResume refreshes remote catalog and homeDirectory, fails closed on offline or drift, and resumes aligned ~/repo across distinct homes")
    func round2CrossHostAutoResumeRefreshesRemoteAndHonorsHostHomes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r2-autoresume-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hostA = UUID(), hostB = UUID(), roomID = UUID()
        let devRole = UUID(), revRole = UUID()
        let gate = AgentWorkflowInputGate()

        let paneA = WorkspacePaneIdentity(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let obsABox = LockIsolated(AgentWorkflowObservation(
            pluginID: "codex", processID: 301, processRuntimeID: "rt-a-301",
            workspacePane: paneA, paneID: "%1", conversationID: "conv-a-1",
            displayName: "Dev A", workingDirectory: "/Users/alice/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
        ))
        let instBAligned = AgentWorkflowInstance(
            hostID: hostB, pluginID: "codex", processID: 302, processRuntimeID: "rt-b-302",
            workspacePane: .init(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2", conversationID: "conv-b-1",
            displayName: "Rev B", workingDirectory: "/Users/bob/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024), readiness: .ready
        )
        let instBDrifted: AgentWorkflowInstance = {
            var copy = instBAligned
            copy.workingDirectory = "/Users/bob/other-worktree"
            return copy
        }()

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a.json"), hostID: hostA, inputGate: gate)
        _ = try await storeA.reconcile([obsABox.value])

        let failRemoteBox = LockIsolated(false)
        let remoteInstancesBox = LockIsolated([instBAligned])
        let peerClient = RemoteWorkflowPeerClient(
            catalog: { _, _, _ in
                if failRemoteBox.value {
                    throw AgentWorkflowError("Remote Host B is offline")
                }
                return RemoteWorkflowResponse(
                    instances: remoteInstancesBox.value,
                    homeDirectory: "/Users/bob"
                )
            },
            reserve: { _, _, _, _, _ in },
            releaseReservation: { _, _ in },
            stageAttachmentChunk: { _, _ in true },
            dispatchInvocation: { _, req in
                RemoteWorkflowInvocationSnapshot(runID: req.runID, invocationID: req.invocation.id, status: .awaitingAcceptance, instance: instBAligned)
            },
            invocationStatus: { _, runID, id in
                RemoteWorkflowInvocationSnapshot(runID: runID, invocationID: id, status: .awaitingAcceptance, instance: instBAligned)
            },
            invocationResultText: { _, _, _, _ in .init(text: "", nextOffset: nil, totalBytes: 0) },
            controlInvocation: { _, _, runID, id, _ in
                RemoteWorkflowInvocationSnapshot(runID: runID, invocationID: id, status: .running, instance: instBAligned)
            },
            provisionRole: { _, _ in AgentWorkflowProvisionedResult(instance: instBAligned, launchedModelSelection: nil) },
            verifyCandidate: { _, _, _, _ in }
        )

        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsABox.value] },
            schedule: { _ in },
            hostHomeDirectory: { "/Users/alice" },
            remotePeerClient: peerClient,
            verifyRoomMembership: { _, _ in },
            now: { now }
        )

        let stepA = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole, input: .init(text: "Build"))
        let stepB = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole, input: .init(text: "Review"))
        var def = AgentWorkflowDefinition(
            name: "Cross-Host AutoResume",
            hostID: hostA,
            nodes: [stepA, stepB],
            edges: [.init(source: stepA.id, target: stepB.id)],
            entryNodeID: stepA.id,
            participants: [.init(agentInstanceID: devRole, name: "Dev"), .init(agentInstanceID: revRole, name: "Rev")],
            workingDirectory: "~/repo"
        )
        def.usesRoles = true
        let savedDef = try await serviceA.save(def, expectedRevision: nil)

        let scheduledRunIDs = LockIsolated<[UUID]>([])
        let restartSeq = LockIsolated(0)
        let autoResume = AgentWorkflowAutoResume(
            store: storeA,
            gate: gate,
            restart: { _, original, _, _, _ in
                let seq = restartSeq.withValue { v -> Int in v += 1; return v }
                obsABox.withValue {
                    $0.processID = 301 + Int32(seq)
                    $0.processRuntimeID = "rt-a-restarted-\(seq)"
                }
                return try await serviceA.refreshInstancesCatalog().first { $0.agentID == original.agentID }!
            },
            refresh: { try await serviceA.refreshInstancesCatalog() },
            prepareResumeContext: { run in try await serviceA.refreshParticipatingDirectoryContext(for: run) },
            schedule: { run in scheduledRunIDs.withValue { $0.append(run.id) } },
            now: { now }
        )

        func startAndFailLocalAuth() async throws -> UUID {
            failRemoteBox.setValue(false)
            remoteInstancesBox.setValue([instBAligned])
            let currentLocal = try await serviceA.refreshInstancesCatalog()[0]
            let started = try await serviceA.start(
                definitionID: savedDef.id,
                expectedRevision: savedDef.revision,
                requestID: UUID(),
                authorizationExpiresAt: now.addingTimeInterval(3_600),
                roleBindings: [devRole: currentLocal.target, revRole: instBAligned.target],
                startRoomID: roomID
            )
            _ = try await storeA.update(runID: started.id) { execution in
                let call = try execution.prepareInvocation(nodeID: stepA.id, now: now)
                try execution.beginWriting(
                    invocationID: call.id,
                    instance: currentLocal,
                    now: now,
                    hostHomeDirectory: "/Users/alice",
                    homeDirectoriesByHostID: [hostA: "/Users/alice", hostB: "/Users/bob"]
                )
                try execution.didWrite(invocationID: call.id)
                try execution.accept(invocationID: call.id, instance: currentLocal, nativeTurnID: "turn-\(started.id.uuidString)", transcriptPath: "/tmp/t.jsonl")
                try execution.fail(
                    invocationID: call.id,
                    instance: currentLocal,
                    nativeTurnID: "turn-\(started.id.uuidString)",
                    reason: "Your access token could not be refreshed. Please log out and sign in again."
                )
            }
            return started.id
        }

        // Case 1: Remote Host B goes offline before auto-resume -> MUST fail closed and stay paused!
        let runOfflineID = try await startAndFailLocalAuth()
        failRemoteBox.setValue(true)
        try await autoResume.check()
        let afterOffline = try #require(try await storeA.snapshot().runs.first { $0.id == runOfflineID })
        #expect(afterOffline.status == .paused)
        #expect(afterOffline.issue?.contains("Automatic Exit and Resume stopped") == true)
        #expect(!scheduledRunIDs.value.contains(runOfflineID))
        _ = try await storeA.update(runID: runOfflineID) { $0.end() }

        // Case 2: Remote Host B drifts to `/Users/bob/other-worktree` -> MUST detect drift via fresh remote catalog and stay paused!
        let runDriftID = try await startAndFailLocalAuth()
        remoteInstancesBox.setValue([instBDrifted])
        try await autoResume.check()
        let afterDrift = try #require(try await storeA.snapshot().runs.first { $0.id == runDriftID })
        #expect(afterDrift.status == .paused)
        #expect(afterDrift.issue?.contains("Automatic Exit and Resume stopped") == true)
        #expect(!scheduledRunIDs.value.contains(runDriftID))
        _ = try await storeA.update(runID: runDriftID) { $0.end() }

        // Case 3 (Preserved / #6): Aligned `~/repo` across `/Users/alice/repo` and `/Users/bob/repo` resumes cleanly!
        let runAlignedID = try await startAndFailLocalAuth()
        try await autoResume.check()
        let afterAligned = try #require(try await storeA.snapshot().runs.first { $0.id == runAlignedID })
        #expect(afterAligned.status == .running)
        #expect(scheduledRunIDs.value.contains(runAlignedID))
    }

    @Test("Round 1 #2: Cross-Host deferred first delivery auto-recovers via checkActiveRuns and preserves .busy across 90s")
    @MainActor
    func crossHostDeferredFirstDeliveryAutoRecoversAndPreservesBusyReadiness() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-r1-2-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostA = UUID()
        let hostB = UUID()
        let roomID = UUID()
        let obsA = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 101,
            processRuntimeID: "101:1:0",
            workspacePane: .init(serverID: "a-srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conv-a",
            displayName: "Local A",
            workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )
        let obsB = AgentWorkflowObservation(
            pluginID: "codex",
            processID: 202,
            processRuntimeID: "202:1:0",
            workspacePane: .init(serverID: "b-srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2",
            conversationID: "",
            displayName: "Remote B",
            workingDirectory: "/work/repo",
            capabilities: .init(maximumInputBytes: 100_000),
            readiness: .ready
        )

        let storeB = AgentWorkflowStore(fileURL: root.appendingPathComponent("b-ledger.json"), hostID: hostB)
        let instB = try #require(try await storeB.reconcile([obsB]).first)
        let delegatedB = AgentWorkflowDelegatedStore(fileURL: root.appendingPathComponent("b-delegated.json"), hostID: hostB)
        let catalogReadinessB = LockIsolated<AgentWorkflowReadiness>(.ready)
        let inspectReadinessB = LockIsolated<AgentWorkflowReadiness>(.ready)
        let remoteWrites = LockIsolated(0)
        let callerA = DelegatedWorkflowCaller(pairID: "pair-A", publicKey: "key-A", keyID: "kid-A")

        let runtimeB = AgentWorkflowDelegatedRuntime(
            delegatedStore: delegatedB,
            gate: .init(),
            temporaryDirectory: root.appendingPathComponent("b-tmp"),
            isAuthorized: { _, pid in pid == roomID },
            roomMembers: { pid in pid == roomID ? [instB.agentID] : [] },
            localOccupiedAgents: { [] },
            refreshCatalog: {
                var live = instB
                live.readiness = catalogReadinessB.value
                live.inputIssue = live.readiness == .unavailable ? "The Agent's input cursor is not visible." : nil
                return [live]
            },
            inspectInput: { input in
                var inspected = input
                inspected.readiness = inspectReadinessB.value
                inspected.inputIssue = inspected.readiness == .unavailable ? "The Agent's input cursor is not visible." : nil
                return inspected
            },
            inspectForFollowUp: { $0 },
            submit: { _, _, _, beforeWrite, _ in
                try beforeWrite { remoteWrites.withValue { $0 += 1 } }
            },
            now: { now }
        )

        let storeA = AgentWorkflowStore(fileURL: root.appendingPathComponent("a-ledger.json"), hostID: hostA)
        let instA = try #require(try await storeA.reconcile([obsA]).first)
        let dispatchCount = LockIsolated(0)
        let deferredDispatchReadiness = LockIsolated<[AgentWorkflowReadiness?]>([])
        let peerClientA = RemoteWorkflowPeerClient(
            catalog: { _, pid, runID in try await runtimeB.handle(.catalog(roomID: pid, runID: runID), caller: callerA) },
            reserve: { _, pid, runID, agentIDs, expiresAt in
                _ = try await runtimeB.handle(.reserve(roomID: pid, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: expiresAt), caller: callerA)
            },
            releaseReservation: { _, runID in
                _ = try await runtimeB.handle(.releaseReservation(runID: runID), caller: callerA)
            },
            stageAttachmentChunk: { _, chunk in
                try await runtimeB.handle(.stageAttachmentChunk(chunk), caller: callerA).stagedAttachmentComplete ?? false
            },
            dispatchInvocation: { _, req in
                // Round-trip over JSON to exercise wire encoding/decoding of `retryDeferredReadiness`.
                let snapshot = try #require(try await runtimeB.handle(.dispatchInvocation(req), caller: callerA).invocation)
                let data = try JSONEncoder().encode(snapshot)
                let decoded = try JSONDecoder().decode(RemoteWorkflowInvocationSnapshot.self, from: data)
                dispatchCount.withValue { $0 += 1 }
                if decoded.retryDeferred {
                    deferredDispatchReadiness.withValue { $0.append(decoded.retryDeferredReadiness) }
                }
                return decoded
            },
            invocationStatus: { _, runID, invID in
                try #require(try await runtimeB.handle(.invocationStatus(runID: runID, invocationID: invID), caller: callerA).invocation)
            },
            invocationResultText: { _, runID, invID, offset in
                try #require(try await runtimeB.handle(.invocationResultText(runID: runID, invocationID: invID, offset: offset), caller: callerA).resultText)
            },
            controlInvocation: { _, pid, runID, invID, action in
                try #require(try await runtimeB.handle(.controlInvocation(roomID: pid, runID: runID, invocationID: invID, action: action), caller: callerA).invocation)
            },
            provisionRole: { _, req in
                let res = try await runtimeB.handle(.provisionRole(req), caller: callerA)
                return AgentWorkflowProvisionedResult(instance: try #require(res.provisionedInstance), launchedModelSelection: res.launchedModelSelection)
            },
            verifyCandidate: { _, pid, dir, manifest in
                _ = try await runtimeB.handle(.verifyCandidate(roomID: pid, directory: dir, manifestText: manifest), caller: callerA)
            }
        )

        let composedA = RemoteAgentWorkflowTransport.compose(
            localHostID: hostA,
            store: storeA,
            local: AgentWorkflowTransport(inspect: { _ in instA }, prepare: { _, _ in }, write: { _, _ in }),
            remote: peerClientA,
            now: { now }
        )
        let testClock = TestClock()
        let runnerA = AgentWorkflowRunner(
            store: storeA,
            transport: composedA,
            clock: AnyClock(testClock),
            now: { now },
            onFailure: { Issue.record("\($0)") }
        )
        defer { Task { await runnerA.shutdown() } }
        let serviceA = AgentWorkflowService(
            store: storeA,
            scan: { _ in [obsA] },
            schedule: { await runnerA.schedule(runID: $0) },
            onBusyPending: { await runnerA.clearDeferredRetries(for: $0) },
            remotePeerClient: peerClientA,
            verifyRoomMembership: { _, _ in },
            roomCatalogProvider: { pid in
                let remote = try await peerClientA.catalog(hostB, pid, nil)
                return AgentWorkflowRoomCatalog(
                    roomID: pid,
                    instances: [instA] + (remote.instances ?? []),
                    hosts: [
                        .init(hostID: hostA, hostName: "Mac A", isConnected: true, isAuthorized: true),
                        .init(hostID: hostB, hostName: "Mac B", isConnected: true, isAuthorized: true),
                    ]
                )
            },
            now: { now }
        )

        let roleB = UUID()
        let stepB = AgentWorkflowNode(name: "RemoteB", agentInstanceID: roleB, input: .init(text: "Run step"))
        var def = AgentWorkflowDefinition(
            name: "Cross-Host Deferral",
            hostID: hostA,
            nodes: [stepB],
            edges: [],
            entryNodeID: stepB.id,
            participants: [.init(agentInstanceID: roleB, name: "B")]
        )
        def.usesRoles = true
        let savedDef = try await serviceA.save(def, expectedRevision: nil)

        // Part 1: Participant final inspect returns `.unavailable` while invocation snapshot was `.ready`.
        // Recovery driven ONLY by `serviceA.checkActiveRuns()` must refresh remote catalog and deliver ONCE.
        catalogReadinessB.setValue(.ready)
        inspectReadinessB.setValue(.unavailable)
        let run1ID = UUID()
        _ = try await serviceA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: run1ID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: roomID
        )
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == run1ID }
            return run?.instances.first(where: { $0.agentID == instB.agentID })?.readiness == .unavailable
                && run?.invocations.first?.status == .pending
        }
        let deferredRun1 = try #require(try await storeA.snapshot().runs.first { $0.id == run1ID })
        #expect(deferredDispatchReadiness.value == [.unavailable])
        #expect(deferredRun1.status == .running)
        #expect(deferredRun1.invocations.first?.instance?.readiness == .ready)
        #expect(remoteWrites.value == 0)

        inspectReadinessB.setValue(.ready)
        try await serviceA.checkActiveRuns()
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == run1ID }
            return run?.invocations.first?.status == .awaitingAcceptance
        }
        #expect(remoteWrites.value == 1)
        _ = try await storeA.update(runID: run1ID) { $0.end() }
        try await delegatedB.releaseReservation(runID: run1ID, coordinatorPairID: callerA.pairID)

        // Part 2 (F1/TC6): Keep remote catalog `.ready` until Participant's `dispatchInvocation`
        // actually returns `retryDeferred: true, retryDeferredReadiness: .busy` over the wire.
        // Then switch catalog to `.busy` and verify Coordinator preserves `.busy` across 90s with
        // zero duplicate dispatches, before auto-delivering ONCE via `serviceA.checkActiveRuns()`.
        catalogReadinessB.setValue(.ready)
        inspectReadinessB.setValue(.busy)
        let run2ID = UUID()
        _ = try await serviceA.start(
            definitionID: savedDef.id,
            expectedRevision: savedDef.revision,
            requestID: run2ID,
            authorizationExpiresAt: now.addingTimeInterval(3_600),
            roleBindings: [roleB: instB.target],
            startRoomID: roomID
        )
        try await waitUntil {
            guard deferredDispatchReadiness.value.contains(.busy) else { return false }
            let run = try? await storeA.snapshot().runs.first { $0.id == run2ID }
            return run?.instances.first(where: { $0.agentID == instB.agentID })?.readiness == .busy
                && run?.invocations.first?.status == .pending
        }
        #expect(deferredDispatchReadiness.value == [.unavailable, .busy])
        let dispatchesAfterBusyDefer = dispatchCount.value
        #expect(remoteWrites.value == 1)

        catalogReadinessB.setValue(.busy)
        for _ in 0..<3 {
            await testClock.advance(by: .seconds(30))
            try await serviceA.checkActiveRuns()
        }
        let stillBusyRun2 = try #require(try await storeA.snapshot().runs.first { $0.id == run2ID })
        #expect(stillBusyRun2.status == .running)
        #expect(stillBusyRun2.invocations.first?.status == .pending)
        #expect(stillBusyRun2.instances.first(where: { $0.agentID == instB.agentID })?.readiness == .busy)
        #expect(dispatchCount.value == dispatchesAfterBusyDefer)
        #expect(remoteWrites.value == 1)

        catalogReadinessB.setValue(.ready)
        inspectReadinessB.setValue(.ready)
        try await serviceA.checkActiveRuns()
        try await waitUntil {
            let run = try? await storeA.snapshot().runs.first { $0.id == run2ID }
            return run?.invocations.first?.status == .awaitingAcceptance
        }
        #expect(dispatchCount.value == dispatchesAfterBusyDefer + 1)
        #expect(remoteWrites.value == 2)

        // Part 3: Backward-compatibility check when older Participant JSON omits `retryDeferredReadiness`.
        let legacySnapshot = RemoteWorkflowInvocationSnapshot(
            runID: run2ID,
            invocationID: UUID(),
            status: .pending,
            instance: instB,
            issue: "Legacy transient redraw",
            inputNotWritten: false,
            retryDeferred: true
        )
        let encoded = try JSONEncoder().encode(legacySnapshot)
        var jsonObject = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        jsonObject.removeValue(forKey: "retryDeferredReadiness")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)
        let decodedLegacy = try JSONDecoder().decode(RemoteWorkflowInvocationSnapshot.self, from: legacyData)
        #expect(decodedLegacy.retryDeferred == true)
        #expect(decodedLegacy.retryDeferredReadiness == nil)
    }
}
