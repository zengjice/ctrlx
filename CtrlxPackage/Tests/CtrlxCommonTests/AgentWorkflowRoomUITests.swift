import Clocks
import CryptoKit
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore
#if os(macOS)
    import AppKit
    import SwiftUI
#endif

@Suite("Cross-Host Project Workflow UI models & capability gating")
@MainActor
struct AgentWorkflowRoomUITests {
    private func makeInstance(
        hostID: UUID,
        serverID: String,
        sessionID: UUID = UUID(),
        paneUUID: UUID = UUID(),
        pid: Int32,
        roomName: String = "main",
        tabName: String = "codex",
        directory: String = "/work/repo"
    ) -> AgentWorkflowInstance {
        AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: pid,
            processRuntimeID: "rt-\(serverID)-\(pid)",
            workspacePane: .init(serverID: serverID, sessionID: sessionID, windowID: UUID(), paneID: paneUUID),
            paneID: "%1",
            conversationID: UUID().uuidString,
            displayName: "\(roomName) · \(tabName)",
            workingDirectory: directory,
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
    }

    @Test("Cross-Host Agent picker separates identical room names/pane IDs and searches by Host name")
    func crossHostPickerSeparatesRoomsAndSearchesByHostName() {
        let hostA = UUID()
        let hostB = UUID()
        let roleDev = UUID()
        let roleRev = UUID()

        let instA = makeInstance(hostID: hostA, serverID: "server-a", pid: 101, roomName: "main", tabName: "codex-a", directory: "/Users/alice/app")
        let instB = makeInstance(hostID: hostB, serverID: "server-b", pid: 202, roomName: "main", tabName: "codex-b", directory: "/Users/bob/app")

        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: roleDev)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: roleRev)
        var definition = AgentWorkflowDefinition(
            name: "Cross-Host Review",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [AgentWorkflowEdge(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [
                AgentWorkflowParticipant(agentInstanceID: roleDev, name: "Dev"),
                AgentWorkflowParticipant(agentInstanceID: roleRev, name: "Rev"),
            ]
        )
        definition.usesRoles = true
        definition.agentTargets = [roleDev: instA.target]

        let hostNames: [UUID: String] = [hostA: "MacBook Pro", hostB: "Mac Studio"]
        let allModel = AgentWorkflowAgentPickerModel.build(
            instances: [instA, instB],
            definition: definition,
            roleID: roleRev,
            occupancy: AgentWorkflowOccupancy(runs: []),
            hostNamesByHostID: hostNames
        )
        #expect(allModel.primaryVisibleInstances.map(\.agentID) == [instB.agentID])

        // Searching by remote Host name matches the remote Agent
        let matchingHostSearch = AgentWorkflowAgentPickerModel.build(
            instances: [instA, instB],
            definition: definition,
            roleID: roleRev,
            occupancy: AgentWorkflowOccupancy(runs: []),
            searchQuery: "Mac Studio",
            hostNamesByHostID: hostNames
        )
        #expect(matchingHostSearch.primaryVisibleInstances.map(\.agentID) == [instB.agentID])

        let nonMatchingHostSearch = AgentWorkflowAgentPickerModel.build(
            instances: [instA, instB],
            definition: definition,
            roleID: roleRev,
            occupancy: AgentWorkflowOccupancy(runs: []),
            searchQuery: "Mac Mini",
            hostNamesByHostID: hostNames
        )
        #expect(nonMatchingHostSearch.primaryVisibleInstances.isEmpty)
    }

    @Test("AgentWorkflowEndpoint enforces roomWorkflowVersion capability gating while keeping single-Host v16 intact")
    func endpointProjectWorkflowCapabilityGating() throws {
        let hostID = UUID()
        let projectID = UUID()
        let node = AgentWorkflowNode(name: "Step", content: .init(text: "Hello"))
        let singleHostDef = AgentWorkflowDefinition(
            name: "Single",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id
        )
        let roleID = UUID()
        let remoteNode = AgentWorkflowNode(name: "Remote Step", agentInstanceID: roleID)
        var crossHostDef = AgentWorkflowDefinition(
            name: "Cross-Host WF",
            hostID: hostID,
            nodes: [remoteNode],
            edges: [],
            entryNodeID: remoteNode.id,
            participants: [.init(agentInstanceID: roleID, name: "Remote")]
        )
        crossHostDef.usesRoles = true
        crossHostDef.agentTargets = [roleID: AgentWorkflowTarget(hostID: UUID(), windowID: UUID(), paneID: UUID())]

        let legacyEndpoint = AgentWorkflowEndpoint(
            id: "legacy",
            name: "Legacy Mac",
            connected: { true },
            supported: { true },
            supportsRoomWorkflows: { false }
        ) { _ in
            AgentWorkflowResponse(hostID: hostID)
        }

        // Room-agnostic save passes on legacy Host without roomWorkflowVersion
        let legacySingleCmd = try legacyEndpoint.prepareCommand(.save(singleHostDef, expectedRevision: nil), hostID: hostID)
        #expect(legacySingleCmd.version == AgentWorkflowWire.version)
        #expect(legacySingleCmd.roomWorkflowVersion == nil)

        // Room-agnostic save rejects cross-Host bindings on any Host, and roomCatalog fails clearly on legacy Host
        #expect(throws: AgentWorkflowError.self) {
            _ = try legacyEndpoint.prepareCommand(.save(crossHostDef, expectedRevision: nil), hostID: hostID)
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try legacyEndpoint.prepareCommand(.roomCatalog(roomID: projectID), hostID: hostID)
        }

        let modernEndpoint = AgentWorkflowEndpoint(
            id: "modern",
            name: "Modern Mac",
            connected: { true },
            supported: { true },
            supportsRoomWorkflows: { true }
        ) { _ in
            AgentWorkflowResponse(hostID: hostID)
        }

        let modernStartCmd = try modernEndpoint.prepareCommand(
            .start(
                definitionID: singleHostDef.id,
                expectedRevision: 1,
                requestID: UUID(),
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                startRoomID: projectID
            ),
            hostID: hostID
        )
        #expect(modernStartCmd.version == AgentWorkflowWire.version)
        #expect(modernStartCmd.roomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion)

        let modernCatalogCmd = try modernEndpoint.prepareCommand(.roomCatalog(roomID: projectID), hostID: hostID)
        #expect(modernCatalogCmd.roomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion)
    }

    @Test("AgentWorkflowAgentLaunchSpec preserves optional cross-Host target hostID through Codable")
    func launchSpecPreservesTargetHostID() throws {
        let targetHost = UUID()
        let spec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .newRoom,
            workingDirectory: "/work/service",
            roomName: "Service",
            hostID: targetHost
        )
        let data = try JSONEncoder().encode(spec)
        let decoded = try JSONDecoder().decode(AgentWorkflowAgentLaunchSpec.self, from: data)
        #expect(decoded.hostID == targetHost)
        #expect(decoded.workingDirectory == "/work/service")
    }

    @Test("Single-Host auto-create directory fingerprint matches exact legacy v16 format without hostID prefix (#18)")
    func legacySingleHostAutoCreateDirectoryFingerprintPreserved() {
        let hostID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let defID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let roleBound = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let roleAuto = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        let paneUUID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let sessionUUID = UUID(uuidString: "66666666-6666-6666-6666-666666666666")!

        let boundInst = AgentWorkflowInstance(
            id: roleBound,
            hostID: hostID,
            pluginID: "codex",
            processID: 10,
            processRuntimeID: "rt-10",
            workspacePane: .init(serverID: "srv-1", sessionID: sessionUUID, windowID: UUID(), paneID: paneUUID),
            paneID: "%1",
            conversationID: "conv-1",
            displayName: "Dev",
            workingDirectory: "/work/a",
            capabilities: .init(maximumInputBytes: 65_536),
            readiness: .ready
        )
        let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: roleBound)
        let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: roleAuto)
        var def = AgentWorkflowDefinition(
            id: defID,
            name: "Legacy v16 Auto-Create",
            hostID: hostID,
            nodes: [n1, n2],
            edges: [AgentWorkflowEdge(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [
                AgentWorkflowParticipant(agentInstanceID: roleBound, name: "Dev"),
                AgentWorkflowParticipant(agentInstanceID: roleAuto, name: "Rev"),
            ]
        )
        def.template = .init(scenarioID: "review-loop", version: 1)
        def.usesRoles = true
        def.agentTargets = [roleBound: boundInst.target]
        def.agentLaunchSpecs = [
            roleAuto: AgentWorkflowAgentLaunchSpec(
                pluginID: "codex",
                destination: .newRoom,
                workingDirectory: "/work/b"
            ),
        ]

        let check = AgentWorkflowDirectoryCheck.evaluate(
            definition: def,
            instances: [boundInst],
            homeDirectory: "/Users/alice"
        )
        #expect(check.requiresConfirmation)

        // Independently compute the exact v16 SHA-256 fingerprint (no hostID in `auto:` token)
        let expectedLines = [
            "v1",
            defID.uuidString,
            String(def.revision),
            "review-loop",
            "",
            "\(roleBound.uuidString)\u{1F}bound:\(hostID.uuidString):\(paneUUID.uuidString)\u{1F}/work/a",
            "\(roleAuto.uuidString)\u{1F}auto:codex:newRoom::\u{1F}/work/b",
        ].joined(separator: "\n")
        let expectedDigest = SHA256.hash(data: Data(expectedLines.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(check.fingerprint == expectedDigest)

        // Verify cross-Host explicit `spec.hostID != nil` produces a distinct fingerprint.
        var projectDef = def
        projectDef.agentLaunchSpecs?[roleAuto]?.hostID = UUID()
        let projectCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: projectDef,
            instances: [boundInst],
            homeDirectory: "/Users/alice"
        )
        #expect(check.fingerprint != projectCheck.fingerprint)
    }

    @Test("AgentWorkflowRoomCatalog exposes per-Host launch catalogs (#6)")
    func roomCatalogExposesLaunchCatalogsByHost() {
        let hostA = UUID()
        let hostB = UUID()
        let engineA = AgentWorkflowLaunchCatalog.Engine(id: "codex", name: "Codex")
        let engineB = AgentWorkflowLaunchCatalog.Engine(id: "claude-code", name: "Claude Code")
        let catalog = AgentWorkflowRoomCatalog(
            roomID: UUID(),
            instances: [],
            hosts: [
                .init(hostID: hostA, hostName: "Mac A", isConnected: true, isAuthorized: true, launchCatalog: .init(engines: [engineA], sessions: [])),
                .init(hostID: hostB, hostName: "Mac B", isConnected: true, isAuthorized: true, launchCatalog: .init(engines: [engineB], sessions: [])),
            ]
        )
        #expect(catalog.launchCatalogsByHostID[hostA]?.engines.map(\.id) == ["codex"])
        #expect(catalog.launchCatalogsByHostID[hostB]?.engines.map(\.id) == ["claude-code"])
    }

    @Test("Cross-Host model scope keys and followedWorkingDirectory isolate Host A vs Host B and recalculate on Host switch")
    func crossHostModelScopeKeyAndFollowedDirectoryIsolateHosts() {
        let projectP = UUID()
        let projectQ = UUID()
        let hostA = UUID()
        let hostB = UUID()

        // Scope keys isolate across Project, Host, plugin, provider, and effective directory.
        let keyA = AgentWorkflowAutoCreateRoleView.modelLoadScopeKey(
            roomID: projectP,
            hostID: hostA,
            pluginID: "codex",
            providerID: nil,
            effectiveDirectory: "/work/shared"
        )
        let keyB = AgentWorkflowAutoCreateRoleView.modelLoadScopeKey(
            roomID: projectP,
            hostID: hostB,
            pluginID: "codex",
            providerID: nil,
            effectiveDirectory: "/work/shared"
        )
        let keyQ = AgentWorkflowAutoCreateRoleView.modelLoadScopeKey(
            roomID: projectQ,
            hostID: hostB,
            pluginID: "codex",
            providerID: nil,
            effectiveDirectory: "/work/shared"
        )
        #expect(keyA != keyB)
        #expect(keyB != keyQ)

        // Switching targetHostID recalculates followedWorkingDirectory for the CURRENT Host without leaking Host A's dir to Host B.
        let roleBoundA = UUID()
        let roleBoundB = UUID()
        let roleAuto = UUID()
        let paneA = WorkspacePaneIdentity(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneB = WorkspacePaneIdentity(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let instA = AgentWorkflowInstance(
            hostID: hostA, pluginID: "codex", processID: 1, processRuntimeID: "rt-a",
            workspacePane: paneA, paneID: "%1", conversationID: "c-a", displayName: "Dev A",
            workingDirectory: "/Users/alice/repo-a", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let instB = AgentWorkflowInstance(
            hostID: hostB, pluginID: "codex", processID: 2, processRuntimeID: "rt-b",
            workspacePane: paneB, paneID: "%2", conversationID: "c-b", displayName: "Rev B",
            workingDirectory: "/Users/bob/repo-b", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let n1 = AgentWorkflowNode(name: "A", agentInstanceID: roleBoundA)
        let n2 = AgentWorkflowNode(name: "B", agentInstanceID: roleBoundB)
        let n3 = AgentWorkflowNode(name: "Auto", agentInstanceID: roleAuto)
        var def = AgentWorkflowDefinition(
            name: "Cross Host Follow",
            hostID: hostA,
            nodes: [n1, n2, n3],
            edges: [.init(source: n1.id, target: n2.id), .init(source: n2.id, target: n3.id)],
            entryNodeID: n1.id,
            participants: [
                .init(agentInstanceID: roleBoundA, name: "Dev A"),
                .init(agentInstanceID: roleBoundB, name: "Rev B"),
                .init(agentInstanceID: roleAuto, name: "Auto"),
            ]
        )
        def.usesRoles = true
        def.agentTargets = [roleBoundA: instA.target, roleBoundB: instB.target]
        def.agentLaunchSpecs = [roleAuto: .init(pluginID: "codex", destination: .followBoundRole)]

        // Before saving (spec.hostID is still nil/hostA), switching Target Host picker to hostB resolves hostB's bound role dir!
        let followedOnA = AgentWorkflowModelSettings.followedWorkingDirectory(
            for: roleAuto,
            in: def,
            instances: [instA, instB],
            sessionDirectories: [:],
            targetHostID: hostA
        )
        let followedOnB = AgentWorkflowModelSettings.followedWorkingDirectory(
            for: roleAuto,
            in: def,
            instances: [instA, instB],
            sessionDirectories: [:],
            targetHostID: hostB
        )
        #expect(followedOnA == "/Users/alice/repo-a")
        #expect(followedOnB == "/Users/bob/repo-b")

        // When NO role is bound on hostB, switching Target Host to hostB MUST return nil (never carry over Host A's dir!).
        let followedOnBWithoutBInstance = AgentWorkflowModelSettings.followedWorkingDirectory(
            for: roleAuto,
            in: def,
            instances: [instA],
            sessionDirectories: [:],
            targetHostID: hostB
        )
        #expect(followedOnBWithoutBInstance == nil)

        // Remote `.existingRoom` resolves directory from Host B's launchCatalog sessions, never Coordinator A's sessions.
        let roomBSession = AgentWorkflowLaunchCatalog.Session(name: "Room B", identity: paneB, directory: "/Users/bob/room-b")
        def.agentLaunchSpecs?[roleAuto] = .init(
            pluginID: "codex",
            destination: .existingRoom,
            session: AgentWorkflowSessionReference(paneB),
            hostID: hostB
        )
        let resolvedRemoteRoomDir = AgentWorkflowModelSettings.resolvedLaunchWorkingDirectory(
            for: roleAuto,
            in: def,
            instances: [instA],
            sessionDirectories: [AgentWorkflowSessionReference(paneA): "/Users/alice/room-a"],
            launchCatalogsByHostID: [hostB: .init(engines: [], sessions: [roomBSession])]
        )
        #expect(resolvedRemoteRoomDir == "/Users/bob/room-b")
    }

    @MainActor
    @Test("Round 2 Review (#2): Auto-create remaining scopes remote Room to Host B engines, sets hostID, keeps Auto provider, and preserves single-Host behavior")
    func crossHostAutoCreateRemainingUsesRemoteHostEnginesSetsHostIDAndKeepsAutoProvider() throws {
        let projectID = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let hostOffline = UUID()
        let sessionA = UUID()
        let sessionB = UUID()
        let emptySessionB = UUID()
        let paneA = WorkspacePaneIdentity(serverID: "srv-a", sessionID: sessionA, windowID: UUID(), paneID: UUID())
        let paneB = WorkspacePaneIdentity(serverID: "srv-b", sessionID: sessionB, windowID: UUID(), paneID: UUID())
        let emptyPaneB = WorkspacePaneIdentity(serverID: "srv-b", sessionID: emptySessionB, windowID: UUID(), paneID: UUID())

        let engineA = AgentWorkflowLaunchCatalog.Engine(
            id: "codex",
            name: "Codex A",
            providers: [.init(id: "openai:c1", name: "Account A C1")],
            defaultProviderID: "openai:c1",
            supportsLaunchModelSelection: true
        )
        let engineB = AgentWorkflowLaunchCatalog.Engine(
            id: "codex",
            name: "Codex B",
            providers: [.init(id: "openai:c2", name: "Account B C2")],
            defaultProviderID: "openai:c2",
            supportsLaunchModelSelection: true
        )
        let localCatalog = AgentWorkflowLaunchCatalog(
            engines: [engineA],
            sessions: [.init(name: "Room A", identity: paneA, directory: "/Users/alice/repo-a")]
        )
        let remoteCatalogB = AgentWorkflowLaunchCatalog(
            engines: [engineB],
            sessions: [
                .init(name: "Room B", identity: paneB, directory: "/Users/bob/repo-b"),
                .init(name: "Empty Room B", identity: emptyPaneB, directory: "/Users/bob/empty-b"),
            ]
        )
        let roomCatalog = AgentWorkflowRoomCatalog(
            roomID: projectID,
            instances: [],
            hosts: [
                .init(hostID: hostA, hostName: "Mac A", isConnected: true, isAuthorized: true, launchCatalog: localCatalog, supportsRemoteModels: true),
                .init(hostID: hostB, hostName: "Mac B", isConnected: true, isAuthorized: true, launchCatalog: remoteCatalogB, supportsRemoteModels: true),
                .init(hostID: hostOffline, hostName: "Offline Mac", isConnected: false, isAuthorized: false, launchCatalog: nil, supportsRemoteModels: false),
            ]
        )

        let instA = AgentWorkflowInstance(
            hostID: hostA, pluginID: "codex", processID: 10, processRuntimeID: "rt-a",
            workspacePane: paneA, paneID: "%1", conversationID: "conv-a", displayName: "Room A · Dev",
            workingDirectory: "/Users/alice/repo-a", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let instB = AgentWorkflowInstance(
            hostID: hostB, pluginID: "codex", processID: 20, processRuntimeID: "rt-b",
            workspacePane: paneB, paneID: "%2", conversationID: "conv-b", displayName: "Room B · Dev",
            workingDirectory: "/Users/bob/repo-b", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready
        )
        let groups = AgentWorkflowRoomGroup.buildGroups(
            instances: [instA, instB],
            sessions: localCatalog.sessions + remoteCatalogB.sessions,
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            includeEmptySessions: true
        )
        let roomA = try #require(groups.first { $0.sessionReference == AgentWorkflowSessionReference(paneA) })
        let roomB = try #require(groups.first { $0.sessionReference == AgentWorkflowSessionReference(paneB) })
        let emptyRoomB = try #require(groups.first { $0.sessionReference == AgentWorkflowSessionReference(emptyPaneB) })

        // Target Host resolution distinguishes Coordinator Room A vs remote Room B (live and empty).
        #expect(AgentWorkflowStartView.targetHostID(for: roomA, coordinatorHostID: hostA, roomCatalog: roomCatalog) == hostA)
        #expect(AgentWorkflowStartView.targetHostID(for: roomB, coordinatorHostID: hostA, roomCatalog: roomCatalog) == hostB)
        #expect(AgentWorkflowStartView.targetHostID(for: emptyRoomB, coordinatorHostID: hostA, roomCatalog: roomCatalog) == hostB)

        // Engine lookup uses Host B's engines for Host B and fails closed (nil) when remote Host is offline/missing catalog.
        #expect(AgentWorkflowStartView.enginesForAutoCreate(
            roomHostID: hostB,
            coordinatorHostID: hostA,
            localLaunchCatalog: localCatalog,
            roomCatalog: roomCatalog
        )?.map(\.name) == ["Codex B"])
        #expect(AgentWorkflowStartView.enginesForAutoCreate(
            roomHostID: hostOffline,
            coordinatorHostID: hostA,
            localLaunchCatalog: localCatalog,
            roomCatalog: roomCatalog
        ) == nil)
        #expect(AgentWorkflowStartView.enginesForAutoCreate(
            roomHostID: hostB,
            coordinatorHostID: hostA,
            localLaunchCatalog: localCatalog,
            roomCatalog: nil
        ) == nil)

        // 2-role Project workflow: role1 bound to instB, role2 previously had a Host A auto-create spec with A's provider & model.
        let role1 = UUID()
        let role2 = UUID()
        let n1 = AgentWorkflowNode(name: "Implement", agentInstanceID: role1)
        let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: role2)
        var baseline = AgentWorkflowDefinition(
            name: "Cross-Host Batch Auto-Create",
            hostID: hostA,
            nodes: [n1, n2],
            edges: [.init(source: n1.id, target: n2.id)],
            entryNodeID: n1.id,
            participants: [.init(agentInstanceID: role1, name: "Dev"), .init(agentInstanceID: role2, name: "Reviewer")]
        )
        baseline.usesRoles = true
        baseline.agentLaunchSpecs = [
            role2: .init(
                pluginID: "codex",
                providerID: "openai:c1",
                modelSelection: .init(model: "model-a-only", effort: "low"),
                destination: .newRoom,
                workingDirectory: "/Users/alice/repo-a",
                hostID: nil
            ),
        ]

        // Auto-create remaining in Host B's Room B must set hostID == hostB, keep Auto provider (nil),
        // drop Host A's modelSelection, and point to Room B's session & directory.
        var workingB = baseline
        workingB.bind(instB.target, to: role1)
        workingB.setLaunchSpec(nil, for: role2)
        let ticketB = AgentWorkflowRoleMatcher.AutoCreateTicket(roomID: roomB.id, generation: 1)
        let outcomeB = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticketB,
            currentRoomID: roomB.id,
            currentGeneration: 1,
            unfilledRoleIDs: [role2],
            room: roomB,
            originalDefinition: baseline,
            instances: [instA, instB],
            engines: [engineB],
            targetHostID: hostB,
            coordinatorHostID: hostA,
            to: &workingB
        )
        #expect(outcomeB.applied && outcomeB.filledCount == 1 && outcomeB.stillUnfilled.isEmpty)
        let createdSpecB = try #require(workingB.launchSpec(for: role2))
        #expect(createdSpecB.hostID == hostB)
        #expect(createdSpecB.providerID == nil)
        #expect(createdSpecB.modelSelection == nil)
        #expect(createdSpecB.destination == .existingRoom)
        #expect(createdSpecB.session == roomB.sessionReference)
        #expect(createdSpecB.workingDirectory == "/Users/bob/repo-b")

        // Same-Host reuse on Host B preserves an existing Host B provider & model override.
        var baselineOnB = baseline
        baselineOnB.agentLaunchSpecs = [
            role2: .init(
                pluginID: "codex",
                providerID: "openai:c2",
                modelSelection: .init(model: "model-b-pro", effort: "high"),
                destination: .newRoom,
                workingDirectory: "/Users/bob/old-b",
                hostID: hostB
            ),
        ]
        var workingReuseB = baselineOnB
        workingReuseB.setLaunchSpec(nil, for: role2)
        let reuseOutcome = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticketB,
            currentRoomID: roomB.id,
            currentGeneration: 1,
            unfilledRoleIDs: [role2],
            room: roomB,
            originalDefinition: baselineOnB,
            instances: [instA, instB],
            engines: [engineB],
            targetHostID: hostB,
            coordinatorHostID: hostA,
            to: &workingReuseB
        )
        #expect(reuseOutcome.applied && reuseOutcome.filledCount == 1)
        #expect(workingReuseB.launchSpec(for: role2)?.hostID == hostB)
        #expect(workingReuseB.launchSpec(for: role2)?.providerID == "openai:c2")
        #expect(workingReuseB.launchSpec(for: role2)?.modelSelection == .init(model: "model-b-pro", effort: "high"))

        // Preserved single-Host path: Room A keeps hostID == nil and Host A's defaultProviderID.
        var singleBaseline = baseline
        singleBaseline.agentLaunchSpecs = nil
        var workingA = singleBaseline
        let ticketA = AgentWorkflowRoleMatcher.AutoCreateTicket(roomID: roomA.id, generation: 1)
        let outcomeA = AgentWorkflowRoleMatcher.applyAutoCreateRemaining(
            ticket: ticketA,
            currentRoomID: roomA.id,
            currentGeneration: 1,
            unfilledRoleIDs: [role2],
            room: roomA,
            originalDefinition: singleBaseline,
            instances: [instA],
            engines: [engineA],
            targetHostID: nil,
            coordinatorHostID: hostA,
            to: &workingA
        )
        #expect(outcomeA.applied && outcomeA.filledCount == 1)
        #expect(workingA.launchSpec(for: role2)?.hostID == nil)
        #expect(workingA.launchSpec(for: role2)?.providerID == "openai:c1")
    }

    @MainActor
    @Test("Round 3 Review (#7): Cross-Host Room menu labels disambiguate Hosts and shorten paths with each Host's homeDirectory while preserving single-Host formatting")
    func crossHostRoomMenuLabelsIdentifyHostAndShortenWithHostHomeDirectory() throws {
        let projectID = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let hostC = UUID()

        let paneA = WorkspacePaneIdentity(serverID: "srv-a", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let paneB = WorkspacePaneIdentity(serverID: "srv-b", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let emptySharedASessionID = UUID()
        let emptySharedBSessionID = UUID()
        let emptyCSessionID = UUID()
        let emptySharedAPane = WorkspacePaneIdentity(serverID: "srv-a", sessionID: emptySharedASessionID, windowID: UUID(), paneID: UUID())
        let emptySharedBPane = WorkspacePaneIdentity(serverID: "srv-b", sessionID: emptySharedBSessionID, windowID: UUID(), paneID: UUID())
        let emptyCPane = WorkspacePaneIdentity(serverID: "srv-c", sessionID: emptyCSessionID, windowID: UUID(), paneID: UUID())

        let instA = AgentWorkflowInstance(
            hostID: hostA,
            pluginID: "codex",
            processID: 201,
            processRuntimeID: "rt-a",
            workspacePane: paneA,
            paneID: "%1",
            conversationID: "conv-a",
            displayName: "Dev · Agent A",
            workingDirectory: "/Users/alice/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let instB = AgentWorkflowInstance(
            hostID: hostB,
            pluginID: "codex",
            processID: 202,
            processRuntimeID: "rt-b",
            workspacePane: paneB,
            paneID: "%2",
            conversationID: "conv-b",
            displayName: "Dev · Agent B",
            workingDirectory: "/Users/bob/repo",
            capabilities: .init(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )

        let sessionA = AgentWorkflowLaunchCatalog.Session(
            name: "Dev",
            identity: paneA,
            directory: "/Users/alice/repo"
        )
        let sessionB = AgentWorkflowLaunchCatalog.Session(
            name: "Dev",
            identity: paneB,
            directory: "/Users/bob/repo"
        )
        let emptySharedA = AgentWorkflowLaunchCatalog.Session(
            name: "Shared",
            identity: emptySharedAPane,
            directory: "/work/shared"
        )
        let emptySharedB = AgentWorkflowLaunchCatalog.Session(
            name: "Shared",
            identity: emptySharedBPane,
            directory: "/work/shared"
        )
        let emptyCNoHome = AgentWorkflowLaunchCatalog.Session(
            name: "NoHome",
            identity: emptyCPane,
            directory: "/Users/alice/remote-c"
        )

        let roomCatalog = AgentWorkflowRoomCatalog(
            roomID: projectID,
            instances: [instA, instB],
            hosts: [
                .init(
                    hostID: hostA,
                    hostName: "Mac A",
                    homeDirectory: "/Users/alice",
                    isConnected: true,
                    isAuthorized: true,
                    launchCatalog: .init(engines: [], sessions: [sessionA, emptySharedA])
                ),
                .init(
                    hostID: hostB,
                    hostName: "Mac B",
                    homeDirectory: "/Users/bob",
                    isConnected: true,
                    isAuthorized: true,
                    launchCatalog: .init(engines: [], sessions: [sessionB, emptySharedB])
                ),
                .init(
                    hostID: hostC,
                    hostName: "Mac C",
                    homeDirectory: nil,
                    isConnected: true,
                    isAuthorized: true,
                    launchCatalog: .init(engines: [], sessions: [emptyCNoHome])
                ),
            ]
        )

        let groups = AgentWorkflowRoomGroup.buildGroups(
            instances: [instA, instB],
            sessions: [sessionA, sessionB, emptySharedA, emptySharedB, emptyCNoHome],
            occupancy: .known([]),
            homeDirectory: "/Users/alice",
            includeEmptySessions: true
        )
        let roomA = try #require(groups.first { $0.sessionReference?.sessionID == paneA.sessionID })
        let roomB = try #require(groups.first { $0.sessionReference?.sessionID == paneB.sessionID })
        let roomSharedA = try #require(groups.first { $0.sessionReference?.sessionID == emptySharedASessionID })
        let roomSharedB = try #require(groups.first { $0.sessionReference?.sessionID == emptySharedBSessionID })
        let roomC = try #require(groups.first { $0.sessionReference?.sessionID == emptyCSessionID })

        // Multi-Host Project shows Host names and resolves each Room's own Host homeDirectory.
        let showMulti = AgentWorkflowStartView.showsHostNamesInRoomMenu(
            rooms: groups,
            coordinatorHostID: hostA,
            roomCatalog: roomCatalog
        )
        #expect(showMulti)

        let titleA = AgentWorkflowStartView.roomSelectionTitle(
            for: roomA,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            roomCatalog: roomCatalog
        )
        let titleB = AgentWorkflowStartView.roomSelectionTitle(
            for: roomB,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            roomCatalog: roomCatalog
        )
        #expect(titleA == "Mac A · Dev")
        #expect(titleB == "Mac B · Dev")

        let homeA = AgentWorkflowStartView.homeDirectory(
            for: roomA,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            roomCatalog: roomCatalog
        )
        let homeB = AgentWorkflowStartView.homeDirectory(
            for: roomB,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            roomCatalog: roomCatalog
        )
        let homeC = AgentWorkflowStartView.homeDirectory(
            for: roomC,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            roomCatalog: roomCatalog
        )
        #expect(homeA == "/Users/alice")
        #expect(homeB == "/Users/bob")
        #expect(homeC == nil)

        let labelA = AgentWorkflowStartView.roomMenuLabel(
            for: roomA,
            title: titleA,
            homeDirectory: homeA,
            occupancyIsKnown: true
        )
        let labelB = AgentWorkflowStartView.roomMenuLabel(
            for: roomB,
            title: titleB,
            homeDirectory: homeB,
            occupancyIsKnown: true
        )
        #expect(labelA == "Mac A · Dev · ~/repo (1 ready)")
        #expect(labelB == "Mac B · Dev · ~/repo (1 ready)")
        #expect(labelA != labelB)

        // Identical empty Room name, directory, and ready count on two Macs remain distinct.
        let sharedTitleA = AgentWorkflowStartView.roomSelectionTitle(
            for: roomSharedA,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            roomCatalog: roomCatalog
        )
        let sharedTitleB = AgentWorkflowStartView.roomSelectionTitle(
            for: roomSharedB,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            roomCatalog: roomCatalog
        )
        let sharedLabelA = AgentWorkflowStartView.roomMenuLabel(
            for: roomSharedA,
            title: sharedTitleA,
            homeDirectory: homeA,
            occupancyIsKnown: true
        )
        let sharedLabelB = AgentWorkflowStartView.roomMenuLabel(
            for: roomSharedB,
            title: sharedTitleB,
            homeDirectory: homeB,
            occupancyIsKnown: true
        )
        #expect(sharedLabelA == "Mac A · Shared · /work/shared (0 ready)")
        #expect(sharedLabelB == "Mac B · Shared · /work/shared (0 ready)")

        // Remote Host without homeDirectory never abbreviates using Coordinator A's homeDirectory.
        let titleC = AgentWorkflowStartView.roomSelectionTitle(
            for: roomC,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            roomCatalog: roomCatalog
        )
        let labelC = AgentWorkflowStartView.roomMenuLabel(
            for: roomC,
            title: titleC,
            homeDirectory: homeC,
            occupancyIsKnown: true
        )
        #expect(labelC == "Mac C · NoHome · /Users/alice/remote-c (0 ready)")

        // Preserved single-Host path: omits Host prefix and keeps Coordinator's homeDirectory.
        let showSingle = AgentWorkflowStartView.showsHostNamesInRoomMenu(
            rooms: [roomA],
            coordinatorHostID: hostA,
            roomCatalog: nil
        )
        #expect(!showSingle)
        let singleTitle = AgentWorkflowStartView.roomSelectionTitle(
            for: roomA,
            includeHostName: showSingle,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            roomCatalog: nil
        )
        let singleHome = AgentWorkflowStartView.homeDirectory(
            for: roomA,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            roomCatalog: nil
        )
        let singleLabel = AgentWorkflowStartView.roomMenuLabel(
            for: roomA,
            title: singleTitle,
            homeDirectory: singleHome,
            occupancyIsKnown: true
        )
        #expect(singleTitle == "Dev")
        #expect(singleHome == "/Users/alice")
        #expect(singleLabel == "Dev · ~/repo (1 ready)")
    }

    #if os(macOS)
        private func axAttribute(_ name: String, from node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }

        private func axElement(_ id: String, in root: Any, attributeName: String = "accessibilityIdentifier") -> NSObject? {
            var visited = Set<ObjectIdentifier>()
            func search(_ current: Any) -> NSObject? {
                guard let object = current as? NSObject else { return nil }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if axAttribute(attributeName, from: object) as? String == id {
                    return object
                }
                if let window = object as? NSWindow {
                    if let contentView = window.contentView, let found = search(contentView) {
                        return found
                    }
                    for sheet in window.sheets {
                        if let found = search(sheet) {
                            return found
                        }
                    }
                }
                for child in axAttribute("accessibilityChildren", from: object) as? [Any] ?? [] {
                    if let found = search(child) {
                        return found
                    }
                }
                if let view = object as? NSView {
                    for child in view.subviews {
                        if let found = search(child) {
                            return found
                        }
                    }
                }
                return nil
            }
            return search(root)
        }

        private func axContainsText(_ needle: String, in root: Any) -> Bool {
            var visited = Set<ObjectIdentifier>()
            func search(_ current: Any) -> Bool {
                guard let object = current as? NSObject else { return false }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return false }
                for attr in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                    if let value = axAttribute(attr, from: object) as? String, value.localizedCaseInsensitiveContains(needle) {
                        return true
                    }
                }
                if let window = object as? NSWindow {
                    if let contentView = window.contentView, search(contentView) {
                        return true
                    }
                    for sheet in window.sheets where search(sheet) {
                        return true
                    }
                }
                for child in axAttribute("accessibilityChildren", from: object) as? [Any] ?? [] where search(child) {
                    return true
                }
                if let view = object as? NSView {
                    for child in view.subviews where search(child) {
                        return true
                    }
                }
                return false
            }
            return search(root)
        }

        private func axIsEnabled(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func axPress(_ object: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
            return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
        }

        private func axWait(_ message: String, _ condition: () -> Bool) async throws {
            for _ in 0..<150 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), "\(message)")
        }

        private func editableTextField(placeholder: String, in window: NSWindow) -> NSTextField? {
            func search(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable, field.placeholderString == placeholder {
                    return field
                }
                for subview in view.subviews {
                    if let found = search(subview) {
                        return found
                    }
                }
                return nil
            }
            for sheet in window.sheets {
                if let content = sheet.contentView, let found = search(content) {
                    return found
                }
            }
            if let content = window.contentView, let found = search(content) {
                return found
            }
            return nil
        }

        @Test("AC2: Editor is Room-agnostic; StartView requires Room for custom configs, auto-resolves prebound Agent Room, blocks ungrouped prebound Agent, and inherits Room on Run again")
        func editorIsRoomAgnosticAndStartViewEnforcesUnifiedRoomSelection() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let roomA = UUID()
            let roomB = UUID()
            let devRole = UUID()
            let revRole = UUID()

            let instA1 = makeInstance(hostID: hostID, serverID: "s1", pid: 1, roomName: "ctrlx", tabName: "main dev", directory: "/Users/alice/ctrlx")
            let instA2 = makeInstance(hostID: hostID, serverID: "s1", pid: 2, roomName: "ctrlx", tabName: "main review", directory: "/Users/alice/ctrlx")
            let instB1 = makeInstance(hostID: hostID, serverID: "s1", pid: 3, roomName: "hearlo", tabName: "dev", directory: "/Users/alice/hearlo")
            let ungrouped = makeInstance(hostID: hostID, serverID: "s1", pid: 4, roomName: "scratch", tabName: "solo", directory: "/Users/alice/scratch")

            let n1 = AgentWorkflowNode(name: "Implement", agentInstanceID: devRole, input: .init(text: "Build"))
            let n2 = AgentWorkflowNode(name: "Review", agentInstanceID: revRole, input: .init(text: "Review"))
            var customDef = AgentWorkflowDefinition(
                name: "Custom Review",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                initialInput: .init(text: "Ship"),
                participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
            )
            customDef.usesRoles = true

            let roomStore = AgentWorkflowUITestHelpers.makeRoomStore(
                hostID: hostID,
                roomID: roomA,
                name: "CtrlX",
                instances: [instA1, instA2],
                extraRooms: [
                    WorkspaceRoom(id: roomB, name: "Hearlo", members: [.init(hostID: hostID, paneID: instB1.workspacePane.paneID)]),
                ]
            )

            var pastRun = AgentWorkflowRun(
                definition: customDef,
                instances: [instA1, instA2],
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                roomID: roomA,
                roomName: "CtrlX"
            )
            pastRun.status = .completed
            var startedRoomIDs: [UUID?] = []

            let endpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition:
                    response.definition = customDef
                case .catalog:
                    response.instances = .init(items: [instA1, instA2, instB1, ungrouped], nextOffset: nil)
                case let .roomCatalog(requestedRoomID):
                    let list = requestedRoomID == roomA ? [instA1, instA2] : [instB1]
                    response.roomCatalog = .init(roomID: requestedRoomID, instances: list, hosts: [])
                case .runs:
                    response.runs = .init(items: [.init(pastRun)], nextOffset: nil)
                case .run:
                    response.run = .init(pastRun, currentInstances: [instA1, instA2])
                case .runDefinition:
                    response.definition = customDef
                case let .start(_, _, reqID, expires, _, _, _, _, _, _, _, _, startRoomID):
                    startedRoomIDs.append(startRoomID)
                    let run = AgentWorkflowRun(
                        id: reqID,
                        definition: customDef,
                        instances: [instA1, instA2],
                        createdAt: Date(),
                        authorizationExpiresAt: expires,
                        roomID: startRoomID,
                        roomName: "CtrlX"
                    )
                    response.run = .init(run, currentInstances: [instA1, instA2])
                default:
                    break
                }
                return response
            }

            // 1. Editor is Room-agnostic (no workflow-room-picker).
            let editorWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            editorWindow.isReleasedWhenClosed = false
            editorWindow.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpoint,
                definition: customDef,
                isNew: false,
                createAgent: nil,
                initialInstances: [instA1, instA2]
            ).environment(roomStore))
            editorWindow.orderBack(nil)
            defer { editorWindow.close() }
            try await axWait("Editor Save button appears") { axElement("workflow-editor-save", in: editorWindow) != nil }
            #expect(axElement("workflow-room-picker", in: editorWindow) == nil)

            // 2. StartView with 2 Rooms and no prebound/default Room requires choosing a Room (blocks Start).
            let ambiguousWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            ambiguousWindow.isReleasedWhenClosed = false
            ambiguousWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: customDef.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(roomStore))
            ambiguousWindow.orderBack(nil)
            defer { ambiguousWindow.close() }
            try await axWait("Room section appears on custom StartView") {
                axElement("workflow-start-room", in: ambiguousWindow) != nil
                    && axElement("workflow-start-confirm", in: ambiguousWindow) != nil
            }
            #expect(!axIsEnabled(try #require(axElement("workflow-start-confirm", in: ambiguousWindow))))

            // 3. Ungrouped preboundAgent shows blocking notice and disables Start.
            let ungroupedWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            ungroupedWindow.isReleasedWhenClosed = false
            ungroupedWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: customDef.id,
                preboundAgent: ungrouped.target,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(roomStore))
            ungroupedWindow.orderBack(nil)
            defer { ungroupedWindow.close() }
            try await axWait("Ungrouped prebound notice appears") {
                axElement("workflow-start-prebound-ungrouped", in: ungroupedWindow) != nil
            }
            #expect(!axIsEnabled(try #require(axElement("workflow-start-confirm", in: ungroupedWindow))))

            // 4. Grouped preboundAgent (main dev in CtrlX) auto-selects CtrlX, auto-matches main review, and starts with startRoomID == roomA!
            let preboundWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            preboundWindow.isReleasedWhenClosed = false
            preboundWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: customDef.id,
                preboundAgent: instA1.target,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(roomStore))
            preboundWindow.orderBack(nil)
            defer { preboundWindow.close() }
            try await axWait("Prebound grouped Agent auto-selects Room and enables Start") {
                axElement("workflow-start-confirm", in: preboundWindow).map(axIsEnabled) == true
            }
            _ = try axPress(#require(axElement("workflow-start-confirm", in: preboundWindow)))
            try await axWait("Start submitted with Room A") { startedRoomIDs.count == 1 }
            #expect(startedRoomIDs.first == roomA)

            // 5. Run again (`sourceRunID`) inherits `pastRun.roomID` (roomA) even when 2 Rooms exist!
            var boundDef = customDef
            boundDef.bind(instA1.target, to: devRole)
            boundDef.bind(instA2.target, to: revRole)
            customDef = boundDef
            let rerunWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 700, height: 960), styleMask: .titled, backing: .buffered, defer: false)
            rerunWindow.isReleasedWhenClosed = false
            rerunWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint,
                hostID: hostID,
                definitionID: customDef.id,
                sourceRunID: pastRun.id,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(roomStore))
            rerunWindow.orderBack(nil)
            defer { rerunWindow.close() }
            try await axWait("Run again inherits Room A and enables Start") {
                axElement("workflow-start-confirm", in: rerunWindow).map(axIsEnabled) == true
            }
            _ = try axPress(#require(axElement("workflow-start-confirm", in: rerunWindow)))
            try await axWait("Rerun submitted with inherited Room A") { startedRoomIDs.count == 2 }
            #expect(startedRoomIDs.last == roomA)
        }

        @Test("AC2: Global Workflows view shows Room filter & Run badges and RunView falls back to saved roomName when Room was deleted")
        func globalWorkflowsAndRunViewDisplayRoomBadgeAndDeletedRoomFallback() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let activeRoomID = UUID()
            let deletedRoomID = UUID()
            let node = AgentWorkflowNode(name: "Work", content: .init(text: "Step"))
            let def = AgentWorkflowDefinition(name: "Shared Config", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id)

            var runActive = AgentWorkflowRun(
                definition: def,
                instances: [],
                createdAt: Date(),
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                roomID: activeRoomID,
                roomName: "CtrlX"
            )
            runActive.status = .completed
            var runDeletedRoom = AgentWorkflowRun(
                definition: def,
                instances: [],
                createdAt: Date().addingTimeInterval(-60),
                authorizationExpiresAt: Date().addingTimeInterval(3_600),
                roomID: deletedRoomID,
                roomName: "Archived Lab"
            )
            runDeletedRoom.status = .completed

            let roomStore = AgentWorkflowUITestHelpers.makeRoomStore(
                hostID: hostID,
                roomID: activeRoomID,
                name: "CtrlX"
            )
            let endpoint = AgentWorkflowEndpoint(id: "local", name: "This Mac", connected: { true }, supported: { true }) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definitions:
                    response.definitions = .init(items: [.init(def)], nextOffset: nil)
                case .runs:
                    response.runs = .init(items: [.init(runActive), .init(runDeletedRoom)], nextOffset: nil)
                case let .run(id):
                    response.run = .init(id == runDeletedRoom.id ? runDeletedRoom : runActive, currentInstances: [])
                case .runDefinition:
                    response.definition = def
                case .invocations:
                    response.invocations = .init(items: [], nextOffset: nil)
                default:
                    break
                }
                return response
            }

            // 1. AgentWorkflowsView exposes Room filter and shows both live and deleted Room badges.
            let nav = AgentWorkflowNavigation()
            nav.path = [.host("local")]
            let listWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 920, height: 760), styleMask: .titled, backing: .buffered, defer: false)
            listWindow.isReleasedWhenClosed = false
            listWindow.contentView = NSHostingView(rootView: AgentWorkflowsView(
                endpoints: { [endpoint] },
                openAgent: { _, _ in },
                navigation: nav,
                usesSplitView: true
            ).environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            listWindow.orderBack(nil)
            defer { listWindow.close() }
            try await axWait("Room filter and badges appear in Workflows list") {
                axElement("workflow-runs-room-filter", in: listWindow) != nil
                    && axContainsText("CtrlX", in: listWindow)
                    && axContainsText("Archived Lab", in: listWindow)
            }

            // 2. AgentWorkflowRunView for a Run whose Room was deleted displays saved `roomName` ("Archived Lab")!
            let runWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 820), styleMask: .titled, backing: .buffered, defer: false)
            runWindow.isReleasedWhenClosed = false
            runWindow.contentView = NSHostingView(rootView: NavigationStack {
                AgentWorkflowRunView(
                    endpoint: endpoint,
                    hostID: hostID,
                    runID: runDeletedRoom.id,
                    openAgent: { _ in },
                    navigation: AgentWorkflowNavigation()
                )
            }.environment(roomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            runWindow.orderBack(nil)
            defer { runWindow.close() }
            try await axWait("Deleted Room fallback snapshot displays in RunView") {
                axElement("workflow-run-room-badge", in: runWindow) != nil
                    && axContainsText("Archived Lab", in: runWindow)
            }
        }

        @Test("Round 1 #5/#8/#9/#11/#12: New Agent binds into selected Room, Prebind exposes Auto-create remaining, Quick-Fill enforces directory lock, Fork normalizes ~ lock and releases cleared anchor, and fast Room switch never drops Room B refresh")
        func round1StartViewNewAgentPrebindQuickFillForkAndFastRoomSwitch() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            @MainActor
            final class MenuInspector: NSObject {
                var titles: [String] = []
                let selectSubstring: String?
                var selected = false
                init(selectSubstring: String? = nil) {
                    self.selectSubstring = selectSubstring
                }
                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    let capturedTitles = menu.items.map(\.title)
                    let idx = selectSubstring.flatMap { needle in
                        menu.items.firstIndex(where: { $0.title.localizedCaseInsensitiveContains(needle) })
                    }
                    titles = capturedTitles
                    Task { @MainActor in
                        if let idx {
                            self.selected = true
                            menu.performActionForItem(at: idx)
                        }
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
            }

            func axPerform(_ selectorName: String, on object: NSObject) -> Bool {
                let selector = NSSelectorFromString(selectorName)
                guard object.responds(to: selector), let method = object.method(for: selector) else { return false }
                return unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
            }

            func axAllElements(in root: Any) -> [NSObject] {
                var visited = Set<ObjectIdentifier>()
                var result: [NSObject] = []
                func visit(_ current: Any) {
                    guard let object = current as? NSObject else { return }
                    guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                    result.append(object)
                    if let window = object as? NSWindow {
                        if let contentView = window.contentView { visit(contentView) }
                        for sheet in window.sheets { visit(sheet) }
                    }
                    for child in axAttribute("accessibilityChildren", from: object) as? [Any] ?? [] {
                        visit(child)
                    }
                    if let view = object as? NSView {
                        for child in view.subviews { visit(child) }
                    }
                }
                visit(root)
                return result
            }

            func inspectMenu(id: String, in window: NSWindow, currentValue: String? = nil, selecting needle: String? = nil) async throws -> [String] {
                window.contentView?.layoutSubtreeIfNeeded()
                window.layoutIfNeeded()
                let allNodes = axAllElements(in: window)
                let inspector = MenuInspector(selectSubstring: needle)
                NotificationCenter.default.addObserver(
                    inspector,
                    selector: #selector(MenuInspector.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(inspector) }
                // Pick exactly ONE interactive target so AppKit never queues two delayed popup timers.
                let target: NSObject? = {
                    if let currentValue {
                        if let exact = allNodes.first(where: {
                            axAttribute("accessibilityValue", from: $0) as? String == currentValue
                                && ((axAttribute("accessibilityRole", from: $0) as? String) == "AXPopUpButton"
                                    || $0.responds(to: NSSelectorFromString("accessibilityPerformShowMenu"))
                                    || $0.responds(to: NSSelectorFromString("accessibilityPerformPress")))
                        }) {
                            return exact
                        }
                    }
                    if let byID = axElement(id, in: window) {
                        let descendants = axAllElements(in: byID)
                        if let popUp = descendants.first(where: {
                            (axAttribute("accessibilityRole", from: $0) as? String) == "AXPopUpButton"
                                || $0 is NSPopUpButton
                        }) {
                            return popUp
                        }
                        return byID
                    }
                    return nil
                }()
                let button = try #require(target)
                let pressed = axPress(button)
                if !pressed {
                    _ = axPerform("accessibilityPerformShowMenu", on: button)
                }
                let diag = "target=\(type(of: button)) role=\(axAttribute("accessibilityRole", from: button) ?? "nil") val=\(axAttribute("accessibilityValue", from: button) ?? "nil") enabled=\(axIsEnabled(button)) pressed=\(pressed)"
                try await axWait("Menu \(id) opened (\(diag) titles=\(inspector.titles) selected=\(inspector.selected))") {
                    !inspector.titles.isEmpty && (needle == nil || inspector.selected)
                }
                // Give AppKit a brief tick to finish unwinding NSMenuTrackingSession before any back-to-back menu interaction.
                try await Task.sleep(for: .milliseconds(100))
                return inspector.titles
            }

            let hostID = UUID()
            let roomA = UUID()
            let roomB = UUID()
            let devRole = UUID()
            let revRole = UUID()

            let mainDev = makeInstance(hostID: hostID, serverID: "s1", pid: 10, roomName: "ctrlx", tabName: "main dev", directory: "/Users/alice/repo")
            let otherDirAgent = makeInstance(hostID: hostID, serverID: "s1", pid: 11, roomName: "ctrlx", tabName: "wt review", directory: "/Users/alice/repo/.worktrees/wt")
            let roomBAgent = makeInstance(hostID: hostID, serverID: "s1", pid: 12, roomName: "hearlo", tabName: "hearlo dev", directory: "/Users/alice/hearlo")
            let newCreatedPane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let newCreatedInstance = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 99,
                processRuntimeID: "rt-s1-99",
                workspacePane: newCreatedPane,
                paneID: "%99",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · fresh rev",
                workingDirectory: "/Users/alice/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole, input: .init(text: "Build"))
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole, input: .init(text: "Review"))
            var def = AgentWorkflowDefinition(
                name: "Two Role Flow",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                initialInput: .init(text: "Ship"),
                participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
            )
            def.usesRoles = true

            // --- Part 1 (#8 & #9): Prebind from mainDev exposes `Auto-create remaining` and locks Quick-Fill to ~/repo ---
            let roomStore1 = AgentWorkflowUITestHelpers.makeRoomStore(
                hostID: hostID,
                roomID: roomA,
                name: "CtrlX",
                instances: [mainDev, otherDirAgent]
            )
            let launchCatalog = AgentWorkflowLaunchCatalog(
                engines: [.init(id: "codex", name: "Codex", providers: [], supportsFork: true)],
                sessions: []
            )
            let endpoint1 = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = def
                case .catalog: response.instances = .init(items: [mainDev, otherDirAgent], nextOffset: nil)
                case .roomCatalog:
                    response.roomCatalog = .init(
                        roomID: roomA,
                        instances: [mainDev, otherDirAgent],
                        hosts: [.init(hostID: hostID, hostName: "This Mac", isConnected: true, isAuthorized: true, launchCatalog: launchCatalog)]
                    )
                case .launchCatalog: response.launchCatalog = launchCatalog
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                default: break
                }
                return response
            }
            let prebindWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            prebindWindow.isReleasedWhenClosed = false
            prebindWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint1,
                hostID: hostID,
                definitionID: def.id,
                initialActiveRuns: [],
                preboundAgent: mainDev.target,
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(roomStore1).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            prebindWindow.orderBack(nil)
            defer { prebindWindow.close() }

            // #8: Auto-create remaining button appears directly after prebind!
            try await axWait("#8: Auto-create remaining appears on prebind with missing Reviewer") {
                axElement("workflow-start-autocreate-remaining", in: prebindWindow) != nil
                    && axElement("workflow-start-room-picker", in: prebindWindow) != nil
            }
            // #9: Quick-Fill menu while locked to ~/repo excludes `.worktrees/wt`!
            let lockedTitles = try await inspectMenu(id: "workflow-start-room-picker", in: prebindWindow)
            #expect(lockedTitles.contains { $0.contains("repo") && !$0.contains(".worktrees/wt") })
            #expect(!lockedTitles.contains { $0.contains(".worktrees/wt") })

            // After Clear roles, directory lock is released and `.worktrees/wt` becomes available in Quick-Fill!
            let clearBtn = try #require(axElement("workflow-start-clear-roles", in: prebindWindow))
            _ = axPress(clearBtn)
            try await axWait("Clear roles leaves both roles needing an Agent") {
                axElement("workflow-role-needs-agent-\(devRole)", in: prebindWindow) != nil
            }
            let unlockedTitles = try await inspectMenu(id: "workflow-start-room-picker", in: prebindWindow)
            #expect(unlockedTitles.contains { $0.contains(".worktrees/wt") })
            prebindWindow.close()

            // --- Part 2 (#11): Fork picker normalizes raw `~/repo` lock against `/Users/alice/repo` ---
            let forkWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: .titled, backing: .buffered, defer: false)
            forkWindow.isReleasedWhenClosed = false
            forkWindow.contentView = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                endpoint: endpoint1,
                hostID: hostID,
                role: .init(agentInstanceID: revRole, name: "Reviewer"),
                initial: .init(pluginID: "codex", destination: .followBoundRole, mode: .fork),
                workflowWorkingDirectory: nil,
                roomID: roomA,
                availableForkRoles: [],
                availableForkAgents: [mainDev, otherDirAgent],
                lockedWorkingDirectoryByHostID: [hostID: "~/repo"],
                homeDirectoriesByHostID: [hostID: "/Users/alice"],
                followedWorkingDirectory: nil,
                onSave: { _ in }
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            forkWindow.orderBack(nil)
            defer { forkWindow.close() }
            try await axWait("#11: Fork source picker appears") {
                axElement("workflow-autocreate-fork-source", in: forkWindow) != nil
            }
            let forkTitles = try await inspectMenu(id: "workflow-autocreate-fork-source", in: forkWindow)
            #expect(forkTitles.contains { $0.contains("main dev") })
            #expect(!forkTitles.contains { $0.contains("wt review") })
            forkWindow.close()

            // --- Part 3 (#5): Manual `New Agent…` binds newly created ungrouped Agent into selected Room and auto-selects it ---
            let roomMembersBox = LockIsolated<[WorkspaceRoomMember]>([.init(hostID: hostID, paneID: mainDev.workspacePane.paneID)])
            let createdLiveBox = LockIsolated(false)
            let assignedMemberBox = LockIsolated<AssignWorkspaceRoomMemberRequest?>(nil)
            try await withDependencies {
                $0[RelayRoomsClient.self].list = { _ in
                    WorkspaceRoomsSnapshot(
                        accountID: "acct-test",
                        revision: 1,
                        rooms: [WorkspaceRoom(id: roomA, name: "CtrlX", revision: 1, members: roomMembersBox.value)]
                    )
                }
                $0[RelayRoomsClient.self].assignMember = { req, _ in
                    assignedMemberBox.setValue(req)
                    roomMembersBox.withValue { list in
                        let m = WorkspaceRoomMember(hostID: req.hostID, paneID: req.paneID)
                        if !list.contains(where: { $0.agentID == m.agentID }) {
                            list.append(m)
                        }
                    }
                    let room = WorkspaceRoom(id: roomA, name: "CtrlX", revision: 2, members: roomMembersBox.value)
                    let snap = WorkspaceRoomsSnapshot(accountID: "acct-test", revision: 2, rooms: [room])
                    return WorkspaceRoomsResponse(snapshot: snap, room: room)
                }
                $0.continuousClock = TestClock()
            } operation: {
                let liveRoomStore = WorkspaceRoomStore()
                liveRoomStore.configureSource(
                    .relayAccount(
                        accountID: "acct-test",
                        auth: RelayRoomsAuthContext(
                            server: "https://relay.test",
                            pairID: "pair-test",
                            role: "host",
                            expectedAccountID: "acct-test"
                        )
                    )
                )
                _ = await liveRoomStore.refresh(forceFresh: true)
                #expect(liveRoomStore.canMutate)

                let endpoint5 = AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    hostHomeDirectory: { "/Users/alice" }
                ) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definition: response.definition = def
                    case .catalog:
                        let all = createdLiveBox.value ? [mainDev, newCreatedInstance] : [mainDev]
                        response.instances = .init(items: all, nextOffset: nil)
                    case .roomCatalog:
                        let memberIDs = Set(roomMembersBox.value.map(\.agentID))
                        let all = createdLiveBox.value ? [mainDev, newCreatedInstance] : [mainDev]
                        response.roomCatalog = .init(
                            roomID: roomA,
                            instances: all.filter { memberIDs.contains($0.agentID) },
                            hosts: [.init(hostID: hostID, hostName: "This Mac", isConnected: true, isAuthorized: true)]
                        )
                    case .launchCatalog: response.launchCatalog = launchCatalog
                    case .runs: response.runs = .init(items: [], nextOffset: nil)
                    default: break
                    }
                    return response
                }
                let creationOptions = AgentWorkflowAgentCreation(
                    hostID: hostID,
                    sessions: [],
                    agents: [.init(id: "codex", name: "Codex")],
                    directorySource: .init(id: "fixture") { _ in throw CancellationError() }
                ) { _, _ in
                    createdLiveBox.setValue(true)
                    return AgentWorkflowCreatedAgent(
                        paneID: "%99",
                        scope: .init(hostID: hostID, serverID: "s1"),
                        pluginID: "codex"
                    )
                }

                let newAgentWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
                newAgentWindow.isReleasedWhenClosed = false
                newAgentWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                    endpoint: endpoint5,
                    hostID: hostID,
                    definitionID: def.id,
                    createAgent: { _ in creationOptions },
                    initialActiveRuns: [],
                    preboundAgent: mainDev.target,
                    navigation: AgentWorkflowNavigation(),
                    openAgent: { _ in }
                ).environment(liveRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                newAgentWindow.orderBack(nil)
                defer { newAgentWindow.close() }

                try await axWait("#5: Reviewer New Agent button appears") {
                    axElement("workflow-role-new-agent-\(revRole)", in: newAgentWindow) != nil
                }
                let newBtn = try #require(axElement("workflow-role-new-agent-\(revRole)", in: newAgentWindow))
                _ = axPress(newBtn)
                try await axWait("#5: New Agent sheet shows Start Codex") {
                    axContainsText("Start Codex", in: newAgentWindow)
                }
                let startCodex = try #require(axElement("Start Codex", in: newAgentWindow, attributeName: "accessibilityLabel"))
                _ = axPress(startCodex)

                try await axWait("#5: Created Agent is bound to Room A and automatically fills Reviewer") {
                    assignedMemberBox.value?.paneID == newCreatedPane.paneID
                        && assignedMemberBox.value?.targetRoomID == roomA
                        && axContainsText("fresh rev", in: newAgentWindow)
                        && axElement("workflow-role-needs-agent-\(revRole)", in: newAgentWindow) == nil
                        && axElement("workflow-start-confirm", in: newAgentWindow).map(axIsEnabled) == true
                }
            }

            // --- Part 4 (#12): Fast Room switch from Room A to Room B while Room A's refresh is suspended never drops Room B ---
            let roomStore12 = AgentWorkflowUITestHelpers.makeRoomStore(
                hostID: hostID,
                roomID: roomA,
                name: "CtrlX",
                instances: [mainDev],
                extraRooms: [
                    WorkspaceRoom(id: roomB, name: "Hearlo", members: [.init(hostID: hostID, paneID: roomBAgent.workspacePane.paneID)]),
                ]
            )
            let roomAGateHit = LockIsolated(false)
            let roomAContinuation = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let roomARequests = LockIsolated(0)
            let roomBRequests = LockIsolated(0)
            let endpoint12 = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = def
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case let .roomCatalog(requestedRoomID):
                    if requestedRoomID == roomA {
                        let count = roomARequests.withValue { v -> Int in v += 1; return v }
                        if count == 1 {
                            await withCheckedContinuation { cont in
                                roomAContinuation.setValue(cont)
                                roomAGateHit.setValue(true)
                            }
                        }
                        response.roomCatalog = .init(roomID: roomA, instances: [mainDev], hosts: [])
                    } else {
                        roomBRequests.withValue { $0 += 1 }
                        response.roomCatalog = .init(roomID: roomB, instances: [roomBAgent], hosts: [])
                    }
                default: break
                }
                return response
            }

            let switchWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            switchWindow.isReleasedWhenClosed = false
            switchWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: endpoint12,
                hostID: hostID,
                definitionID: def.id,
                initialActiveRuns: [],
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(roomStore12).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            switchWindow.orderBack(nil)
            defer {
                roomAContinuation.value?.resume()
                roomAContinuation.setValue(nil)
                switchWindow.close()
            }

            try await axWait("#12: Room picker appears and finishes initial load") {
                axElement("workflow-start-room", in: switchWindow) != nil
                    && axElement("workflow-start-room-required", in: switchWindow) != nil
            }
            // Select Room A -> suspends its refreshInstances() in-flight!
            _ = try await inspectMenu(id: "workflow-start-room", in: switchWindow, currentValue: "Choose a Room", selecting: "CtrlX")
            try await axWait("#12: Room A refresh is suspended in-flight") {
                roomAGateHit.value
            }
            // Immediately switch to Room B BEFORE Room A returns!
            _ = try await inspectMenu(id: "workflow-start-room", in: switchWindow, currentValue: "CtrlX", selecting: "Hearlo")
            try await axWait("#12: Room B refresh runs and loads Hearlo even while Room A is still suspended") {
                roomBRequests.value >= 1 && axContainsText("hearlo", in: switchWindow)
            }
            // Releasing stale Room A response must NOT overwrite Room B's instances!
            roomAContinuation.value?.resume()
            roomAContinuation.setValue(nil)
            try await Task.sleep(for: .milliseconds(80))
            #expect(axContainsText("hearlo", in: switchWindow))
            #expect(!axContainsText("main dev", in: switchWindow))
        }

        @Test("Round 2 #5/#4/#11/#12: Manual New Agent blocks missing/offline/deleted Room at launch, refuses stealing from another Room, freezes Room across switches, and Fork rejects conflicting live saved source while preserving offline draft")
        func round2ManualNewAgentGuardsAndForkSavedSourceValidation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let roomA = UUID()
            let roomB = UUID()
            let devRole = UUID()
            let revRole = UUID()

            let mainDev = makeInstance(hostID: hostID, serverID: "s1", pid: 20, roomName: "ctrlx", tabName: "main dev", directory: "/Users/alice/repo")
            let otherDirAgent = makeInstance(hostID: hostID, serverID: "s1", pid: 21, roomName: "ctrlx", tabName: "wt review", directory: "/Users/alice/repo/.worktrees/wt")
            let offlineTarget = makeInstance(hostID: hostID, serverID: "s1", pid: 22, roomName: "ctrlx", tabName: "offline src", directory: "/Users/alice/repo").target
            let createdPane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let createdInst = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 299,
                processRuntimeID: "rt-s1-299",
                workspacePane: createdPane,
                paneID: "%299",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · fresh rev",
                workingDirectory: "/Users/alice/repo",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole, input: .init(text: "Build"))
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole, input: .init(text: "Review"))
            var def = AgentWorkflowDefinition(
                name: "Two Role Flow",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                initialInput: .init(text: "Ship"),
                participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
            )
            def.usesRoles = true

            // --- Part A (#4/#5): Without a selected Room, New Agent button is hidden; and if Room goes offline/deleted AFTER opening sheet, Launch aborts with 0 launches ---
            let twoRoomStore = AgentWorkflowUITestHelpers.makeRoomStore(
                hostID: hostID,
                roomID: roomA,
                name: "CtrlX",
                instances: [mainDev],
                extraRooms: [WorkspaceRoom(id: roomB, name: "Hearlo", members: [])]
            )
            let dummyCreation = AgentWorkflowAgentCreation(
                hostID: hostID,
                sessions: [],
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: .init(id: "fixture") { _ in throw CancellationError() }
            ) { _, _ in
                AgentWorkflowCreatedAgent(paneID: "%99", scope: .init(hostID: hostID, serverID: "s1"), pluginID: "codex")
            }
            let baseEndpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .definition: response.definition = def
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                case .roomCatalog: response.roomCatalog = .init(roomID: roomA, instances: [mainDev], hosts: [])
                case .catalog: response.instances = .init(items: [mainDev], nextOffset: nil)
                default: break
                }
                return response
            }
            let noRoomWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            noRoomWindow.isReleasedWhenClosed = false
            noRoomWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                endpoint: baseEndpoint,
                hostID: hostID,
                definitionID: def.id,
                createAgent: { _ in dummyCreation },
                initialActiveRuns: [],
                navigation: AgentWorkflowNavigation(),
                openAgent: { _ in }
            ).environment(twoRoomStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            noRoomWindow.orderBack(nil)
            defer { noRoomWindow.close() }
            try await axWait("#4/#5: StartView without selected Room hides New Agent button") {
                axElement("workflow-start-room-required", in: noRoomWindow) != nil
            }
            #expect(axElement("workflow-role-new-agent-\(revRole)", in: noRoomWindow) == nil)
            noRoomWindow.close()

            // Mid-sheet Room deletion before Launch MUST abort with 0 launches!
            let roomExistsBox = LockIsolated(true)
            let launchCountBox = LockIsolated(0)
            try await withDependencies {
                $0[RelayRoomsClient.self].list = { _ in
                    WorkspaceRoomsSnapshot(
                        accountID: "acct-r2",
                        revision: roomExistsBox.value ? 1 : 2,
                        rooms: roomExistsBox.value
                            ? [WorkspaceRoom(id: roomA, name: "CtrlX", revision: 1, members: [.init(hostID: hostID, paneID: mainDev.workspacePane.paneID)])]
                            : []
                    )
                }
            } operation: {
                let relayStore = WorkspaceRoomStore()
                relayStore.configureSource(
                    .relayAccount(
                        accountID: "acct-r2",
                        auth: RelayRoomsAuthContext(server: "https://relay.test", pairID: "pair-r2", role: "host", expectedAccountID: "acct-r2")
                    )
                )
                _ = await relayStore.refresh(forceFresh: true)
                let trackedCreation = AgentWorkflowAgentCreation(
                    hostID: hostID,
                    sessions: [],
                    agents: [.init(id: "codex", name: "Codex")],
                    directorySource: .init(id: "fixture") { _ in throw CancellationError() }
                ) { _, _ in
                    launchCountBox.withValue { $0 += 1 }
                    return AgentWorkflowCreatedAgent(paneID: "%299", scope: .init(hostID: hostID, serverID: "s1"), pluginID: "codex")
                }
                let deletedWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
                deletedWindow.isReleasedWhenClosed = false
                deletedWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                    endpoint: baseEndpoint,
                    hostID: hostID,
                    definitionID: def.id,
                    createAgent: { _ in trackedCreation },
                    initialActiveRuns: [],
                    preboundAgent: mainDev.target,
                    navigation: AgentWorkflowNavigation(),
                    openAgent: { _ in }
                ).environment(relayStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                deletedWindow.orderBack(nil)
                defer { deletedWindow.close() }

                try await axWait("#4/#5: Reviewer New Agent button visible for online Room") {
                    axElement("workflow-role-new-agent-\(revRole)", in: deletedWindow) != nil
                }
                _ = try axPress(#require(axElement("workflow-role-new-agent-\(revRole)", in: deletedWindow)))
                try await axWait("#4/#5: New Agent sheet renders Start Codex") {
                    axContainsText("Start Codex", in: deletedWindow)
                }
                // Delete Room A BEFORE clicking Start Codex!
                roomExistsBox.setValue(false)
                _ = try axPress(#require(axElement("Start Codex", in: deletedWindow, attributeName: "accessibilityLabel")))
                try await axWait("#4/#5: Launch fails with deleted Room error and 0 launches") {
                    axContainsText("no longer exists", in: deletedWindow)
                }
                #expect(launchCountBox.value == 0)
            }

            // --- Part B (#5): Manual New Agent bind uses enforceCurrentSource: true and MUST NOT steal a member already claimed by Room B ---
            let createdLiveBox = LockIsolated(false)
            let capturedAssignRequest = LockIsolated<AssignWorkspaceRoomMemberRequest?>(nil)
            let roomBMembersBox = LockIsolated<[WorkspaceRoomMember]>([])
            try await withDependencies {
                $0[RelayRoomsClient.self].list = { _ in
                    WorkspaceRoomsSnapshot(
                        accountID: "acct-r2",
                        revision: roomBMembersBox.value.isEmpty ? 1 : 2,
                        rooms: [
                            WorkspaceRoom(id: roomA, name: "CtrlX", revision: 1, members: [.init(hostID: hostID, paneID: mainDev.workspacePane.paneID)]),
                            WorkspaceRoom(id: roomB, name: "Hearlo", revision: 1, members: roomBMembersBox.value),
                        ]
                    )
                }
                $0[RelayRoomsClient.self].assignMember = { request, _ in
                    capturedAssignRequest.setValue(request)
                    // Simulate another device claiming `createdPane` into Room B concurrently before our bind landed!
                    roomBMembersBox.setValue([.init(hostID: hostID, paneID: createdPane.paneID)])
                    if request.hasExpectedSourceRoom, request.expectedSourceRoomID == nil {
                        throw WorkspaceRoomError(code: .conflict, message: "This Agent's room assignment changed on another device.")
                    }
                    // If enforceCurrentSource were false, this would silently steal it into Room A.
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-r2", revision: 3, rooms: []))
                }
            } operation: {
                let relayStore = WorkspaceRoomStore()
                relayStore.configureSource(
                    .relayAccount(
                        accountID: "acct-r2",
                        auth: RelayRoomsAuthContext(server: "https://relay.test", pairID: "pair-r2", role: "host", expectedAccountID: "acct-r2")
                    )
                )
                _ = await relayStore.refresh(forceFresh: true)
                let endpointB = AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    hostHomeDirectory: { "/Users/alice" }
                ) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definition: response.definition = def
                    case .runs: response.runs = .init(items: [], nextOffset: nil)
                    case .catalog: response.instances = .init(items: createdLiveBox.value ? [mainDev, createdInst] : [mainDev], nextOffset: nil)
                    case .roomCatalog: response.roomCatalog = .init(roomID: roomA, instances: [mainDev], hosts: [])
                    default: break
                    }
                    return response
                }
                let creationB = AgentWorkflowAgentCreation(
                    hostID: hostID,
                    sessions: [],
                    agents: [.init(id: "codex", name: "Codex")],
                    directorySource: .init(id: "fixture") { _ in throw CancellationError() }
                ) { _, _ in
                    createdLiveBox.setValue(true)
                    return AgentWorkflowCreatedAgent(paneID: "%299", scope: .init(hostID: hostID, serverID: "s1"), pluginID: "codex")
                }
                let stealWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
                stealWindow.isReleasedWhenClosed = false
                stealWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                    endpoint: endpointB,
                    hostID: hostID,
                    definitionID: def.id,
                    createAgent: { _ in creationB },
                    initialActiveRuns: [],
                    preboundAgent: mainDev.target,
                    navigation: AgentWorkflowNavigation(),
                    openAgent: { _ in }
                ).environment(relayStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                stealWindow.orderBack(nil)
                defer { stealWindow.close() }

                try await axWait("#5: Reviewer New Agent button ready") {
                    axElement("workflow-role-new-agent-\(revRole)", in: stealWindow) != nil
                }
                _ = try axPress(#require(axElement("workflow-role-new-agent-\(revRole)", in: stealWindow)))
                try await axWait("#5: Sheet shows Start Codex") { axContainsText("Start Codex", in: stealWindow) }
                _ = try axPress(#require(axElement("Start Codex", in: stealWindow, attributeName: "accessibilityLabel")))

                try await axWait("#5: Conflict rejected with enforceCurrentSource=true and Room B retains member") {
                    capturedAssignRequest.value?.hasExpectedSourceRoom == true
                        && capturedAssignRequest.value?.expectedSourceRoomID == nil
                        && axContainsText("room assignment changed", in: stealWindow)
                        && axElement("workflow-start-awaiting-new-agent", in: stealWindow) == nil
                }
                #expect(relayStore.room(containing: createdInst.agentID)?.id == roomB)
            }

            // --- Part C (#11): Saved Fork source whose live Agent conflicts with locked directory disables Save; offline saved source preserves draft ---
            let launchCatalog = AgentWorkflowLaunchCatalog(
                engines: [.init(id: "codex", name: "Codex", providers: [], supportsFork: true)],
                sessions: []
            )
            let forkEndpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case .launchCatalog = request.operation {
                    response.launchCatalog = launchCatalog
                }
                return response
            }
            let conflictingForkWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: .titled, backing: .buffered, defer: false)
            conflictingForkWin.isReleasedWhenClosed = false
            conflictingForkWin.contentView = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                endpoint: forkEndpoint,
                hostID: hostID,
                role: .init(agentInstanceID: revRole, name: "Reviewer"),
                initial: .init(
                    pluginID: "codex",
                    destination: .followBoundRole,
                    mode: .fork,
                    forkSource: .agent(otherDirAgent.target)
                ),
                workflowWorkingDirectory: nil,
                roomID: roomA,
                availableForkRoles: [],
                availableForkAgents: [mainDev, otherDirAgent],
                lockedWorkingDirectoryByHostID: [hostID: "~/repo"],
                homeDirectoriesByHostID: [hostID: "/Users/alice"],
                followedWorkingDirectory: "/Users/alice/repo",
                onSave: { _ in }
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            conflictingForkWin.orderBack(nil)
            defer { conflictingForkWin.close() }
            try await axWait("#11: Conflicting live saved Fork source shows conflict caption and disables Save") {
                axElement("workflow-autocreate-fork-source-conflict", in: conflictingForkWin) != nil
                    && axElement("workflow-autocreate-save", in: conflictingForkWin).map { !axIsEnabled($0) } == true
            }
            conflictingForkWin.close()

            // Preserved path: offline saved Fork source (not in availableForkAgents) keeps draft readable & Save enabled!
            let offlineForkWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: .titled, backing: .buffered, defer: false)
            offlineForkWin.isReleasedWhenClosed = false
            offlineForkWin.contentView = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                endpoint: forkEndpoint,
                hostID: hostID,
                role: .init(agentInstanceID: revRole, name: "Reviewer"),
                initial: .init(
                    pluginID: "codex",
                    destination: .followBoundRole,
                    mode: .fork,
                    forkSource: .agent(offlineTarget)
                ),
                workflowWorkingDirectory: nil,
                roomID: roomA,
                availableForkRoles: [],
                availableForkAgents: [mainDev],
                lockedWorkingDirectoryByHostID: [hostID: "~/repo"],
                homeDirectoriesByHostID: [hostID: "/Users/alice"],
                followedWorkingDirectory: "/Users/alice/repo",
                onSave: { _ in }
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            offlineForkWin.orderBack(nil)
            defer { offlineForkWin.close() }
            try await axWait("#11 preserved: Offline saved Fork source keeps Save enabled with no conflict banner") {
                axElement("workflow-autocreate-save", in: offlineForkWin).map(axIsEnabled) == true
                    && axElement("workflow-autocreate-fork-source-conflict", in: offlineForkWin) == nil
            }
            offlineForkWin.close()

            // --- Part D (#5/#12): Switching Room during New Agent wait clears pending bind (never binds into Room B),
            // and a secondary reload failure after Room switch never overwrites Room B's catalog ---
            @MainActor
            final class RoomMenuPicker: NSObject {
                let targetTitle: String
                var selected = false
                init(_ title: String) { targetTitle = title }
                @objc
                func opened(_ notification: Notification) {
                    guard let menu = notification.object as? NSMenu else { return }
                    let idx = menu.items.firstIndex(where: { $0.title.localizedCaseInsensitiveContains(targetTitle) })
                    Task { @MainActor in
                        if let idx {
                            self.selected = true
                            menu.performActionForItem(at: idx)
                        }
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
            }

            func selectRoomPicker(_ needle: String, currentValue: String, in window: NSWindow) async throws {
                window.contentView?.layoutSubtreeIfNeeded()
                window.layoutIfNeeded()
                let picker = RoomMenuPicker(needle)
                NotificationCenter.default.addObserver(
                    picker,
                    selector: #selector(RoomMenuPicker.opened(_:)),
                    name: NSMenu.didBeginTrackingNotification,
                    object: nil
                )
                defer { NotificationCenter.default.removeObserver(picker) }
                let target = try #require(axElement(currentValue, in: window, attributeName: "accessibilityValue"))
                _ = axPress(target)
                try await axWait("#5/#12: Selected Room '\(needle)'") { picker.selected }
                try await Task.sleep(for: .milliseconds(100))
            }

            let roomBAgent = makeInstance(hostID: hostID, serverID: "s1", pid: 23, roomName: "hearlo", tabName: "hearlo dev", directory: "/Users/alice/hearlo")
            let switchAssignedRooms = LockIsolated<[UUID?]>([])
            let exposeCreatedBox = LockIsolated(false)
            let reloadGateHit = LockIsolated(false)
            let reloadContinuation = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
            let roomAReloadCount = LockIsolated(0)
            try await withDependencies {
                $0[RelayRoomsClient.self].list = { _ in
                    WorkspaceRoomsSnapshot(
                        accountID: "acct-r2d",
                        revision: 1,
                        rooms: [
                            WorkspaceRoom(id: roomA, name: "CtrlX", revision: 1, members: [.init(hostID: hostID, paneID: mainDev.workspacePane.paneID)]),
                            WorkspaceRoom(id: roomB, name: "Hearlo", revision: 1, members: [.init(hostID: hostID, paneID: roomBAgent.workspacePane.paneID)]),
                        ]
                    )
                }
                $0[RelayRoomsClient.self].assignMember = { request, _ in
                    switchAssignedRooms.withValue { $0.append(request.targetRoomID) }
                    let snap = WorkspaceRoomsSnapshot(
                        accountID: "acct-r2d",
                        revision: 2,
                        rooms: [
                            WorkspaceRoom(id: roomA, name: "CtrlX", revision: 2, members: [
                                .init(hostID: hostID, paneID: mainDev.workspacePane.paneID),
                                .init(hostID: hostID, paneID: createdPane.paneID),
                            ]),
                            WorkspaceRoom(id: roomB, name: "Hearlo", revision: 1, members: [.init(hostID: hostID, paneID: roomBAgent.workspacePane.paneID)]),
                        ]
                    )
                    return WorkspaceRoomsResponse(snapshot: snap)
                }
            } operation: {
                let relayStore = WorkspaceRoomStore()
                relayStore.configureSource(
                    .relayAccount(
                        accountID: "acct-r2d",
                        auth: RelayRoomsAuthContext(server: "https://relay.test", pairID: "pair-r2d", role: "host", expectedAccountID: "acct-r2d")
                    )
                )
                _ = await relayStore.refresh(forceFresh: true)

                // Sub-case D1: Unrecognized New Agent in Room A + immediate switch to Room B -> cleared and never bound to Room B!
                let roomBLoadedD1 = LockIsolated(false)
                let endpointD1 = AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    hostHomeDirectory: { "/Users/alice" }
                ) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definition: response.definition = def
                    case .runs: response.runs = .init(items: [], nextOffset: nil)
                    case .catalog: response.instances = .init(items: exposeCreatedBox.value ? [mainDev, createdInst] : [mainDev], nextOffset: nil)
                    case let .roomCatalog(requestedRoomID):
                        if requestedRoomID == roomB {
                            roomBLoadedD1.setValue(true)
                        }
                        response.roomCatalog = requestedRoomID == roomA
                            ? .init(roomID: roomA, instances: [mainDev], hosts: [])
                            : .init(roomID: roomB, instances: [roomBAgent], hosts: [])
                    default: break
                    }
                    return response
                }
                let creationD1 = AgentWorkflowAgentCreation(
                    hostID: hostID,
                    sessions: [],
                    agents: [.init(id: "codex", name: "Codex")],
                    directorySource: .init(id: "fixture") { _ in throw CancellationError() }
                ) { _, _ in
                    AgentWorkflowCreatedAgent(paneID: "%299", scope: .init(hostID: hostID, serverID: "s1"), pluginID: "codex")
                }
                let switchCreateWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
                switchCreateWindow.isReleasedWhenClosed = false
                switchCreateWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                    endpoint: endpointD1,
                    hostID: hostID,
                    definitionID: def.id,
                    createAgent: { _ in creationD1 },
                    initialActiveRuns: [],
                    preboundAgent: mainDev.target,
                    navigation: AgentWorkflowNavigation(),
                    openAgent: { _ in }
                ).environment(relayStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                switchCreateWindow.orderBack(nil)
                defer { switchCreateWindow.close() }

                try await axWait("#5/#12 D1: Reviewer New Agent button appears") {
                    axElement("workflow-role-new-agent-\(revRole)", in: switchCreateWindow) != nil
                }
                _ = try axPress(#require(axElement("workflow-role-new-agent-\(revRole)", in: switchCreateWindow)))
                try await axWait("#5/#12 D1: Sheet shows Start Codex") { axContainsText("Start Codex", in: switchCreateWindow) }
                _ = try axPress(#require(axElement("Start Codex", in: switchCreateWindow, attributeName: "accessibilityLabel")))
                try await axWait("#5/#12 D1: Awaiting new Agent banner appears") {
                    axElement("workflow-start-awaiting-new-agent", in: switchCreateWindow) != nil
                }
                // Switch to Room B before the new Agent appears in host catalog, then make it appear!
                try await selectRoomPicker("Hearlo", currentValue: "CtrlX", in: switchCreateWindow)
                exposeCreatedBox.setValue(true)
                try await axWait("#5/#12 D1: Room B loads and awaiting state is cleared without binding into Room B") {
                    axElement("workflow-start-awaiting-new-agent", in: switchCreateWindow) == nil
                        && roomBLoadedD1.value
                        && axElement("workflow-role-agent-\(devRole)", in: switchCreateWindow) != nil
                }
                try await Task.sleep(for: .milliseconds(100))
                #expect(!switchAssignedRooms.value.contains(roomB))
                _ = try axPress(#require(axElement("workflow-role-agent-\(devRole)", in: switchCreateWindow)))
                try await axWait("#5/#12 D1: Room B picker shows hearlo dev and not Room A's newly created Agent") {
                    axContainsText("hearlo dev", in: switchCreateWindow)
                }
                #expect(!axContainsText("fresh rev", in: switchCreateWindow))
                #expect(!switchAssignedRooms.value.contains(roomB))
                switchCreateWindow.close()

                // Sub-case D2: Secondary fetchCatalogInstances(forRoomID: roomA) suspends then FAILS after user switches to Room B ->
                // stale Room A data MUST NOT overwrite Room B!
                let roomBLoadedD2 = LockIsolated(false)
                let endpointD2 = AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    hostHomeDirectory: { "/Users/alice" }
                ) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definition: response.definition = def
                    case .runs: response.runs = .init(items: [], nextOffset: nil)
                    case .catalog: response.instances = .init(items: [mainDev, createdInst], nextOffset: nil)
                    case let .roomCatalog(requestedRoomID):
                        if requestedRoomID == roomA {
                            let callNum = roomAReloadCount.withValue { v -> Int in v += 1; return v }
                            if callNum >= 3 {
                                await withCheckedContinuation { cont in
                                    reloadContinuation.setValue(cont)
                                    reloadGateHit.setValue(true)
                                }
                                throw AgentWorkflowError("Transient Room A reload error")
                            }
                            response.roomCatalog = .init(roomID: roomA, instances: [mainDev], hosts: [])
                        } else {
                            roomBLoadedD2.setValue(true)
                            response.roomCatalog = .init(roomID: roomB, instances: [roomBAgent], hosts: [])
                        }
                    default: break
                    }
                    return response
                }
                let reloadFailWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
                reloadFailWindow.isReleasedWhenClosed = false
                reloadFailWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                    endpoint: endpointD2,
                    hostID: hostID,
                    definitionID: def.id,
                    createAgent: { _ in creationD1 },
                    initialActiveRuns: [],
                    preboundAgent: mainDev.target,
                    navigation: AgentWorkflowNavigation(),
                    openAgent: { _ in }
                ).environment(relayStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                reloadFailWindow.orderBack(nil)
                defer {
                    reloadContinuation.value?.resume()
                    reloadContinuation.setValue(nil)
                    reloadFailWindow.close()
                }
                try await axWait("#5/#12 D2: Reviewer New Agent button appears") {
                    axElement("workflow-role-new-agent-\(revRole)", in: reloadFailWindow) != nil
                }
                _ = try axPress(#require(axElement("workflow-role-new-agent-\(revRole)", in: reloadFailWindow)))
                try await axWait("#5/#12 D2: Sheet shows Start Codex") { axContainsText("Start Codex", in: reloadFailWindow) }
                _ = try axPress(#require(axElement("Start Codex", in: reloadFailWindow, attributeName: "accessibilityLabel")))
                try await axWait("#5/#12 D2: Secondary Room A reload suspended in-flight") { reloadGateHit.value }
                try await selectRoomPicker("Hearlo", currentValue: "CtrlX", in: reloadFailWindow)
                try await axWait("#5/#12 D2: Room B loaded before stale Room A reload throws") {
                    roomBLoadedD2.value && axElement("workflow-role-agent-\(devRole)", in: reloadFailWindow) != nil
                }
                // Release suspended secondary Room A reload so it throws -> Room B MUST remain intact!
                reloadContinuation.value?.resume()
                reloadContinuation.setValue(nil)
                try await Task.sleep(for: .milliseconds(100))
                _ = try axPress(#require(axElement("workflow-role-agent-\(devRole)", in: reloadFailWindow)))
                try await axWait("#5/#12 D2: Room B picker still shows hearlo dev after stale Room A reload failed") {
                    axContainsText("hearlo dev", in: reloadFailWindow)
                }
                #expect(!axContainsText("main dev", in: reloadFailWindow))
            }
        }

        @Test("Round 3 #5/#9/#11: Manual New Agent enforces directory lock before launch and on recognition in StartView and Editor, and Fork rejects conflicting online .role source while preserving offline .role draft")
        func round3NewAgentDirectoryLockAndForkRoleSourceValidation() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))

            let hostID = UUID()
            let roomA = UUID()
            let devRole = UUID()
            let revRole = UUID()

            let mainDev = makeInstance(hostID: hostID, serverID: "s1", pid: 30, roomName: "ctrlx", tabName: "main dev", directory: "/Users/alice/repo")
            let driftedPane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let driftedCreatedInst = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 399,
                processRuntimeID: "rt-s1-399",
                workspacePane: driftedPane,
                paneID: "%399",
                conversationID: UUID().uuidString,
                displayName: "ctrlx · drifted rev",
                workingDirectory: "/Users/alice/other",
                capabilities: .init(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )

            let n1 = AgentWorkflowNode(name: "Dev", agentInstanceID: devRole, input: .init(text: "Build"))
            let n2 = AgentWorkflowNode(name: "Rev", agentInstanceID: revRole, input: .init(text: "Review"))
            var def = AgentWorkflowDefinition(
                name: "Locked Dir Flow",
                hostID: hostID,
                nodes: [n1, n2],
                edges: [.init(source: n1.id, target: n2.id)],
                entryNodeID: n1.id,
                initialInput: .init(text: "Ship"),
                participants: [.init(agentInstanceID: devRole, name: "Developer"), .init(agentInstanceID: revRole, name: "Reviewer")]
            )
            def.usesRoles = true
            def.bind(mainDev.target, to: devRole)

            // --- Part A & B (#5/#9): StartView pre-launch directory lock + post-create drifted recognition lock ---
            let launchCountStart = LockIsolated(0)
            let exposeDriftedStart = LockIsolated(false)
            let assignedStartBox = LockIsolated<AssignWorkspaceRoomMemberRequest?>(nil)
            try await withDependencies {
                $0[RelayRoomsClient.self].list = { _ in
                    WorkspaceRoomsSnapshot(
                        accountID: "acct-r3",
                        revision: 1,
                        rooms: [WorkspaceRoom(id: roomA, name: "CtrlX", revision: 1, members: [.init(hostID: hostID, paneID: mainDev.workspacePane.paneID)])]
                    )
                }
                $0[RelayRoomsClient.self].assignMember = { req, _ in
                    assignedStartBox.setValue(req)
                    return WorkspaceRoomsResponse(snapshot: WorkspaceRoomsSnapshot(accountID: "acct-r3", revision: 2, rooms: []))
                }
            } operation: {
                let relayStore = WorkspaceRoomStore()
                relayStore.configureSource(
                    .relayAccount(
                        accountID: "acct-r3",
                        auth: RelayRoomsAuthContext(server: "https://relay.test", pairID: "pair-r3", role: "host", expectedAccountID: "acct-r3")
                    )
                )
                _ = await relayStore.refresh(forceFresh: true)
                let endpointStart = AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    hostHomeDirectory: { "/Users/alice" }
                ) { request in
                    var response = AgentWorkflowResponse(hostID: hostID)
                    switch request.operation {
                    case .definition: response.definition = def
                    case .runs: response.runs = .init(items: [], nextOffset: nil)
                    case .catalog:
                        response.instances = .init(items: exposeDriftedStart.value ? [mainDev, driftedCreatedInst] : [mainDev], nextOffset: nil)
                    case .roomCatalog:
                        response.roomCatalog = .init(roomID: roomA, instances: [mainDev], hosts: [])
                    default: break
                    }
                    return response
                }
                let creationStart = AgentWorkflowAgentCreation(
                    hostID: hostID,
                    sessions: [],
                    agents: [.init(id: "codex", name: "Codex")],
                    directorySource: .init(id: "fixture") { _ in throw CancellationError() }
                ) { _, _ in
                    launchCountStart.withValue { $0 += 1 }
                    exposeDriftedStart.setValue(true)
                    return AgentWorkflowCreatedAgent(paneID: "%399", scope: .init(hostID: hostID, serverID: "s1"), pluginID: "codex")
                }
                let startWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
                startWindow.isReleasedWhenClosed = false
                startWindow.contentView = NSHostingView(rootView: AgentWorkflowStartView(
                    endpoint: endpointStart,
                    hostID: hostID,
                    definitionID: def.id,
                    createAgent: { _ in creationStart },
                    initialActiveRuns: [],
                    preboundAgent: mainDev.target,
                    navigation: AgentWorkflowNavigation(),
                    openAgent: { _ in }
                ).environment(relayStore).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
                startWindow.orderBack(nil)
                defer { startWindow.close() }

                try await axWait("#5/#9 StartView: Reviewer New Agent button and bound main dev appear") {
                    axElement("workflow-role-new-agent-\(revRole)", in: startWindow) != nil
                        && axContainsText("main dev", in: startWindow)
                }
                _ = try axPress(#require(axElement("workflow-role-new-agent-\(revRole)", in: startWindow)))
                try await axWait("#5/#9 StartView: New Agent sheet opens with Start Codex") {
                    axContainsText("Start Codex", in: startWindow)
                        && editableTextField(placeholder: "Directory on Host", in: startWindow) != nil
                }
                let dirField = try #require(
                    editableTextField(placeholder: "Directory on Host", in: startWindow),
                    "Expected editable Directory on Host textField in StartView sheet"
                )
                #expect(dirField.stringValue == "/Users/alice/repo")
                // Switch directory to mismatched `/Users/alice/other` -> blocked BEFORE launch (0 launches)!
                dirField.stringValue = "/Users/alice/other"
                dirField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: dirField))
                try await Task.sleep(for: .milliseconds(50))
                _ = try axPress(#require(axElement("Start Codex", in: startWindow, attributeName: "accessibilityLabel")))
                try await axWait("#5/#9 StartView: Mismatched directory blocked before launch") {
                    axContainsText("locked working directory", in: startWindow)
                }
                #expect(launchCountStart.value == 0)

                // Restore locked directory `/Users/alice/repo` -> passes pre-launch, but newly discovered instance drifted to `/Users/alice/other` ->
                // MUST reject binding and MUST NOT assign to Room or bind revRole!
                dirField.stringValue = "/Users/alice/repo"
                dirField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: dirField))
                try await Task.sleep(for: .milliseconds(50))
                _ = try axPress(#require(axElement("Start Codex", in: startWindow, attributeName: "accessibilityLabel")))
                try await axWait("#5/#9 StartView: Drifted discovered Agent rejected without binding") {
                    launchCountStart.value == 1
                        && axContainsText("different working directory", in: startWindow)
                        && axContainsText("was not bound", in: startWindow)
                        && axElement("workflow-role-needs-agent-\(revRole)", in: startWindow) != nil
                }
                #expect(assignedStartBox.value == nil)
            }

            // --- Part B2 (#5/#9): Editor New Agent enforces directory lock before launch and on drifted discovery ---
            let launchCountEditor = LockIsolated(0)
            let exposeDriftedEditor = LockIsolated(false)
            let endpointEditor = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                switch request.operation {
                case .catalog:
                    response.instances = .init(items: exposeDriftedEditor.value ? [mainDev, driftedCreatedInst] : [mainDev], nextOffset: nil)
                case .runs: response.runs = .init(items: [], nextOffset: nil)
                default: break
                }
                return response
            }
            let creationEditor = AgentWorkflowAgentCreation(
                hostID: hostID,
                sessions: [],
                agents: [.init(id: "codex", name: "Codex")],
                directorySource: .init(id: "fixture") { _ in throw CancellationError() }
            ) { _, _ in
                launchCountEditor.withValue { $0 += 1 }
                exposeDriftedEditor.setValue(true)
                return AgentWorkflowCreatedAgent(paneID: "%399", scope: .init(hostID: hostID, serverID: "s1"), pluginID: "codex")
            }
            let editorWindow = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 720, height: 900), styleMask: .titled, backing: .buffered, defer: false)
            editorWindow.isReleasedWhenClosed = false
            editorWindow.contentView = NSHostingView(rootView: AgentWorkflowEditor(
                endpoint: endpointEditor,
                definition: def,
                isNew: false,
                createAgent: { _ in creationEditor },
                expandRolesOnOpen: true
            ).environment(\.scenePhase, .active))
            editorWindow.orderBack(nil)
            defer { editorWindow.close() }

            try await axWait("#5/#9 Editor: Reviewer New Agent button and bound main dev appear") {
                axElement("workflow-role-new-agent-\(revRole)", in: editorWindow) != nil
                    && axContainsText("main dev", in: editorWindow)
            }
            _ = try axPress(#require(axElement("workflow-role-new-agent-\(revRole)", in: editorWindow)))
            try await axWait("#5/#9 Editor: New Agent sheet opens with Start Codex") {
                axContainsText("Start Codex", in: editorWindow)
                    && editableTextField(placeholder: "Directory on Host", in: editorWindow) != nil
            }
            let editorDirField = try #require(
                editableTextField(placeholder: "Directory on Host", in: editorWindow),
                "Expected editable Directory on Host textField in Editor sheet"
            )
            #expect(editorDirField.stringValue == "/Users/alice/repo")
            editorDirField.stringValue = "/Users/alice/other"
            editorDirField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: editorDirField))
            try await Task.sleep(for: .milliseconds(50))
            _ = try axPress(#require(axElement("Start Codex", in: editorWindow, attributeName: "accessibilityLabel")))
            try await axWait("#5/#9 Editor: Mismatched directory blocked before launch") {
                axContainsText("locked working directory", in: editorWindow)
            }
            #expect(launchCountEditor.value == 0)

            editorDirField.stringValue = "/Users/alice/repo"
            editorDirField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: editorDirField))
            try await Task.sleep(for: .milliseconds(50))
            _ = try axPress(#require(axElement("Start Codex", in: editorWindow, attributeName: "accessibilityLabel")))
            try await axWait("#5/#9 Editor: Drifted discovered Agent rejected without binding") {
                launchCountEditor.value == 1
                    && axContainsText("different working directory", in: editorWindow)
                    && axContainsText("was not bound", in: editorWindow)
                    && axContainsText("No Agent assigned", in: editorWindow)
                    && axElement("workflow-role-clear-\(revRole)", in: editorWindow) == nil
            }
            editorWindow.close()

            // --- Part C (#11): Saved `.role` Fork source rejects online conflicting directory while preserving offline `.role` draft ---
            let launchCatalog = AgentWorkflowLaunchCatalog(
                engines: [.init(id: "codex", name: "Codex", providers: [], supportsFork: true)],
                sessions: []
            )
            let forkEndpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac",
                connected: { true },
                supported: { true },
                hostHomeDirectory: { "/Users/alice" }
            ) { request in
                var response = AgentWorkflowResponse(hostID: hostID)
                if case .launchCatalog = request.operation {
                    response.launchCatalog = launchCatalog
                }
                return response
            }
            let conflictingRoleForkWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: .titled, backing: .buffered, defer: false)
            conflictingRoleForkWin.isReleasedWhenClosed = false
            conflictingRoleForkWin.contentView = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                endpoint: forkEndpoint,
                hostID: hostID,
                role: .init(agentInstanceID: revRole, name: "Reviewer"),
                initial: .init(
                    pluginID: "codex",
                    destination: .followBoundRole,
                    mode: .fork,
                    forkSource: .role(devRole)
                ),
                workflowWorkingDirectory: nil,
                roomID: roomA,
                availableForkRoles: [
                    .init(
                        id: devRole,
                        name: "Developer",
                        pluginID: "codex",
                        hostID: hostID,
                        workingDirectory: "/Users/alice/repo/.worktrees/wt"
                    ),
                ],
                availableForkAgents: [mainDev],
                lockedWorkingDirectoryByHostID: [hostID: "~/repo"],
                homeDirectoriesByHostID: [hostID: "/Users/alice"],
                followedWorkingDirectory: "/Users/alice/repo",
                onSave: { _ in }
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            conflictingRoleForkWin.orderBack(nil)
            defer { conflictingRoleForkWin.close() }
            try await axWait("#11 .role: Online conflicting source role shows conflict banner and disables Save") {
                axElement("workflow-autocreate-fork-source-conflict", in: conflictingRoleForkWin) != nil
                    && axElement("workflow-autocreate-save", in: conflictingRoleForkWin).map { !axIsEnabled($0) } == true
            }
            conflictingRoleForkWin.close()

            // Preserved path: offline `.role` Fork source (workingDirectory == nil) keeps draft readable & Save enabled!
            let offlineRoleForkWin = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 560, height: 640), styleMask: .titled, backing: .buffered, defer: false)
            offlineRoleForkWin.isReleasedWhenClosed = false
            offlineRoleForkWin.contentView = NSHostingView(rootView: AgentWorkflowAutoCreateRoleView(
                endpoint: forkEndpoint,
                hostID: hostID,
                role: .init(agentInstanceID: revRole, name: "Reviewer"),
                initial: .init(
                    pluginID: "codex",
                    destination: .followBoundRole,
                    mode: .fork,
                    forkSource: .role(devRole)
                ),
                workflowWorkingDirectory: nil,
                roomID: roomA,
                availableForkRoles: [
                    .init(
                        id: devRole,
                        name: "Developer",
                        pluginID: "codex",
                        hostID: hostID,
                        workingDirectory: nil
                    ),
                ],
                availableForkAgents: [mainDev],
                lockedWorkingDirectoryByHostID: [hostID: "~/repo"],
                homeDirectoriesByHostID: [hostID: "/Users/alice"],
                followedWorkingDirectory: "/Users/alice/repo",
                onSave: { _ in }
            ).environment(\.scenePhase, .active).dependency(\.continuousClock, TestClock()))
            offlineRoleForkWin.orderBack(nil)
            defer { offlineRoleForkWin.close() }
            try await axWait("#11 .role preserved: Offline source role keeps Save enabled with no conflict banner") {
                axElement("workflow-autocreate-save", in: offlineRoleForkWin).map(axIsEnabled) == true
                    && axElement("workflow-autocreate-fork-source-conflict", in: offlineRoleForkWin) == nil
            }
        }
    #endif
}
