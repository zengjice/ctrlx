import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Foundation
import Logging

extension AppCoordinator {
    package func retryOrbieStartup() async {
        guard orbie == nil, agentWorkflowStartupError != nil, let paths = ctrlxPaths else { return }
        if let messages = agentMessages, let catalog = agentRuntimeCatalog {
            // A running workflow service must not be recreated when only
            // conversation activation failed.
            do {
                try await activateAgentInteraction(hostID: catalog.hostID, paths: paths, messages: messages)
                if agentWorkflowService != nil {
                    agentWorkflowStartupError = nil
                }
            } catch {
                agentWorkflowStartupError = "Could not load saved conversations: \(error.localizedDescription)"
            }
        } else {
            await setupAgentWorkflows()
        }
    }

    package func setupOrbie(hostID: UUID, paths: CtrlxPaths, interaction: AgentMessageService) {
        if orbieSessionPlacement?.hostID != hostID {
            orbieSessionPlacement = OrbieSessionPlacement(hostID: hostID, tmux: tmuxService)
        }
        orbie = OrbieService(store: OrbieStore(paths: paths, hostID: hostID), interaction: interaction, recovery: agentRoleRecovery) { [weak self] intent in
            guard let self, let placement = orbieSessionPlacement else { throw AgentWorkflowError("The Host is shutting down.") }
            let pane = try await placement.launch(anchor: orbieSessionAnchor) { [self] session in
                let creation = try await workflowAgentCreation(hostID: hostID, creationID: intent.id, firstWindowName: "Orbie", sessionOptions: placement.sessionOptions)
                return try await creation.launch(session, .init(
                    sessionName: session?.name ?? "Orbie", workingDirectory: intent.directory,
                    pluginID: intent.pluginID, providerID: intent.providerID
                ))
            }
            await refreshOrbieSessionPlacement(additional: [.init(hostID: hostID, paneID: pane.paneID)])
            return pane
        } locateCreation: { [weak self] id in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            _ = await tmuxService.refreshPanes()
            let result = try await tmuxService.runTmuxCommand([
                "list-panes", "-a", "-F", OrbieCreationEvidence.format,
            ])
            guard result.isSuccess else { throw AgentWorkflowError(result.stderrString) }
            return try OrbieCreationEvidence.locate(id, output: result.stdoutString, hostID: hostID)
        }
    }

    package var orbieSessionAnchor: WorkspacePaneIdentity? {
        // Live bindings can follow a linked window's UI route. Creation/Resume
        // retains the session chosen for the role, independent of that route.
        orbie?.record?.creation?.pane ?? orbie?.record?.binding?.workspacePane
    }

    package func consolidateOrbieTabs(additional: [AgentID] = []) async throws {
        guard let placement = orbieSessionPlacement else { return }
        let main = orbie?.record?.target.map { [$0.agentID] } ?? []
        let agents = main + (orbiters?.agents.filter { $0.bot != nil || $0.vocabularyBotID != nil }.compactMap(\.agentID) ?? []) + additional
        guard !agents.isEmpty else { return }
        try await placement.consolidate(agents, anchor: orbieSessionAnchor)
        await publishOrbiePanes()
    }

    package func refreshOrbiterForkPlacement(_ child: AgentID, creationID: UUID) async {
        let intent = orbiters?.agents.first { $0.creation?.id == creationID }?.creation
        if let intent, intent.orbieForkCaller == nil {
            await refreshOrbieSessionPlacement(additional: [child])
        } else {
            // launch already verified the child in Orbie. Grouping all roles
            // here could pull the working source out of its project split.
            await publishOrbiePanes()
        }
    }

    private func publishOrbiePanes() async {
        windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
        await connectedViewerManager?.pushSessionStateToAll()
        await workspaceRecovery?.checkpoint()
    }

    package func refreshOrbieSessionPlacement(additional: [AgentID] = []) async {
        do {
            try await consolidateOrbieTabs(additional: additional)
            orbieSessionPlacementIssue = nil
        } catch {
            orbieSessionPlacementIssue = "Some existing Orbie tabs could not be grouped: \(error.localizedDescription) Their processes are kept. Resolve their location, then use Retry Grouping on the Host."
            Logger(label: "com.jicezeng.ctrlx.orbie").warning("Could not group existing role tabs: \(error)")
            await publishOrbiePanes()
        }
    }
}

/// A creation token is attached in the same tmux command as new-session,
/// before starting the Agent. A title is never creation evidence.
package enum OrbieCreationEvidence {
    package static var format: String {
        [
            "#{@ctrlx-creation-id}",
            "#{pid}:#{start_time}",
            "#{\(WorkspaceTmuxRecovery.sessionKey)}",
            "#{\(WorkspaceTmuxRecovery.windowKey)}",
            "#{\(WorkspaceTmuxRecovery.paneKey)}",
            "#{\(WorkspaceTmuxRecovery.orbieHostKey)}",
        ]
        .joined(separator: "\t")
    }

    package static func locate(_ id: UUID, output: String, hostID: UUID? = nil) throws -> WorkspacePaneIdentity? {
        var matches: [(pane: WorkspacePaneIdentity, owner: String)] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.first == Substring(id.uuidString) else { continue }
            guard
                fields.count == 6, !fields[1].isEmpty,
                let sessionID = UUID(uuidString: String(fields[2])),
                let windowID = UUID(uuidString: String(fields[3])), let paneID = UUID(uuidString: String(fields[4])) else {
                throw AgentWorkflowError("The created Orbie terminal has not established its persistent identity. Check its terminal before rebuilding.")
            }
            let pane = WorkspacePaneIdentity(serverID: String(fields[1]), sessionID: sessionID, windowID: windowID, paneID: paneID)
            if !matches.contains(where: { $0.pane == pane }) {
                matches.append((pane, String(fields[5])))
            }
        }
        guard let first = matches.first else { return nil }
        guard matches.allSatisfy({ $0.pane.isSamePane(as: first.pane) }) else {
            throw AgentWorkflowError("Multiple terminals have the Orbie creation token. Resolve the ambiguity before continuing.")
        }
        if let hostID {
            let owned = matches.filter { $0.owner == hostID.uuidString }
            if !owned.isEmpty {
                matches = owned
            } else if matches.contains(where: { !$0.owner.isEmpty }) {
                throw AgentWorkflowError("The created terminal's session belongs to another Host. Its recovery is still pending.")
            }
        }
        guard matches.count == 1 else { throw AgentWorkflowError("The created terminal is linked to multiple sessions without a unique confirmed Orbie owner. Its recovery is still pending.") }
        return matches[0].pane
    }
}
