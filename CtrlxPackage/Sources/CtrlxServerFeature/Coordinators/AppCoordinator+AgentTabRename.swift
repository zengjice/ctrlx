import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    func renameTerminalWindow(_ windowID: String, name: String, expectedWorkspacePane: WorkspacePaneIdentity?) async throws -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AgentWorkflowError("Tab name must not be empty.") }

        let active = try? await tmuxService.captureWorkspacePane(target: windowID, expectedServerID: expectedWorkspacePane?.serverID)
        if let active, windowManager.paneStates[active.info.paneId].flatMap(AgentForkSource.init(pane:)) == nil {
            windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
            await refreshAgentCommandIdentity()
        }
        let pane = active.flatMap { active -> PaneState? in
            guard
                active.info.isActive, expectedWorkspacePane?.isSameWindow(as: active.identity) ?? true,
                let pane = windowManager.paneStates[active.info.paneId], pane.workspaceIdentity == active.identity else { return nil }
            return pane
        }
        let rename: @MainActor @Sendable () async throws -> Void = { [self] in
            try await tmuxService.renameWindow(target: windowID, name: name, expectedWorkspacePane: expectedWorkspacePane ?? active?.identity)
            windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
            await connectedViewerManager?.pushSessionStateToAll()
        }
        guard let active, let pane, let agent = pane.agentSession else {
            try await rename()
            return nil
        }
        guard let renaming = pluginRegistry?.core(agent.pluginID) as? any AgentSessionRenaming else {
            try await rename()
            return "Tab renamed. This Agent does not support automatic conversation renaming."
        }
        guard let source = AgentForkSource(pane: pane), let gate = tmuxService.workflowInputGate else {
            try await rename()
            return "Tab renamed. The active Agent conversation could not be verified. Try saving the title again when the Agent is ready."
        }

        return try await gate.human(paneID: source.paneID, editsInput: false) { @MainActor [self] in
            try await rename()
            do {
                try await renameAgentConversation(name, source: source, runtimeID: agent.processRuntimeID, activeWindow: active.info.stableWindowId, renaming: renaming, gate: gate)
                return nil
            } catch {
                return "Tab renamed. \(error.localizedDescription)"
            }
        }
    }

    private func renameAgentConversation(
        _ name: String, source: AgentForkSource, runtimeID: String?, activeWindow: String,
        renaming: any AgentSessionRenaming, gate: AgentWorkflowInputGate
    ) async throws {
        @Dependency(AgentSessionIdentityClient.self) var identities
        @Dependency(WorkspaceAgentProcessClient.self) var processes
        guard AgentTabRenameInput.validTitle(name) else {
            throw AgentWorkflowError("Use a single-line conversation title of up to 200 characters.")
        }
        let paneID = source.paneID
        let claim = gate.claim(paneID: paneID)
        let proof = try await captureAgentForkIdentity(source, runtimeID: runtimeID)
        guard let workspace = proof.source.workspaceIdentity else {
            throw AgentWorkflowError("The Agent's terminal could not be verified.")
        }
        let invocation = try await processes.invocation(proof.processID, proof.runtimeID)
        guard
            let version = invocation.version, renaming.supportsWorkflowCLI(version),
            !invocation.arguments.contains("--disable-slash-commands") else {
            throw AgentWorkflowError("Automatic conversation renaming is unavailable for this CLI configuration.")
        }
        // The gate holds other terminal writes, and the launch check rejects
        // a changed conversation, process or pane before any input is sent.
        let validateDestination: @MainActor @Sendable () throws -> Void = { [self] in
            guard
                let current = windowManager.paneStates[paneID],
                AgentForkSource(pane: current) == proof.source,
                identities.runtimeID(proof.processID) == proof.runtimeID else {
                throw AgentWorkflowError("The Agent conversation changed. Save the title again from its current tab.")
            }
            guard
                current.agentSession?.state.isActiveWorking != true, current.agentSession?.state.openForm == nil,
                current.editorSession == nil, recoveredWorkspaceDrafts.localDrafts(paneID: paneID).isEmpty else {
                throw AgentWorkflowError("Save the title again when the Agent is idle and its input is empty.")
            }
        }

        func read() async throws -> AgentWorkflowTerminalCapture {
            let capture = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: workspace)
            try validateDestination()
            try gate.validate(claim)
            return capture
        }

        func send(_ commands: [[String]], dismissingDialog: Bool = false) async throws {
            let result = try await tmuxService.runWorkspaceCommand(commands, target: paneID, identity: workspace) { launch in
                try validateDestination()
                if dismissingDialog {
                    try launch()
                } else {
                    try gate.perform(claim, write: launch)
                }
            }
            guard !result.stdoutString.contains(AgentModelTmuxSubmission.rejection) else {
                throw AgentWorkflowError("The active Agent or terminal input changed. Save the title again when it is ready.")
            }
        }

        func submit(_ text: String, at capture: AgentWorkflowTerminalCapture) async throws {
            let bytes = Data("\u{1b}[200~\(text)\u{1b}[201~\r".utf8)
            try await send(AgentModelTmuxSubmission.pasteCommands(text, bytes: bytes, paneID: paneID, capture: capture, activeWindow: activeWindow))
        }

        func keys(_ keys: [String], at capture: AgentWorkflowTerminalCapture, cleanup: Bool = false) async throws {
            let input = [["send-keys", "-t", paneID] + keys]
            let commands = try AgentModelTmuxSubmission.guardedCommands(input, paneID: paneID, capture: capture, activeWindow: activeWindow, requireActivePane: !cleanup)
            try await send(commands, dismissingDialog: cleanup)
        }

        let capture = try await read()
        guard
            !AgentTabRenameInput.hasBusyFooter(capture),
            AgentWorkflowComposerInspection.readiness(capture, composer: renaming.workflowComposer) == .ready else {
            throw AgentWorkflowError("Save the title again when the Agent is idle and its input is empty.")
        }
        switch renaming.sessionRenameCommand {
        case let .inline(command):
            try await submit("\(command) \(name)", at: capture)
        case let .dialog(command, title):
            try await keys(["-l", "--", command], at: capture)
            do {
                // OpenCode runs the selected slash-menu entry. A pasted or
                // unrecognized command could otherwise become a model prompt.
                let menu = try await AgentTabRenameInput.waitForScreen(read: read) {
                    AgentTabRenameInput.isFirstSlashOption($0, command: command, title: title)
                }
                try await keys(["Enter"], at: menu)
                let dialog = try await AgentTabRenameInput.waitForScreen(read: read) {
                    AgentTabRenameInput.isDialog($0, title: title)
                }
                try await keys(["End", "S-Home", "BSpace"], at: dialog)
                let empty = try await AgentTabRenameInput.waitForScreen(read: read) {
                    AgentTabRenameInput.isDialog($0, title: title) && AgentTabRenameInput.cursorLine($0) == "Enter text"
                }
                try await submit(name, at: empty)
                _ = try await AgentTabRenameInput.waitForScreen(read: read) {
                    AgentWorkflowComposerInspection.readiness($0, composer: renaming.workflowComposer) == .ready
                }
            } catch {
                if let current = try? await tmuxService.captureAgentTerminal(paneID: paneID, identity: workspace) {
                    // Clear only the input we installed before allowing queued
                    // human input to reach this pane.
                    if AgentTabRenameInput.isDialog(current, title: title) {
                        try? await keys(["Escape"], at: current, cleanup: true)
                    } else if AgentTabRenameInput.isSlashDraft(current, command: command) {
                        try? await keys(Array(repeating: "BSpace", count: command.count), at: current, cleanup: true)
                    }
                }
                throw error
            }
        }
    }
}
