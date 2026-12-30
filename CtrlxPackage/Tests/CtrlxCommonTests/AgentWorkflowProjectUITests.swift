import CryptoKit
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

@Suite("Cross-Host Project Workflow UI models & capability gating")
@MainActor
struct AgentWorkflowProjectUITests {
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
        let projectID = UUID()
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
            ],
            projectID: projectID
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

    @Test("AgentWorkflowEndpoint enforces projectWorkflowVersion capability gating while keeping single-Host v16 intact")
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
        let projectDef = AgentWorkflowDefinition(
            name: "Project WF",
            hostID: hostID,
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            projectID: projectID
        )

        let legacyEndpoint = AgentWorkflowEndpoint(
            id: "legacy",
            name: "Legacy Mac",
            connected: { true },
            supported: { true },
            supportsProjectWorkflows: { false }
        ) { _ in
            AgentWorkflowResponse(hostID: hostID)
        }

        // Single-Host save passes on legacy Host without projectWorkflowVersion
        let legacySingleCmd = try legacyEndpoint.prepareCommand(.save(singleHostDef, expectedRevision: nil), hostID: hostID)
        #expect(legacySingleCmd.version == AgentWorkflowWire.version)
        #expect(legacySingleCmd.projectWorkflowVersion == nil)

        // Project workflow save and projectCatalog fail clearly on legacy Host
        #expect(throws: AgentWorkflowError.self) {
            _ = try legacyEndpoint.prepareCommand(.save(projectDef, expectedRevision: nil), hostID: hostID)
        }
        #expect(throws: AgentWorkflowError.self) {
            _ = try legacyEndpoint.prepareCommand(.projectCatalog(projectID: projectID), hostID: hostID)
        }

        let modernEndpoint = AgentWorkflowEndpoint(
            id: "modern",
            name: "Modern Mac",
            connected: { true },
            supported: { true },
            supportsProjectWorkflows: { true }
        ) { _ in
            AgentWorkflowResponse(hostID: hostID)
        }

        let modernProjectCmd = try modernEndpoint.prepareCommand(.save(projectDef, expectedRevision: nil), hostID: hostID)
        #expect(modernProjectCmd.version == AgentWorkflowWire.version)
        #expect(modernProjectCmd.projectWorkflowVersion == AgentWorkflowWire.projectWorkflowVersion)

        let modernCatalogCmd = try modernEndpoint.prepareCommand(.projectCatalog(projectID: projectID), hostID: hostID)
        #expect(modernCatalogCmd.projectWorkflowVersion == AgentWorkflowWire.projectWorkflowVersion)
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
        projectDef.projectID = UUID()
        projectDef.agentLaunchSpecs?[roleAuto]?.hostID = UUID()
        let projectCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: projectDef,
            instances: [boundInst],
            homeDirectory: "/Users/alice"
        )
        #expect(check.fingerprint != projectCheck.fingerprint)
    }

    @Test("AgentWorkflowProjectCatalog exposes per-Host launch catalogs (#6)")
    func projectCatalogExposesLaunchCatalogsByHost() {
        let hostA = UUID()
        let hostB = UUID()
        let engineA = AgentWorkflowLaunchCatalog.Engine(id: "codex", name: "Codex")
        let engineB = AgentWorkflowLaunchCatalog.Engine(id: "claude-code", name: "Claude Code")
        let catalog = AgentWorkflowProjectCatalog(
            projectID: UUID(),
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
            projectID: projectP,
            hostID: hostA,
            pluginID: "codex",
            providerID: nil,
            effectiveDirectory: "/work/shared"
        )
        let keyB = AgentWorkflowAutoCreateRoleView.modelLoadScopeKey(
            projectID: projectP,
            hostID: hostB,
            pluginID: "codex",
            providerID: nil,
            effectiveDirectory: "/work/shared"
        )
        let keyQ = AgentWorkflowAutoCreateRoleView.modelLoadScopeKey(
            projectID: projectQ,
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
            ],
            projectID: projectP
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
        let projectCatalog = AgentWorkflowProjectCatalog(
            projectID: projectID,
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
        #expect(AgentWorkflowStartView.targetHostID(for: roomA, coordinatorHostID: hostA, projectCatalog: projectCatalog) == hostA)
        #expect(AgentWorkflowStartView.targetHostID(for: roomB, coordinatorHostID: hostA, projectCatalog: projectCatalog) == hostB)
        #expect(AgentWorkflowStartView.targetHostID(for: emptyRoomB, coordinatorHostID: hostA, projectCatalog: projectCatalog) == hostB)

        // Engine lookup uses Host B's engines for Host B and fails closed (nil) when remote Host is offline/missing catalog.
        #expect(AgentWorkflowStartView.enginesForAutoCreate(
            roomHostID: hostB,
            coordinatorHostID: hostA,
            localLaunchCatalog: localCatalog,
            projectCatalog: projectCatalog
        )?.map(\.name) == ["Codex B"])
        #expect(AgentWorkflowStartView.enginesForAutoCreate(
            roomHostID: hostOffline,
            coordinatorHostID: hostA,
            localLaunchCatalog: localCatalog,
            projectCatalog: projectCatalog
        ) == nil)
        #expect(AgentWorkflowStartView.enginesForAutoCreate(
            roomHostID: hostB,
            coordinatorHostID: hostA,
            localLaunchCatalog: localCatalog,
            projectCatalog: nil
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
            participants: [.init(agentInstanceID: role1, name: "Dev"), .init(agentInstanceID: role2, name: "Reviewer")],
            projectID: projectID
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
        singleBaseline.projectID = nil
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

        let projectCatalog = AgentWorkflowProjectCatalog(
            projectID: projectID,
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
            projectCatalog: projectCatalog
        )
        #expect(showMulti)

        let titleA = AgentWorkflowStartView.roomSelectionTitle(
            for: roomA,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            projectCatalog: projectCatalog
        )
        let titleB = AgentWorkflowStartView.roomSelectionTitle(
            for: roomB,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            projectCatalog: projectCatalog
        )
        #expect(titleA == "Mac A · Dev")
        #expect(titleB == "Mac B · Dev")

        let homeA = AgentWorkflowStartView.homeDirectory(
            for: roomA,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            projectCatalog: projectCatalog
        )
        let homeB = AgentWorkflowStartView.homeDirectory(
            for: roomB,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            projectCatalog: projectCatalog
        )
        let homeC = AgentWorkflowStartView.homeDirectory(
            for: roomC,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            projectCatalog: projectCatalog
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
            projectCatalog: projectCatalog
        )
        let sharedTitleB = AgentWorkflowStartView.roomSelectionTitle(
            for: roomSharedB,
            includeHostName: showMulti,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            projectCatalog: projectCatalog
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
            projectCatalog: projectCatalog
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
            projectCatalog: nil
        )
        #expect(!showSingle)
        let singleTitle = AgentWorkflowStartView.roomSelectionTitle(
            for: roomA,
            includeHostName: showSingle,
            coordinatorHostID: hostA,
            coordinatorHostName: "Mac A",
            projectCatalog: nil
        )
        let singleHome = AgentWorkflowStartView.homeDirectory(
            for: roomA,
            coordinatorHostID: hostA,
            coordinatorHomeDirectory: "/Users/alice",
            projectCatalog: nil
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
}
