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
}
