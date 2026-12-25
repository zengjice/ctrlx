import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

extension AppCoordinator {
    func ownsAutomaticResumeMessage(_ message: AgentMessage, paths: CtrlxPaths, afterResume: Bool = false) async throws -> Bool {
        guard
            let saved = try await agentMessages?.store.message(message.id), !saved.isPending,
            saved.nativeEvent == message.nativeEvent, saved.instance.matchesBinding(message.instance) else { return false }
        let orbie = try await OrbieStore(paths: paths, hostID: message.instance.hostID).load()
        let orbiters = try await OrbiterStore(paths: paths, hostID: message.instance.hostID).load()
        return AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: orbie, orbiters: orbiters, afterResume: afterResume)
    }

    func automaticallyResumeAgent(_ message: AgentMessage, retryID: UUID, paths: CtrlxPaths, gate: AgentWorkflowInputGate, resumed: @escaping @Sendable () async throws -> Void) async throws {
        let instance = message.instance
        let claim = gate.claim(paneID: instance.paneID)
        let validate: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await AgentMessageAutoResume.validateBeforeRestart(instance, validate: {
                try gate.validate(claim)
                guard try await ownsAutomaticResumeMessage(message, paths: paths) else {
                    throw AgentRestartError("The Orbie or Orbiter message changed. Its Agent was kept running.")
                }
                if let issue = try await agentMessages?.availability(instance.agentID) {
                    throw AgentRestartError(issue)
                }
                try gate.validate(claim)
            }, inspect: {
                guard let current = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(instance) }) else {
                    throw AgentRestartError("The Agent process or conversation changed. Nothing was restarted.")
                }
                if await windowManager.reconcileAbortedOrFailedTurns(forPane: instance.paneID) {
                    await windowManager.onAgentProcessReconciliationChanged?()
                }
                return try await inspectWorkflowInput(current)
            })
        }
        try await validate()
        guard let state = windowManager.paneStates[instance.paneID], let source = AgentForkSource(pane: state) else {
            throw AgentRestartError("The Agent's original terminal is unavailable.")
        }
        // Pin directory identity BEFORE exiting the Agent. Orbie and Orbiter each require
        // their own dedicated role authorization; a failure never degrades to ordinary folder trust.
        let recovery = agentMessageAutoResume
        var authorizeFolder: AgentPromptAction.AuthorizeFolder?
        var verifyFolder: AgentPromptAction.AuthorizeFolder?
        var checkFolder: AgentPromptAction.CheckWrite = { }
        if OrbieResumeFolderTrust.supportedPluginIDs.contains(instance.pluginID), pluginRegistry?.core(instance.pluginID) is any AgentStartupFolderTrustProviding {
            @Dependency(RoomDirectoryClient.self) var directories
            let savedOrbie = try? await OrbieStore(paths: paths, hostID: instance.hostID).load()
            let isOrbieMessage = AgentFolderTrustPath.matches(instance.workingDirectory, paths.orbieDirectory.path)
                || orbie?.record?.messageIDs.last == message.id
                || savedOrbie?.messageIDs.last == message.id
                || savedOrbie?.creation?.pane?.isSamePane(as: instance.workspacePane) == true
            if isOrbieMessage {
                let required = [paths.ctrlxRoot.path, paths.orbieDirectory.deletingLastPathComponent().path, paths.orbieDirectory.path]
                var pinned: [String: RoomDirectoryClient.FolderIdentity] = [:]
                for path in required {
                    if let identity = await directories.folderTrustIdentity(path) {
                        pinned[path] = identity
                    }
                }
                if pinned.count == required.count, AgentFolderTrustPath.matches(instance.workingDirectory, paths.orbieDirectory.path) {
                    let pinnedFolders = pinned
                    authorizeFolder = { binding in
                        let store = OrbieStore(paths: paths, hostID: instance.hostID)
                        return try await recovery?.claimFolderTrust(for: message, process: binding, orbie: store, pinnedFolders: pinnedFolders) == true
                    }
                    verifyFolder = { binding in
                        let store = OrbieStore(paths: paths, hostID: instance.hostID)
                        return try await recovery?.verifyFolderTrust(for: message, process: binding, orbie: store, pinnedFolders: pinnedFolders) == true
                    }
                    checkFolder = {
                        for (path, identity) in pinnedFolders {
                            guard RoomDirectoryResolver.verifyFolderTrustIdentity(path) == identity else {
                                throw AgentPromptTrustRevokedError()
                            }
                        }
                    }
                }
            } else if let pinnedFolder = await directories.folderTrustIdentity(instance.workingDirectory) {
                let orbieStore = OrbieStore(paths: paths, hostID: instance.hostID)
                let orbiterStore = OrbiterStore(paths: paths, hostID: instance.hostID)
                authorizeFolder = { binding in
                    try await recovery?.claimOrbiterFolderTrust(
                        for: message,
                        process: binding,
                        orbie: orbieStore,
                        orbiters: orbiterStore,
                        pinnedFolder: pinnedFolder
                    ) == true
                }
                verifyFolder = { binding in
                    try await recovery?.verifyOrbiterFolderTrust(
                        for: message,
                        process: binding,
                        orbie: orbieStore,
                        orbiters: orbiterStore,
                        pinnedFolder: pinnedFolder
                    ) == true
                }
                checkFolder = {
                    guard RoomDirectoryResolver.verifyFolderTrustIdentity(instance.workingDirectory) == pinnedFolder else {
                        throw AgentPromptTrustRevokedError()
                    }
                }
            }
        }
        let request = RestartAgentSession(requestID: message.id, source: source, runtimeID: instance.processRuntimeID)
        let service = makeAgentRestartService(
            inputClaim: claim,
            extraEnvironment: [AgentMessageAutoResume.launchTokenEnvKey: retryID.uuidString],
            validate: validate
        )
        try await service.restart(request, expectedWorkspacePane: instance.workspacePane)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        let validateResumed: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            guard ContinuousClock.now < deadline else {
                throw AgentRestartError(AgentMessageAutoResume.startupTimeout)
            }
            try gate.validate(claim)
            guard try await ownsAutomaticResumeMessage(message, paths: paths, afterResume: true) else {
                throw AgentRestartError("The Orbie or Orbiter message changed. Nothing was retried.")
            }
            if let issue = try await agentMessages?.availability(instance.agentID) {
                throw AgentRestartError(issue)
            }
        }
        let folderAuthorization = authorizeFolder
        let folderVerification = verifyFolder
        let folderSyncCheck = checkFolder
        let prompts: Set<AgentPromptAction> = folderAuthorization == nil ? [.skipUpdate, .skipFeedback] : [.skipUpdate, .skipFeedback, .trustFolder]
        let promptGuard = AgentResumePromptGuard(onRevoke: { action in
            if action == .trustFolder {
                await recovery?.revokeFolderTrust(for: message)
            }
        })
        let live = try await AgentMessageAutoResume.waitForReady(
            instance,
            deadline: deadline,
            validate: validateResumed,
            startupPrompts: prompts,
            handleStartup: { [weak self] pending in
                guard let self else { throw CancellationError() }
                return try await handleAutomaticResumePrompt(
                    instance, pending: pending, gate: gate, claim: claim, deadline: deadline,
                    validate: validateResumed,
                    authorizeFolder: folderAuthorization,
                    verifyFolder: folderVerification,
                    checkFolder: folderSyncCheck,
                    promptGuard: promptGuard
                )
            },
            snapshot: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await agentRuntimeCatalog?.snapshot(refresh: true) ?? []
            },
            inspect: { [weak self] candidate in
                guard let self else { throw CancellationError() }
                return try await inspectWorkflowInput(candidate)
            }
        )
        try await resumed()
        try gate.validate(claim)
        if let orbie, orbie.record?.messageIDs.last == message.id {
            try await orbie.send(text: message.text, id: retryID, expected: live, automaticRetryOf: message.id, inputClaim: claim)
        } else if let orbiters {
            try await orbiters.retryAfterResume(message, retryID: retryID, live: live, claim: claim)
        } else {
            throw AgentRestartError("The role or its latest message changed. Nothing was retried.")
        }
    }

    /// An old automatic restart may still be waiting in tmux. Only finish its
    /// folder prompt. Never restart the process or replay the failed message.
    func handleOrbieStartupFolderTrust() async {
        guard
            let recovery = agentMessageAutoResume, let startup = await recovery.takeStartupFolderTrust(),
            let paths = ctrlxPaths, let gate = tmuxService.workflowInputGate, let messages = agentMessages,
            let role = orbie, agentWorkflowStartupError == nil, agentWorkflowStore != nil else { return }
        let message = startup.message
        let claim = gate.claim(paneID: message.instance.paneID)
        if claim.generation != 0 {
            await recovery.revokeFolderTrust(for: message)
            return
        }
        let store = OrbieStore(paths: paths, hostID: message.instance.hostID)
        let pinnedFolders = startup.pinnedFolders
        let validate: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard
                let self, agentMessageAutoResume === recovery, agentMessages === messages, orbie === role,
                tmuxService.workflowInputGate === gate, agentWorkflowStore != nil,
                !role.isBusy, !role.isRestoring, role.record?.messageIDs.last == message.id else { throw CancellationError() }
            try await startup.validate(gate: gate, claim: claim, messages: messages)
        }
        do {
            try await validate()
            let action = try await handleAutomaticResumePrompt(
                message.instance, pending: [.trustFolder], gate: gate, claim: claim, validate: validate,
                authorizeFolder: { process in
                    try await recovery.claimFolderTrust(for: message, process: process, orbie: store, startup: startup)
                },
                verifyFolder: { process in
                    try await recovery.verifyFolderTrust(for: message, process: process, orbie: store, startup: startup)
                },
                checkFolder: {
                    for (path, identity) in pinnedFolders {
                        guard RoomDirectoryResolver.verifyFolderTrustIdentity(path) == identity else {
                            throw AgentPromptTrustRevokedError()
                        }
                    }
                },
                onRevoke: { action in
                    if action == .trustFolder {
                        await recovery.revokeFolderTrust(for: message)
                    }
                }
            )
            if action == .trustFolder {
                await role.refresh()
            }
        } catch {
            if (try? gate.validate(claim)) == nil {
                await recovery.revokeFolderTrust(for: message)
            }
            Logger(label: "com.jicezeng.ctrlx.agent-auto-resume").debug("Left Orbie's startup prompt for manual review: \(error)")
        }
    }

    func handleAutomaticResumePrompt(
        _ original: AgentWorkflowInstance, pending: Set<AgentPromptAction>, gate: AgentWorkflowInputGate, claim: AgentWorkflowInputGate.Claim,
        deadline: ContinuousClock.Instant? = nil,
        validate: @escaping @MainActor @Sendable () async throws -> Void, authorizeFolder: AgentPromptAction.AuthorizeFolder? = nil,
        verifyFolder: AgentPromptAction.AuthorizeFolder? = nil,
        checkFolder: @escaping AgentPromptAction.CheckWrite = { },
        authorizeTrust: AgentWorkflowAutoResume.AuthorizeTrust? = nil,
        onRevoke: (@MainActor @Sendable (AgentPromptAction) async -> Void)? = nil,
        promptGuard: AgentResumePromptGuard? = nil
    ) async throws -> AgentPromptAction? {
        guard let provider = pluginRegistry?.core(original.pluginID) as? any AgentPromptProviding else { return nil }
        let checkDeadline: @MainActor @Sendable () throws -> Void = {
            if let deadline, ContinuousClock.now >= deadline {
                throw AgentRestartError(AgentMessageAutoResume.startupTimeout)
            }
        }
        let validateWithDeadline: @MainActor @Sendable () async throws -> Void = {
            try checkDeadline()
            try await validate()
            try checkDeadline()
        }
        let authorizeAction: @MainActor @Sendable (AgentPromptAction) async throws -> AgentWorkflowWriteAuthorization? = { action in
            try checkDeadline()
            return action == .trustFolder ? try await authorizeTrust?() : nil
        }
        let capture: @MainActor @Sendable () async throws -> AgentPromptAction.Snapshot? = { [weak self] in
            guard let self else { throw CancellationError() }
            try checkDeadline()
            return try await captureAgentPrompt(paneID: original.paneID)
        }
        let send: @MainActor @Sendable (AgentPromptAction, AgentPromptAction.Snapshot, AgentWorkflowInputGate.Claim, AgentWorkflowWriteAuthorization?) async throws -> Void = { [weak self] action, snapshot, claim, authorization in
            guard let self else { throw CancellationError() }
            try await action.send(snapshot, tmuxService: tmuxService, gate: gate, claim: claim, authorization: authorization) {
                try checkDeadline()
                if action == .trustFolder {
                    try checkFolder()
                }
            }
        }
        do {
            if let promptGuard {
                return try await promptGuard.handleIfPresent(
                    original: original, provider: provider, pending: pending,
                    folderTrustMode: .resume(conversationID: original.conversationID),
                    authorizeFolder: authorizeFolder, verifyFolder: verifyFolder, authorize: authorizeAction,
                    gate: gate, claim: claim, validate: validateWithDeadline, capture: capture, send: send
                )
            }
            return try await AgentPromptAction.handleIfPresent(
                original: original, provider: provider, pending: pending,
                folderTrustMode: .resume(conversationID: original.conversationID),
                authorizeFolder: authorizeFolder, verifyFolder: verifyFolder, authorize: authorizeAction,
                onRevoke: onRevoke,
                gate: gate, claim: claim, validate: validateWithDeadline, capture: capture, send: send
            )
        } catch is AgentPromptTrustRevokedError {
            return nil
        }
    }

    func captureAgentPrompt(paneID: String) async throws -> AgentPromptAction.Snapshot? {
        guard let registry = pluginRegistry else { return nil }
        guard let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true, onlyPaneID: paneID) else {
            throw AgentWorkflowInspectionUnavailable()
        }
        guard let current = detected[paneID] else { return nil }
        let captured: (binding: AgentProcessBinding, info: PaneInfo)
        do { captured = try await captureAgentBinding(paneID: paneID, detected: current) }
        catch is AgentForkError { throw AgentWorkflowInspectionUnavailable() }
        let terminal = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: captured.binding.workspacePane)
        return .init(binding: captured.binding, directory: captured.info.currentPath, terminal: terminal)
    }
}
