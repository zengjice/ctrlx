import CtrlxServerCore
import CtrlxServerWorkflows
import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Logging

extension AppCoordinator {
    package func hasPendingLocalOrbieInput() -> Bool {
        let draft = localOrbieDrafts.draft(host: "local", conversation: OrbieChatWire.mainConversation)
        if !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.attachments.isEmpty || draft.attempt != nil {
            return true
        }
        if let orbie, !orbie.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    package func hasPendingLocalOrbiterInput(for id: String) -> Bool {
        guard let liveOrbiters = orbiters else { return false }
        return !liveOrbiters.effectiveLocalDraft(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || liveOrbiters.hasLocalAttachments(for: id)
            || liveOrbiters.hasUnconfirmedLocalAttempt(for: id)
    }

    package func hasPendingLocalProjectAgentInput(for instance: AgentWorkflowInstance) -> Bool {
        let host = "local:\(instance.hostID):\(instance.workspacePane.serverID):\(instance.workspacePane.paneID)"
        var scopes = ["process:\(instance.processRuntimeID)", "unresolved"]
        if !instance.conversationID.isEmpty {
            scopes.append("conversation:\(instance.pluginID):\(instance.conversationID)")
        }
        return scopes.contains { scope in
            let saved = localOrbieDrafts.persistedDraft(host: host, conversation: scope, namespace: "agent.chat.draft.")
            return !saved.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !saved.attachments.isEmpty
                || saved.attempt != nil
        }
    }

    package func resolveAutomaticRetryOwner(
        _ message: AgentMessage,
        allowingPendingRetryID: UUID? = nil,
        paths: CtrlxPaths,
        store: AgentMessageStore
    ) async throws -> AgentMessageAutoRetry.Owner? {
        let orbieRecord = try await OrbieStore(paths: paths, hostID: message.instance.hostID).load()
        guard orbieRecord.enabled else { return nil }
        guard !hasPendingLocalProjectAgentInput(for: message.instance) else { return nil }
        let matches: (AgentWorkflowInstance?) -> Bool = { binding in
            guard let binding else { return false }
            return binding.matchesBinding(message.instance)
                || (binding.conversationID.isEmpty && binding.matchesProcess(message.instance))
        }
        let isLatest: ([UUID]) -> Bool = { ids in
            if ids.last == message.id {
                return true
            }
            guard let pending = allowingPendingRetryID, ids.count >= 2 else { return false }
            return ids.last == pending && ids[ids.count - 2] == message.id
        }
        if isLatest(orbieRecord.messageIDs), matches(orbieRecord.binding) {
            guard !hasPendingLocalOrbieInput() else { return nil }
            return .orbie
        }
        let orbitersIndex = try await OrbiterStore(paths: paths, hostID: message.instance.hostID).load()
        if
            let role = orbitersIndex.agents.first(where: {
                isLatest($0.messageIDs) && $0.bot?.revision == message.botRevision && matches($0.binding)
            }) {
            guard !hasPendingLocalOrbiterInput(for: role.id) else { return nil }
            if let botID = role.vocabularyBotID {
                guard
                    let owner = orbitersIndex.agents.first(where: { $0.bot?.id == botID }),
                    owner.bot?.effectiveState == .active,
                    !hasPendingLocalOrbiterInput(for: owner.id),
                    owner.binding.map({ !hasPendingLocalProjectAgentInput(for: $0) }) ?? true else { return nil }
            }
            var scheduledRootID: UUID?
            if let scheduledID = role.scheduledMessageID, try await store.isRetryDescendant(message, of: scheduledID) {
                guard
                    let bot = role.bot,
                    bot.effectiveState == .active,
                    role.scheduledManualTrigger == true || bot.schedule.frequency != .manual else { return nil }
                scheduledRootID = scheduledID
            }
            return .orbiter(id: role.id, botRevision: role.bot?.revision, scheduledRootID: scheduledRootID)
        }
        if
            !orbitersIndex.agents.contains(where: { $0.agentID == message.agentID }),
            let delegated = try await store.authorizesDelegatedProjectRetry(
                for: message,
                orbie: orbieRecord,
                allowingPendingRetryID: allowingPendingRetryID
            ) {
            return .delegatedProject(parentID: delegated.parentID, rootChildID: delegated.rootChildID)
        }
        return nil
    }

    package func resendAutomaticRetryMessage(
        _ message: AgentMessage,
        owner: AgentMessageAutoRetry.Owner,
        retryID: UUID,
        claim: AgentWorkflowInputGate.Claim,
        gate: AgentWorkflowInputGate,
        validate: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await validate()
        try gate.validate(claim)
        if let issue = try await agentMessages?.availability(message.agentID) {
            throw AgentWorkflowError(issue)
        }
        guard let observed = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(message.instance) }) else {
            throw AgentWorkflowError("The Agent process or conversation changed. Nothing was retried.")
        }
        if await windowManager.reconcileAbortedOrFailedTurns(forPane: message.instance.paneID) {
            await windowManager.onAgentProcessReconciliationChanged?()
        }
        let live = try await inspectWorkflowInput(observed)
        guard
            live.matchesBinding(message.instance),
            live.workingDirectory == message.instance.workingDirectory,
            live.capabilityIssue == nil,
            live.readiness == .ready,
            windowManager.paneStates[live.paneID]?.agentSession?.hasPendingQuestions != true else {
            throw AgentWorkflowError(live.inputIssue ?? "The Agent is not ready for automatic retry. Check its terminal.")
        }
        try await validate()
        try gate.validate(claim)
        switch owner {
        case .orbie:
            guard let orbie, orbie.record?.messageIDs.last == message.id else {
                throw AgentWorkflowError("The Orbie role or its latest message changed. Nothing was retried.")
            }
            try await orbie.send(
                text: message.text,
                id: retryID,
                expected: live,
                automaticRetryOf: message.id,
                inputClaim: claim,
                validate: validate
            )
        case .orbiter:
            guard let orbiters else {
                throw AgentWorkflowError("Orbiters are unavailable. Nothing was retried.")
            }
            try await orbiters.retryMessage(
                message,
                retryID: retryID,
                live: live,
                claim: claim,
                validate: validate
            )
        case let .delegatedProject(parentID, _):
            guard let orbiters else {
                throw AgentWorkflowError("Orbiters are unavailable. Nothing was retried.")
            }
            try await orbiters.retryDelegatedProjectMessage(
                message,
                parentID: parentID,
                retryID: retryID,
                live: live,
                claim: claim,
                validate: validate
            )
        }
    }

    package func ownsAutomaticResumeMessage(_ message: AgentMessage, paths: CtrlxPaths, afterResume: Bool = false) async throws -> Bool {
        guard
            let saved = try await agentMessages?.store.message(message.id), !saved.isPending,
            saved.nativeEvent == message.nativeEvent, saved.instance.matchesBinding(message.instance) else { return false }
        let orbie = try await OrbieStore(paths: paths, hostID: message.instance.hostID).load()
        let orbiters = try await OrbiterStore(paths: paths, hostID: message.instance.hostID).load()
        return AgentMessageAutoResume.belongsToLatestRoleMessage(message, orbie: orbie, orbiters: orbiters, afterResume: afterResume)
    }

    /// Skips a verified Antigravity post-error feedback survey before entering
    /// `gate.restart` (or before resending a transient auto-retry), keeping
    /// restart-queue validators strictly read-only to avoid same-pane self-wait.
    /// When `deadline` is provided, polls briefly across `.busy` / transient
    /// inspection unavailability and performs at most one `.skipFeedback` skip.
    @discardableResult
    package func skipFeedbackBeforeAutoResumeIfPresent(
        instance: AgentWorkflowInstance,
        gate: AgentWorkflowInputGate,
        claim: AgentWorkflowInputGate.Claim,
        deadline: ContinuousClock.Instant? = nil,
        authorize: AgentPromptAction.AuthorizeWrite? = nil,
        checkingWorkflowAgent: AgentID? = nil,
        inspect overrideInspect: (@MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance)? = nil,
        captureTerminal overrideCapture: (@MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowTerminalCapture)? = nil,
        validateOwnership: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws -> Bool {
        guard
            let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding,
            let recognizer = provider as? any AgentPromptProviding,
            !instance.conversationID.isEmpty else { return false }
        let inspectLive: @MainActor @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { [weak self] target in
            if let overrideInspect {
                return try await overrideInspect(target)
            }
            guard let self else { throw CancellationError() }
            return try await inspectWorkflowInput(target)
        }
        var skipped = false
        while true {
            try await validateOwnership()
            let observed: AgentWorkflowInstance?
            do {
                observed = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(instance) })
            } catch is AgentWorkflowCatalogChanged {
                if let deadline, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return skipped
            } catch is AgentWorkflowInspectionUnavailable {
                if let deadline, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return skipped
            }
            guard let observed else {
                return skipped
            }
            if await windowManager.reconcileAbortedOrFailedTurns(forPane: instance.paneID) {
                await windowManager.onAgentProcessReconciliationChanged?()
            }
            let initial: AgentWorkflowInstance
            do {
                initial = try await inspectLive(observed)
            } catch is AgentWorkflowInspectionUnavailable {
                if let deadline, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return skipped
            }
            guard initial.matchesBinding(instance), initial.capabilityIssue == nil else {
                return skipped
            }
            if initial.readiness == .ready {
                return skipped
            }
            if
                initial.readiness == .unavailable,
                !skipped,
                windowManager.paneStates[initial.paneID]?.agentSession?.hasPendingQuestions != true {
                do {
                    let action = try await AgentPromptAction.handleIfPresent(
                        original: initial,
                        provider: recognizer,
                        pending: [.skipFeedback],
                        resuming: false,
                        authorize: { _ in
                            try await authorize?()
                        },
                        gate: gate,
                        claim: claim,
                        validate: { [weak self] in
                            guard let self else { throw CancellationError() }
                            try await validateOwnership()
                            let current: AgentWorkflowInstance?
                            do {
                                current = try await agentRuntimeCatalog?.snapshot(refresh: true).first(where: { $0.matchesBinding(instance) })
                            } catch is AgentWorkflowCatalogChanged {
                                throw AgentWorkflowInspectionUnavailable()
                            }
                            guard let current else {
                                throw AgentWorkflowInspectionUnavailable()
                            }
                            let live = try await inspectLive(current)
                            guard
                                live.matchesBinding(instance),
                                live.readiness == .unavailable,
                                live.capabilityIssue == nil,
                                windowManager.paneStates[live.paneID]?.agentSession?.hasPendingQuestions != true else {
                                throw AgentWorkflowInspectionUnavailable()
                            }
                        },
                        capture: { [weak self] in
                            guard let self else { throw CancellationError() }
                            let terminal = if let overrideCapture {
                                try await overrideCapture(initial)
                            } else {
                                try await tmuxService.captureAgentTerminal(paneID: initial.paneID, identity: initial.workspacePane)
                            }
                            guard
                                let binding = AgentProcessBinding(
                                    paneID: initial.paneID,
                                    workspacePane: initial.workspacePane,
                                    detected: .init(path: initial.workingDirectory, pluginID: initial.pluginID, processIDs: [String(initial.processID)]),
                                    runtimeID: { _ in initial.processRuntimeID }
                                ) else { return nil }
                            return .init(binding: binding, directory: initial.workingDirectory, terminal: terminal)
                        },
                        send: { [weak self] _, snapshot, claim, authorization in
                            guard let self else { throw CancellationError() }
                            try await AgentPromptAction.skipFeedback.send(
                                snapshot, tmuxService: tmuxService, gate: gate, claim: claim,
                                authorization: authorization,
                                checkingWorkflowAgent: checkingWorkflowAgent
                            )
                        }
                    )
                    if action == .skipFeedback {
                        skipped = true
                    }
                } catch is AgentWorkflowInspectionUnavailable {
                    // Continue polling if a preflight budget remains.
                }
            }
            guard let deadline, [.busy, .unavailable].contains(initial.readiness), ContinuousClock.now < deadline else {
                return skipped
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    package func automaticallyResumeAgent(_ message: AgentMessage, retryID: UUID, paths: CtrlxPaths, gate: AgentWorkflowInputGate, resumed: @escaping @Sendable () async throws -> Void) async throws {
        let instance = message.instance
        let claim = gate.claim(paneID: instance.paneID)
        let validateOwnership: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try gate.validate(claim)
            guard try await ownsAutomaticResumeMessage(message, paths: paths) else {
                throw AgentRestartError("The Orbie or Orbiter message changed. Its Agent was kept running.")
            }
            if let issue = try await agentMessages?.availability(instance.agentID) {
                throw AgentRestartError(issue)
            }
            try gate.validate(claim)
        }
        // Skip any post-error Antigravity feedback survey strictly BEFORE entering `gate.restart`.
        do {
            _ = try await skipFeedbackBeforeAutoResumeIfPresent(
                instance: instance,
                gate: gate,
                claim: claim,
                deadline: ContinuousClock.now.advanced(by: .seconds(5)),
                checkingWorkflowAgent: instance.agentID,
                validateOwnership: validateOwnership
            )
        } catch {
            throw AgentMessageAutoResume.PreflightFailure(reason: error.localizedDescription)
        }
        let validate: @MainActor @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await AgentMessageAutoResume.validateBeforeRestart(instance, validate: validateOwnership, inspect: {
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
            let isOrbieMessage = OrbieResumeFolderTrust.isOrbiePane(
                workspace: instance.workspacePane,
                directory: instance.workingDirectory,
                paths: paths,
                liveRecord: orbie?.record,
                savedRecord: savedOrbie
            )
                || orbie?.record?.messageIDs.last == message.id
                || savedOrbie?.messageIDs.last == message.id
            if isOrbieMessage {
                if
                    AgentFolderTrustPath.matches(instance.workingDirectory, paths.orbieDirectory.path),
                    let pinnedFolders = await OrbieResumeFolderTrust.pinOrbieFolders(in: paths) {
                    authorizeFolder = { binding in
                        let store = OrbieStore(paths: paths, hostID: instance.hostID)
                        return try await recovery?.claimFolderTrust(for: message, process: binding, orbie: store, pinnedFolders: pinnedFolders) == true
                    }
                    verifyFolder = { binding in
                        let store = OrbieStore(paths: paths, hostID: instance.hostID)
                        return try await recovery?.verifyFolderTrust(for: message, process: binding, orbie: store, pinnedFolders: pinnedFolders) == true
                    }
                    checkFolder = {
                        try OrbieResumeFolderTrust.verifyPinnedFolders(pinnedFolders)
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
        let prompts: Set<AgentPromptAction> = folderAuthorization == nil
            ? [.skipUpdate, .skipFeedback, .skipHookReview]
            : [.skipUpdate, .skipFeedback, .skipHookReview, .trustFolder]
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
            inspectStartup: { [weak self] candidate in
                guard let self else { throw CancellationError() }
                let detailed = try await inspectWorkflowInputDetailed(candidate)
                return .init(instance: detailed.instance, isStartupSplashSkeleton: detailed.isStartupSplashSkeleton)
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
    package func handleOrbieStartupFolderTrust() async {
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
                    try OrbieResumeFolderTrust.verifyPinnedFolders(pinnedFolders)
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

    package func handleAutomaticResumePrompt(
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
        let authorizeHookReview: AgentPromptAction.AuthorizeHookReview = { [weak self] binding in
            guard let self else { return nil }
            return await authorizeCodexStartupHookReview(binding)
        }
        do {
            if let promptGuard {
                return try await promptGuard.handleIfPresent(
                    original: original, provider: provider, pending: pending,
                    folderTrustMode: .resume(conversationID: original.conversationID),
                    authorizeFolder: authorizeFolder, verifyFolder: verifyFolder,
                    authorizeHookReview: authorizeHookReview,
                    authorize: authorizeAction,
                    gate: gate, claim: claim, validate: validateWithDeadline, capture: capture, send: send
                )
            }
            return try await AgentPromptAction.handleIfPresent(
                original: original, provider: provider, pending: pending,
                folderTrustMode: .resume(conversationID: original.conversationID),
                authorizeFolder: authorizeFolder, verifyFolder: verifyFolder,
                authorizeHookReview: authorizeHookReview,
                authorize: authorizeAction,
                onRevoke: onRevoke,
                gate: gate, claim: claim, validate: validateWithDeadline, capture: capture, send: send
            )
        } catch is AgentPromptTrustRevokedError {
            return nil
        }
    }

    package func captureAgentPrompt(paneID: String) async throws -> AgentPromptAction.Snapshot? {
        guard let registry = pluginRegistry else { return nil }
        guard let detected = await tmuxService.detectAgentPanesIfAvailable(processNamesByPlugin: registry.processNamesByPlugin, refreshSnapshot: true, onlyPaneID: paneID) else {
            throw AgentWorkflowInspectionUnavailable()
        }
        guard let current = detected[paneID] else { return nil }
        let captured: (binding: AgentProcessBinding, info: PaneInfo)
        do { captured = try await captureAgentBinding(paneID: paneID, detected: current) }
        catch is AgentForkError { throw AgentWorkflowInspectionUnavailable() }
        if captured.binding.pluginID == CodexPluginCore.pluginID {
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            guard let arguments = await processes.arguments(captured.binding.processID, captured.binding.runtimeID) else {
                throw AgentWorkflowInspectionUnavailable()
            }
            if CodexPluginCore.isNonInteractiveHelperArguments(arguments) {
                return nil
            }
            @Dependency(AgentSessionIdentityClient.self) var identities
            guard identities.runtimeID(captured.binding.processID) == captured.binding.runtimeID else {
                throw AgentWorkflowInspectionUnavailable()
            }
        }
        let terminal = try await tmuxService.captureAgentTerminal(paneID: paneID, identity: captured.binding.workspacePane)
        return .init(binding: captured.binding, directory: captured.info.currentPath, terminal: terminal)
    }
}
