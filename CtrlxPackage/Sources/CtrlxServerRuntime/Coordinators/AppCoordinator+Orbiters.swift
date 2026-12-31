import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation

extension AppCoordinator {
    package func setupOrbiters(hostID: UUID, paths: CtrlxPaths, interaction: AgentMessageService) {
        orbiters = OrbiterService(store: OrbiterStore(paths: paths, hostID: hostID), interaction: interaction, recovery: agentRoleRecovery, enabled: { [weak self] in
            self?.orbie?.record?.enabled == true
        }, forkSource: { [weak self] in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await readyOrbieForkSource()
        }, placeAssociated: { [weak self] current in
            guard let self, let placement = orbieSessionPlacement else { throw AgentWorkflowError("The Orbie room is unavailable.") }
            _ = try await placement.associate(current.workspacePane, anchor: orbieSessionAnchor) {
                _ = try await interaction.inspectBinding(current)
            }
            let panes = await tmuxService.refreshPanes()
            windowManager.updatePaneStates(from: panes)
            await connectedViewerManager?.pushSessionStateToAll()
            return try await interaction.inspectBinding(current)
        }, launch: { [weak self] task in
            guard let self else { throw OrbieSessionPlacement.NotStarted(reason: "The Host is shutting down.") }
            let created: AgentWorkflowCreatedAgent
            if let expected = task.forkSource {
                let current = try await verifiedRoleForkSource(expected, task: task)
                guard
                    expected.matchesBinding(current),
                    let pane = windowManager.paneStates[current.paneID], let source = AgentForkSource(pane: pane),
                    source.sessionID == current.conversationID, source.workspaceIdentity == current.workspacePane,
                    source.pluginID == current.pluginID, source.workingDirectory == current.workingDirectory else {
                    throw OrbieSessionPlacement.NotStarted(reason: "The Fork source changed. Review its conversation first.")
                }
                // A targeted Fork inherits the invocation directly, like Quick Fork.
                // It needs no provider choices, worktree scan or handoff preview.
                if task.orbieForkCaller == nil {
                    _ = try await prepareAgentFork(
                        source,
                        expectedWorkspacePane: current.workspacePane,
                        includeHandoffPreview: false,
                        awaitModelCatalog: false
                    )
                    let verified = try await verifiedRoleForkSource(expected, task: task)
                    guard current.matchesBinding(verified) else { throw AgentWorkflowError("The source conversation changed during Fork preparation.") }
                }
                let paneID = try await forkAgentSession(.init(
                    requestID: task.id, source: source, windowName: task.title,
                    workingDirectory: task.directory, targetProviderID: task.providerID,
                    inheritsSourceConfiguration: task.orbieForkCaller == nil ? nil : true
                ), expectedWorkspacePane: current.workspacePane, creationID: task.id)
                created = .init(paneID: paneID, scope: .init(hostID: hostID, serverID: current.workspacePane.serverID), pluginID: task.pluginID)
            } else {
                guard let placement = orbieSessionPlacement else { throw AgentWorkflowError("The Orbie room is unavailable.") }
                let pane = try await placement.launch(anchor: orbieSessionAnchor) { [self] session in
                    let creation = try await workflowAgentCreation(hostID: hostID, creationID: task.id, firstWindowName: task.title, sessionOptions: placement.sessionOptions)
                    return try await creation.launch(session, .init(sessionName: session?.name ?? "Orbie", workingDirectory: task.directory, pluginID: task.pluginID, providerID: task.providerID, modelSelection: task.modelSelection))
                }
                await refreshOrbieSessionPlacement(additional: [.init(hostID: hostID, paneID: pane.paneID)])
                return pane
            }
            let panes = await tmuxService.refreshPanes()
            windowManager.updatePaneStates(from: panes)
            return try Self.orbiterCreatedPane(created, panes: panes)
        }, locateCreation: { [weak self] id in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            _ = await tmuxService.refreshPanes()
            let result = try await tmuxService.runTmuxCommand(["list-panes", "-a", "-F", OrbieCreationEvidence.format])
            guard result.isSuccess else { throw AgentWorkflowError(result.stderrString) }
            return try OrbieCreationEvidence.locate(id, output: result.stdoutString, hostID: hostID)
        })
    }

    package static func orbiterCreatedPane(_ created: AgentWorkflowCreatedAgent, panes: [PaneInfo]) throws -> WorkspacePaneIdentity {
        guard
            let identity = panes.first(where: {
                $0.paneId == created.paneID && $0.workspaceIdentity?.serverID == created.scope.serverID
            })?.workspaceIdentity else {
            throw AgentWorkflowError("The task Agent may have started, but its persistent pane identity is not confirmed. Check the existing task.")
        }
        return identity
    }

    package func validateOrbiterFork(_ creationID: UUID, source: AgentForkSource) async throws {
        guard let task = orbiters?.agents.first(where: { $0.creation?.id == creationID })?.creation, let expected = task.forkSource else {
            throw OrbieSessionPlacement.NotStarted(reason: "The Fork creation is no longer available.")
        }
        let current = try await verifiedRoleForkSource(expected, task: task)
        guard
            expected.matchesBinding(current), current.paneID == source.paneID,
            current.conversationID == source.sessionID, current.workspacePane == source.workspaceIdentity else {
            throw OrbieSessionPlacement.NotStarted(reason: "The source process or conversation changed before Fork. The draft is kept.")
        }
    }

    private func verifiedRoleForkSource(_ expected: AgentWorkflowInstance, task: OrbiterCreation) async throws -> AgentWorkflowInstance {
        if let caller = task.orbieForkCaller {
            guard
                let orbiters, orbie?.record?.target?.agentID == caller,
                task.directory == expected.workingDirectory, task.pluginID == expected.pluginID else {
                throw OrbieSessionPlacement.NotStarted(reason: "Orbie or the Fork destination changed. Check the existing request.")
            }
            do {
                return try await orbiters.verifiedOrbieForkSource(expected, caller: caller)
            } catch {
                throw OrbieSessionPlacement.NotStarted(reason: error.localizedDescription)
            }
        }
        let current: AgentWorkflowInstance
        if orbie?.record?.target?.agentID == expected.agentID {
            current = try await readyOrbieForkSource()
        } else {
            guard
                orbie?.record?.enabled == true,
                orbiters?.agents.contains(where: { $0.agentID == expected.agentID }) == true,
                let catalog = agentRuntimeCatalog, let messages = agentMessages,
                let found = try await catalog.snapshot(refresh: true).first(where: { $0.matchesBinding(expected) }),
                found.readiness == .ready, found.capabilityIssue == nil,
                UUID(uuidString: found.conversationID) != nil,
                try await messages.availability(found.agentID) == nil else {
                throw AgentWorkflowError("The source Agent must have a ready, verified conversation before Fork.")
            }
            current = found
        }
        guard current.matchesBinding(expected) else { throw AgentWorkflowError("The Fork source changed. Review its current conversation first.") }
        return current
    }

    private func readyOrbieForkSource() async throws -> AgentWorkflowInstance {
        guard let orbie else { throw AgentWorkflowError("Set up Orbie first, or choose New Conversation.") }
        await orbie.refresh()
        guard
            !orbie.isBusy, orbie.availability == nil, let current = orbie.instance,
            orbie.record?.binding?.matchesBinding(current) == true, UUID(uuidString: current.conversationID) != nil else {
            throw AgentWorkflowError("Wait for Orbie’s conversation to be ready, or choose New Conversation.")
        }
        return current
    }
}
